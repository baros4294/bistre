import 'dart:io';

import 'package:bistre_guard/static_gates.dart';
import 'package:test/test.dart';

/// Writes [files] into a fresh temp repo and returns (root, sorted relative paths).
(Directory, List<String>) _repo(Map<String, Object> files) {
  final root = Directory.systemTemp.createTempSync('bistre_gates_test_');
  addTearDown(() => root.deleteSync(recursive: true));
  for (final e in files.entries) {
    final f = File('${root.path}/${e.key}')..parent.createSync(recursive: true);
    final v = e.value;
    if (v is String) {
      f.writeAsStringSync(v);
    } else {
      f.writeAsBytesSync(v as List<int>);
    }
  }
  return (root, files.keys.toList()..sort());
}

List<String> _run(
  void Function(Directory, List<String>, List<String>) gate,
  Map<String, Object> files,
) {
  final (root, rels) = _repo(files);
  final errors = <String>[];
  gate(root, rels, errors);
  return errors;
}

void main() {
  test('process-spawn gate rejects raw Command::new outside the helper', () {
    final errors = _run(checkProcessSpawnAndMmap, <String, Object>{
      'crates/bistre-core/src/tools/dispatch.rs':
          'let c = Command::new("sh");\n',
      'crates/bistre-core/src/platform/process_util.rs':
          'let c = Command::new(program);\n',
      'crates/bistre-core/src/ok.rs': 'let c = crate::process_util::no_window_command("git");\n// Command::new( in a comment\n',
    });
    expect(errors, hasLength(1));
    expect(errors.single, contains('dispatch.rs:1'));
  });

  test(
    'process-spawn gate rejects Process.run/start and HttpClient in the app',
    () {
      final errors = _run(checkProcessSpawnAndMmap, <String, Object>{
        'apps/bistre_app/lib/platform/host.dart': "await Process.start('notify-send', args);\nfinal c = HttpClient();\n// Process.run( in a comment\n",
        'apps/bistre_app/test/x_test.dart': "await Process.run('git', args);\n",
        'apps/bistre_app/lib/ok.dart': 'final p = ProcessInfo.currentRss;\n',
      });
      expect(errors, hasLength(2));
      expect(errors.join('\n'), contains('host.dart:1'));
      expect(errors.join('\n'), contains('host.dart:2'));
    },
  );

  test('mmap gate rejects memmap deps and memory-mapped search', () {
    final errors = _run(checkProcessSpawnAndMmap, <String, Object>{
      'crates/bistre-core/Cargo.toml': '[dependencies]\nmemmap2 = "0.9"\n',
      'crates/bistre-core/src/a.rs':
          'let b = SearcherBuilder::new().memory_map(choice);\n',
      'crates/bistre-core/src/b.rs': 'let s = Searcher::new();\n',
    });
    expect(errors.join('\n'), contains('Cargo.toml declares a memmap'));
    expect(errors.join('\n'), contains('a.rs:1'));
    expect(errors.join('\n'), isNot(contains('b.rs')));
  });

  test('encoding gate rejects BOM, non-ASCII .ps1, and LF-only .rc', () {
    final errors = _run(checkEncodingHygiene, <String, Object>{
      'docs/bom.md': <int>[0xEF, 0xBB, 0xBF, 0x23, 0x0A],
      'scripts/build.ps1': 'Write-Output "caf\u00e9"\n',
      'scripts/ok.ps1': 'Write-Output "ok"\n',
      'apps/bistre_app/windows/runner/runner.rc': 'a\nb\n',
      'apps/bistre_app/windows/runner/Good.rc': 'a\r\nb\r\n',
      'docs/plain.md': '# ok\n',
    });
    final joined = errors.join('\n');
    expect(joined, contains('bom.md starts with a UTF-8 BOM'));
    expect(joined, contains('build.ps1 must be ASCII-only'));
    expect(joined, contains('runner.rc must use CRLF'));
    expect(joined, isNot(contains('ok.ps1')));
    expect(joined, isNot(contains('Good.rc')));
    expect(errors, hasLength(3));
  });

  test('secrets & artifacts gate rejects keys, keystores, binaries, and >1 MiB files', () {
    final fakeKey = <String>['sk-', 'ant-', 'A' * 30].join();
    final errors = _run(checkSecretsAndArtifacts, <String, Object>{
      'release.jks': <int>[1, 2, 3],
      'apps/bistre_app/android/local.properties': 'sdk.dir=x\n',
      'notes.txt': 'key = $fakeKey\n',
      'docs/mention.md': 'Never commit `sk-ant-` keys.\n',
      'bin/tool.exe': <int>[0x4d, 0x5a],
      'docs/huge.json': List<int>.filled(maxTrackedFileBytes + 1, 0x20),
      'apps/bistre_app/assets/fonts/Big.ttf': List<int>.filled(
        maxTrackedFileBytes + 1,
        0,
      ),
    });
    final joined = errors.join('\n');
    expect(joined, contains('release.jks is a secret-bearing file'));
    expect(joined, contains('local.properties is a secret-bearing file'));
    expect(joined, contains('notes.txt contains a credential'));
    expect(joined, contains('tool.exe is a compiled artifact'));
    expect(joined, contains('huge.json'));
    expect(joined, isNot(contains('mention.md')));
    expect(joined, isNot(contains('Big.ttf')));
  });

  test(
    'model & brand gate scans runtime code including presets and skips tests',
    () {
      final brand = <String>['Sam', 'sung'].join();
      final errors = _run(checkHardcodedModelsAndBrands, <String, Object>{
        'crates/bistre-core/src/providers.rs': 'const M: &str = "gpt-4.1";\n#[cfg(test)]\nmod tests { const T: &str = "gpt-4.1"; }\n',
        'apps/bistre_app/lib/features/chat/view.dart':
            "const workaround = '$brand';\n",
        'apps/bistre_app/lib/features/settings/provider_presets.dart':
            "const m = 'gpt-4o-mini';\n",
        'crates/bistre-core/src/lib.rs':
            '#[cfg(test)]\nmod tests;\nconst LEAK: &str = "gpt-4.1";\n',
        'crates/bistre-core/src/tests.rs': 'const T: &str = "gpt-4.1";\n',
        'crates/bistre-storage/src/tests.rs': 'const T: &str = "gpt-4.1";\n',
        'README.md': 'Works with any model your provider lists.\n',
        'docs/specs/notes.md': 'Benchmarked with "gpt-4.1".\n',
      });
      final joined = errors.join('\n');
      expect(joined, contains('providers.rs:1 hardcodes a model ID'));
      expect(joined, contains('view.dart:1 names OEM brand'));
      expect(joined, contains('provider_presets.dart:1 hardcodes a model ID'));
      expect(joined, contains('bistre-core/src/lib.rs:3 hardcodes a model ID'));
      expect(joined, contains('bistre-storage/src/tests.rs:1 hardcodes'));
      expect(errors, hasLength(5));
    },
  );

  test('encoding gate rejects CRLF in LF-required source and doc files', () {
    final errors = _run(checkEncodingHygiene, <String, Object>{
      'docs/crlf.md': 'line1\r\nline2\r\n',
      'crates/a/src/lib.rs': 'fn a() {}\r\n',
      'docs/lf.md': 'line1\nline2\n',
    });
    final joined = errors.join('\n');
    expect(joined, contains('docs/crlf.md uses CRLF'));
    expect(joined, contains('lib.rs uses CRLF'));
    expect(errors, hasLength(2), reason: joined);
  });

  test('error silencing is rejected in Rust', () {
    final errors = _run(checkErrorSilencing, <String, Object>{
      'crates/a/src/lib.rs': 'fn f() {\n    let _ = g();\n    _ = h();\n    // let _ = in a comment is fine\n    let _guard = h();\n}\n',
    });
    final joined = errors.join('\n');
    expect(joined, contains('lib.rs:2 discards a value'));
    expect(joined, contains('lib.rs:3 discards a value'));
    expect(errors, hasLength(2), reason: joined);
  });

  test(
    'dropped storage, vault, and policy errors are rejected outside tests',
    () {
      final errors = _run(checkErrorSilencing, <String, Object>{
        'crates/a/src/run.rs': 'fn f() {\n    let x = storage\n        .list_nodes(id)\n        .ok();\n    if let Ok(n) = storage.append_node(a) {}\n    let p = load_tool_permissions(s).ok();\n    let y = storage.list_nodes(id)?;\n}\n#[cfg(test)]\nmod tests { fn t() { let z = storage.list_nodes(id).ok(); } }\n',
        'crates/a/src/tests.rs':
            'fn t() { let z = storage.list_nodes(id).ok(); }\n',
        'crates/a/src/lib.rs': '#[cfg(test)]\nmod tests;\nfn g() {\n    if let Ok(s) = storage.load_settings() {}\n}\n',
      });
      final joined = errors.join('\n');
      expect(joined, contains('run.rs:2 drops a storage/vault/policy error'));
      expect(joined, contains('run.rs:5 drops a storage/vault/policy error'));
      expect(joined, contains('run.rs:6 drops a storage/vault/policy error'));
      expect(joined, contains('lib.rs:4 drops a storage/vault/policy error'));
      expect(errors, hasLength(4), reason: joined);
    },
  );

  test('markdown anchors resolve to real headings', () {
    final (root, rels) = _repo(<String, Object>{
      'docs/a.md': '# Title \u2014 Sub\n## 1. Setup & Run\nSee [ok](#1-setup--run), [ok2](b.md#target-heading), [bad](b.md#nope), [self](#title--sub).\n',
      'docs/b.md': '## Target `Heading`\n',
    });
    final errors = <String>[];
    checkMarkdownAnchors(root, rels, errors);
    final joined = errors.join('\n');
    expect(joined, contains('missing heading "#nope"'));
    expect(errors, hasLength(1), reason: joined);
  });

  test('single version source spans Cargo, pubspec, runner.rc, and MCP', () {
    final good = _repo(<String, Object>{
      'Cargo.toml': '[workspace.package]\nversion = "1.2.3"\n',
      'apps/bistre_app/pubspec.yaml': 'version: 1.2.3+4\n',
      'apps/bistre_app/windows/runner/runner.rc': '#define VERSION_AS_NUMBER FLUTTER_VERSION_MAJOR,FLUTTER_VERSION_MINOR,FLUTTER_VERSION_PATCH,FLUTTER_VERSION_BUILD\r\n#define VERSION_AS_STRING FLUTTER_VERSION\r\nVALUE "ProductName", "Bistre" "\\0"\r\n',
      'crates/bistre-core/src/mcp/client.rs':
          '"clientInfo": { "name": "Bistre", "version": crate::CORE_VERSION }',
    });
    final goodErrors = <String>[];
    checkSingleVersionSource(good.$1, goodErrors);
    expect(goodErrors, isEmpty, reason: goodErrors.join('\n'));

    final bad = _repo(<String, Object>{
      'Cargo.toml': '[workspace.package]\nversion = "1.2.3"\n',
      'apps/bistre_app/pubspec.yaml': 'version: 1.3.0+1\n',
      'apps/bistre_app/windows/runner/runner.rc': '#define VERSION_AS_NUMBER 1,0,0,0\r\nVALUE "ProductName", "bistre_app" "\\0"\r\n',
      'crates/bistre-core/src/mcp/client.rs': '"version": "0.1.0"',
    });
    final badErrors = <String>[];
    checkSingleVersionSource(bad.$1, badErrors);
    final joined = badErrors.join('\n');
    expect(joined, contains('!= apps/bistre_app/pubspec.yaml version 1.3.0'));
    expect(
      joined,
      contains('runner.rc must take its version from FLUTTER_VERSION'),
    );
    expect(joined, contains('generator boilerplate'));
    expect(joined, contains('must use crate::CORE_VERSION'));

    final splitGood = _repo(<String, Object>{
      'Cargo.toml': '[workspace.package]\nversion = "1.2.3"\n',
      'apps/bistre_app/pubspec.yaml': 'version: 1.2.3+4\n',
      'crates/bistre-core/src/mcp/client.rs': 'pub struct McpClient;\n',
      'crates/bistre-core/src/mcp/http_session.rs':
          '"clientInfo": { "name": "Bistre", "version": crate::CORE_VERSION }',
      'crates/bistre-core/src/mcp/mcp_stdio.rs':
          '"clientInfo": { "name": "Bistre", "version": crate::CORE_VERSION }',
    });
    final splitGoodErrors = <String>[];
    checkSingleVersionSource(splitGood.$1, splitGoodErrors);
    expect(splitGoodErrors, isEmpty, reason: splitGoodErrors.join('\n'));

    final splitBad = _repo(<String, Object>{
      'Cargo.toml': '[workspace.package]\nversion = "1.2.3"\n',
      'apps/bistre_app/pubspec.yaml': 'version: 1.2.3+4\n',
      'crates/bistre-core/src/mcp/http_session.rs':
          '"clientInfo": { "name": "Bistre", "version": crate::CORE_VERSION }',
      'crates/bistre-core/src/mcp/mcp_stdio.rs':
          '"clientInfo": { "name": "Bistre", "version": "1.2.3" }',
    });
    final splitBadErrors = <String>[];
    checkSingleVersionSource(splitBad.$1, splitBadErrors);
    expect(
      splitBadErrors.join('\n'),
      contains('mcp_stdio.rs hardcodes a version literal'),
    );
  });

  test('heading slugs follow GitHub rules', () {
    expect(headingSlug('1. Identity & North Star'), '1-identity--north-star');
    expect(headingSlug('Batch 1 \u2014 `QC` Storage'), 'batch-1--qc-storage');
    expect(
      headingSlug('3.5 Offline Vector Iconography'),
      '35-offline-vector-iconography',
    );
  });

  test('test retries, unconditional skips, and vacuous self-comparisons are rejected', () {
    final errors = _run(checkNoTestRetries, <String, Object>{
      'apps/bistre_app/test/a_test.dart': "test('x', () { expect(foo, foo); }, retry: 3);\ntest('s', () {}, skip: true);\n",
      'apps/bistre_app/test/b_test.dart':
          "test('y', () {}, skip: !Platform.isWindows);\n",
      'crates/a/src/tests.rs': '#[ignore]\nfn t() { assert_eq!(0, 0); }\n',
      '.config/nextest.toml': '[profile.default]\nretries = 2\n',
    });
    final joined = errors.join('\n');
    expect(joined, contains('a_test.dart retries a test'));
    expect(joined, contains('a_test.dart unconditionally skips a test'));
    expect(joined, contains('a_test.dart:1 compares `foo` to itself'));
    expect(joined, contains('tests.rs uses #[ignore]'));
    expect(joined, contains('tests.rs:2 compares `0` to itself'));
    expect(joined, contains('nextest.toml configures nextest retries'));
    expect(errors, hasLength(6), reason: joined);
  });

  test('Rust errors dropped into a silent early return are rejected', () {
    final errors = _run(checkNoSilentRustSkips, <String, Object>{
      'crates/a/src/lib.rs': 'fn t() {\n    let dir = tempdir().ok();\n    let Some(dir) = dir else { return };\n}\n',
      'crates/b/src/lib.rs': 'fn t() -> R {\n    let s = open()\n        .ok();\n    let Some(mut s) = s else {\n        return Ok(());\n    };\n}\n',
      'crates/c/src/lib.rs':
          'fn t() -> R {\n    let dir = tempdir()?;\n    Ok(())\n}\n',
      'crates/d/src/lib.rs': 'fn t() {\n    let x = a().ok();\n    let Some(y) = other else { return };\n}\n',
      'crates/e/src/lib.rs': 'fn t() {\n    let key = gen();\n    assert!(key.is_ok());\n    let Ok(key) = key else { return };\n}\n',
      'crates/f/src/lib.rs': 'fn t() {\n    let Ok(h) = h else {\n        warn();\n        return;\n    };\n}\n',
    });
    final joined = errors.join('\n');
    expect(joined, contains('crates/a/src/lib.rs: `dir`'));
    expect(joined, contains('crates/b/src/lib.rs: `s`'));
    expect(joined, contains('crates/e/src/lib.rs: `key`'));
    expect(errors, hasLength(3), reason: joined);
  });

  test('font budget gate fails when bundled fonts exceed 2 MiB', () {
    final errors = _run(checkSecretsAndArtifacts, <String, Object>{
      'apps/bistre_app/assets/fonts/A.ttf': List<int>.filled(
        maxTrackedFileBytes + 100,
        0,
      ),
      'apps/bistre_app/assets/fonts/B.ttf': List<int>.filled(
        maxTrackedFileBytes + 100,
        0,
      ),
    });
    expect(errors.join('\n'), contains('[font-budget]'));
  });

  test('single version source accepts SemVer prereleases', () {
    final pre = _repo(<String, Object>{
      'Cargo.toml': '[workspace.package]\nversion = "1.2.3-rc.1"\n',
      'apps/bistre_app/pubspec.yaml': 'version: 1.2.3-rc.1+4\n',
      'apps/bistre_app/windows/runner/runner.rc': '#define VERSION_AS_NUMBER FLUTTER_VERSION_MAJOR,FLUTTER_VERSION_MINOR,FLUTTER_VERSION_PATCH,FLUTTER_VERSION_BUILD\r\n#define VERSION_AS_STRING FLUTTER_VERSION\r\nVALUE "ProductName", "Bistre" "\\0"\r\n',
      'crates/bistre-core/src/mcp/client.rs':
          '"clientInfo": { "name": "Bistre", "version": crate::CORE_VERSION }',
    });
    final preErrors = <String>[];
    checkSingleVersionSource(pre.$1, preErrors);
    expect(preErrors, isEmpty, reason: preErrors.join('\n'));
  });

  test(
    'single version source flags drifted README release URLs and badges',
    () {
      final drifted = _repo(<String, Object>{
        'Cargo.toml': '[workspace.package]\nversion = "2.1.0"\n',
        'apps/bistre_app/pubspec.yaml': 'version: 2.1.0+23\n',
        'README.md':
            'https://github.com/baros4294/bistre/releases/download/v1.7.0/bistre-v1.7.0-windows-x64-setup.exe\n'
            'https://img.shields.io/badge/version-v1.7.0-9C5D18 alt="Version v1.7.0"\n',
      });
      final errors = <String>[];
      checkSingleVersionSource(drifted.$1, errors);
      final joined = errors.join('\n');
      expect(
        joined,
        contains(
          '[version-sync] README.md release URL references v1.7.0 != Cargo.toml 2.1.0.',
        ),
      );
      expect(
        joined,
        contains(
          '[version-sync] README.md artifact filename references v1.7.0 != Cargo.toml 2.1.0.',
        ),
      );
      expect(
        joined,
        contains(
          '[version-sync] README.md version badge references v1.7.0 != Cargo.toml 2.1.0.',
        ),
      );
      expect(
        joined,
        contains(
          '[version-sync] README.md version badge alt text references v1.7.0 != Cargo.toml 2.1.0.',
        ),
      );
      expect(errors, hasLength(4), reason: joined);

      final synced = _repo(<String, Object>{
        'Cargo.toml': '[workspace.package]\nversion = "2.1.0"\n',
        'apps/bistre_app/pubspec.yaml': 'version: 2.1.0+23\n',
        'README.md':
            'https://github.com/baros4294/bistre/releases/download/v2.1.0/bistre-v2.1.0-windows-x64-setup.exe\n'
            'https://img.shields.io/badge/version-v2.1.0-9C5D18 alt="Version v2.1.0"\n',
      });
      final syncedErrors = <String>[];
      checkSingleVersionSource(synced.$1, syncedErrors);
      expect(syncedErrors, isEmpty, reason: syncedErrors.join('\n'));
    },
  );

  test('dependency budget rejects bloated Cargo.lock', () {
    final lock = List<String>.generate(
      maxCargoLockPackages + 1,
      (i) => '[[package]]\nname = "crate_$i"\nversion = "0.1.0"\n',
    ).join('\n');
    final (root, _) = _repo(<String, Object>{'Cargo.lock': lock});
    final errors = <String>[];
    checkDependencyBudget(root, errors);
    expect(errors.join('\n'), contains('[deps-budget]'));
  });

  test('desktop renderer gate enforces Impeller default with BISTRE_IMPELLER fallback', () {
    final bad = _repo(<String, Object>{
      'apps/bistre_app/windows/runner/main.cpp':
          'project.set_impeller_switch(flutter::ImpellerSwitch::Disabled);\n',
      'apps/bistre_app/linux/runner/my_application.cc':
          'fl_dart_project_set_enable_impeller(project, FALSE);\n',
    });
    final errors = <String>[];
    checkDesktopRendererDefault(bad.$1, errors);
    expect(errors, hasLength(2), reason: errors.join('\n'));
  });
}
