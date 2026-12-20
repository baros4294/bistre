import 'dart:convert';
import 'dart:io';

import 'package:bistre_guard/bistre_guard.dart';
import 'package:bistre_guard/policy_lock.dart';
import 'package:bistre_guard/rust_ast_gate.dart' show resolveAstLinterBinary;
import 'package:test/test.dart';

Directory _findRepoRoot() {
  var dir = Directory.current.absolute;
  while (true) {
    if (File('${dir.path}/AGENTS.md').existsSync() &&
        File('${dir.path}/Cargo.toml').existsSync()) {
      return dir;
    }
    if (dir.parent.path == dir.path) return Directory.current.absolute;
    dir = dir.parent;
  }
}

void _writeFile(Directory root, String rel, List<int> bytes) {
  File('${root.path}/$rel')
    ..parent.createSync(recursive: true)
    ..writeAsBytesSync(bytes);
}

void main() {
  final repoRoot = _findRepoRoot();

  test('native bistre-lint-ast --guard matches Dart runRepoGuards on live repo', () {
    final bin = resolveAstLinterBinary(repoRoot, autoBuild: false);
    if (bin == null) {
      // Binary not yet built in this environment; confirm Dart guard runs cleanly.
      final dartRes = runRepoGuards(repoRoot, includeRustAst: false);
      expect(dartRes.errors, isEmpty);
      return;
    }

    final dartRes = runRepoGuards(repoRoot);
    final nativeRes = Process.runSync(bin.path, <String>[
      '--guard',
      '--format',
      'jsonl',
      '--root',
      repoRoot.path,
    ], workingDirectory: repoRoot.path);

    expect(nativeRes.exitCode, anyOf(0, 1));
    final nativeLines = (nativeRes.stdout as String)
        .split('\n')
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty)
        .toList();
    expect(
      nativeRes.exitCode == 0,
      dartRes.isValid,
      reason:
          'native exit=${nativeRes.exitCode} (${nativeLines.take(5).join('\n')}) '
          'vs dart valid=${dartRes.isValid} (${dartRes.errors.take(5).join('\n')})',
    );
  });

  test('native bistre-lint-ast --guard catches synthetic policy tamper and violations', () {
    final bin = resolveAstLinterBinary(repoRoot, autoBuild: false);
    final tmp = Directory.systemTemp.createTempSync('bistre_native_guard_');
    try {
      _writeFile(
        tmp,
        'AGENTS.md',
        utf8.encode('# Agents\nUpdate documentation in the same change.\n'),
      );
      _writeFile(
        tmp,
        'Cargo.toml',
        utf8.encode('[workspace]\n[workspace.package]\nversion = "0.1.0"\n'),
      );
      _writeFile(tmp, 'justfile', utf8.encode('default:\n\techo hi\n'));
      _writeFile(
        tmp,
        policyLockRelPath,
        utf8.encode(
          jsonEncode(<String, Object?>{
            'ratchets': compiledNumericRatchets(),
            'files': <String, String>{'justfile': '0' * 64},
          }),
        ),
      );
      final modelId = const <String>['gpt', '-4.1'].join();
      _writeFile(tmp, 'crates/demo/src/lib.rs', <int>[
        0xEF,
        0xBB,
        0xBF,
        ...utf8.encode(
          'pub fn f() {\r\n    let _ = 1;\r\n    let m = "$modelId";\r\n}\r\n',
        ),
      ]);
      _writeFile(
        tmp,
        '.github/workflows/ci.yml',
        utf8.encode(
          'name: CI\non: push\njobs:\n  b:\n    runs-on: ubuntu-latest\n'
          '    steps:\n      - uses: actions/checkout@v4\n'
          '      - run: echo \${{ github.ref }}\n',
        ),
      );

      final dartRes = runRepoGuards(
        tmp,
        includeRustAst: false,
        includeI18n: false,
      );
      expect(dartRes.isValid, isFalse);
      if (bin == null) return;

      final nativeRes = Process.runSync(bin.path, <String>[
        '--guard',
        '--format',
        'jsonl',
        '--no-cache',
        '--no-i18n',
        '--root',
        tmp.path,
      ], workingDirectory: tmp.path);
      expect(nativeRes.exitCode, 1);
      final rules = <String>{
        for (final line in (nativeRes.stdout as String).split('\n'))
          if (line.trim().isNotEmpty)
            (jsonDecode(line) as Map<String, dynamic>)['rule'] as String,
      };
      expect(rules, contains('policy-lock'));
      expect(rules, contains('encoding'));
      expect(rules, contains('eol-hygiene'));
      expect(rules, contains('error-silencing'));
      expect(rules, contains('hardcoded-model'));
      expect(rules, contains('ci-security'));
    } finally {
      tmp.deleteSync(recursive: true);
    }
  });

  test(
    'resolveAstLinterBinary rejects stale binaries when autoBuild is false',
    () {
      final tmp = Directory.systemTemp.createTempSync('bistre_ast_stale_');
      try {
        final ext = Platform.isWindows ? '.exe' : '';
        final srcFile = File('${tmp.path}/tools/bistre-lint-ast/src/main.rs')
          ..parent.createSync(recursive: true)
          ..writeAsStringSync('fn main() {}\n');
        File('${tmp.path}/tools/bistre-lint-ast/Cargo.toml')
          ..writeAsStringSync('[package]\nname = "bistre-lint-ast"\n');
        final releaseBin =
            File('${tmp.path}/target/release/bistre-lint-ast$ext')
              ..parent.createSync(recursive: true)
              ..writeAsBytesSync(const <int>[0]);
        final debugBin = File('${tmp.path}/target/debug/bistre-lint-ast$ext')
          ..parent.createSync(recursive: true)
          ..writeAsBytesSync(const <int>[0]);

        final now = DateTime.now();
        final staleTime = now.subtract(const Duration(minutes: 5));
        releaseBin.setLastModifiedSync(staleTime);
        debugBin.setLastModifiedSync(staleTime);
        srcFile.setLastModifiedSync(now);

        expect(resolveAstLinterBinary(tmp, autoBuild: false), isNull);

        releaseBin.setLastModifiedSync(now.add(const Duration(seconds: 5)));
        expect(
          resolveAstLinterBinary(tmp, autoBuild: false)?.path,
          releaseBin.path,
        );
      } finally {
        tmp.deleteSync(recursive: true);
      }
    },
  );

  test('git hooks invoke content-hashed AOT runner instead of .bistre-local/bin/bistre_guard', () {
    final preCommit = File('${repoRoot.path}/.githooks/pre-commit')
        .readAsStringSync();
    final prePush = File('${repoRoot.path}/.githooks/pre-push')
        .readAsStringSync();

    for (final hook in <String>[preCommit, prePush]) {
      expect(hook, isNot(contains('.bistre-local/bin/bistre_guard')));
      expect(hook, contains('tools/bistre_guard/scripts/run_aot.sh'));
      expect(hook, contains('MINGW*|MSYS*|CYGWIN*'));
    }
    expect(preCommit, contains('bistre_guard pre-commit'));
    expect(prePush, contains('bistre_guard pre-push'));
  });
}
