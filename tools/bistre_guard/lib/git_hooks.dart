import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bistre_i18n/cli_ui.dart';

import 'bistre_guard.dart';
import 'check_all.dart';
import 'generated_files.dart';
import 'guard_violation.dart';
import 'policy_lock.dart';
import 'receipt.dart';
import 'runner/guard_cli_report.dart' show violationToCard;
import 'rust_ast_gate.dart';

export 'receipt.dart';

/// Reads a single staged git index blob via `git show :path`.
/// Never reads the dirty working tree.
Uint8List? readStagedBlob(Directory repoRoot, String relPath) {
  final res = Process.runSync(
    'git',
    <String>['show', ':$relPath'],
    workingDirectory: repoRoot.path,
    stdoutEncoding: null,
  );
  if (res.exitCode != 0) return null;
  final out = res.stdout;
  if (out is Uint8List) return out;
  if (out is List<int>) return Uint8List.fromList(out);
  return null;
}

List<String> _listGitDiffCached(Directory repoRoot, List<String> extraArgs) {
  final res = Process.runSync('git', <String>[
    'diff',
    '--cached',
    '--name-only',
    ...extraArgs,
    '-z',
  ], workingDirectory: repoRoot.path);
  if (res.exitCode != 0) {
    throw StateError('git diff --cached failed: ${res.stderr}');
  }
  return (res.stdout as String)
      .split('\u0000')
      .where((p) => p.isNotEmpty)
      .toList()
    ..sort();
}

/// Lists all staged (Added/Copied/Modified/Renamed) files in the git index.
List<String> listStagedFiles(Directory repoRoot) =>
    _listGitDiffCached(repoRoot, const <String>['--diff-filter=ACMR']);

/// Lists all staged deleted files (including old paths of renames) in the git index.
List<String> listStagedDeletedFiles(Directory repoRoot) => _listGitDiffCached(
  repoRoot,
  const <String>['--diff-filter=D', '--no-renames'],
);

/// Lists every file currently present in the git index (`git ls-files -z`).
List<String> listIndexFiles(Directory repoRoot) {
  final res = Process.runSync('git', const <String>[
    'ls-files',
    '-z',
  ], workingDirectory: repoRoot.path);
  if (res.exitCode != 0) {
    throw StateError('git ls-files failed: ${res.stderr}');
  }
  return (res.stdout as String)
      .split('\u0000')
      .where((p) => p.isNotEmpty)
      .toList()
    ..sort();
}

/// Batch-reads staged git index blobs (`:<path>`) in a single `git cat-file --batch` call.
/// Never reads dirty working-tree files.
Future<Map<String, Uint8List>> readStagedBlobsBatch(
  Directory repoRoot,
  Iterable<String> relPaths,
) async {
  final ordered = relPaths.toSet().toList()..sort();
  if (ordered.isEmpty) return <String, Uint8List>{};

  final proc = await Process.start('git', const <String>[
    'cat-file',
    '--batch',
  ], workingDirectory: repoRoot.path);
  final outBytesBuilder = BytesBuilder(copy: false);
  final outSub = proc.stdout.listen(outBytesBuilder.add);
  final errFuture = proc.stderr.transform(utf8.decoder).join();

  for (final rel in ordered) {
    proc.stdin.add(utf8.encode(':$rel\n'));
  }
  await proc.stdin.close();
  final code = await proc.exitCode;
  await outSub.cancel();
  final errOut = await errFuture;
  if (code != 0) {
    throw StateError('git cat-file --batch failed ($code): $errOut');
  }

  final raw = outBytesBuilder.takeBytes();
  final result = <String, Uint8List>{};
  var offset = 0;
  for (final rel in ordered) {
    final nl = raw.indexOf(0x0A, offset);
    if (nl < 0) break;
    final header = utf8.decode(raw.sublist(offset, nl)).trim();
    offset = nl + 1;
    if (header.endsWith(' missing')) continue;
    final parts = header.split(' ');
    if (parts.length < 3) continue;
    final size = int.tryParse(parts[2]);
    if (size == null || offset + size > raw.length) break;
    result[rel] = Uint8List.sublistView(raw, offset, offset + size);
    offset += size;
    if (offset < raw.length && raw[offset] == 0x0A) {
      offset += 1;
    }
  }
  return result;
}

/// Fast (<3s) pre-commit verifier operating strictly on staged git index blobs
/// (`git cat-file --batch` over `:path` / `git show :path`), never on dirty working-tree files.
Future<int> runPreCommit(Directory repoRoot, {bool jsonl = false}) async {
  final sw = Stopwatch()..start();
  final staged = listStagedFiles(repoRoot);
  final stagedDeleted = listStagedDeletedFiles(repoRoot);
  if (staged.isEmpty && stagedDeleted.isEmpty) {
    stdout.writeln('OK: pre-commit (no staged files).');
    return 0;
  }

  final indexFiles = listIndexFiles(repoRoot);
  final touchesPolicy =
      staged.contains(policyLockRelPath) ||
      stagedDeleted.contains(policyLockRelPath) ||
      staged.any(isPolicyCoveredFile) ||
      stagedDeleted.any(isPolicyCoveredFile);
  final stagedRsInitial = <String>[
    for (final rel in staged)
      if (rel.endsWith('.rs') && !isExactGeneratedFile(rel)) rel,
  ];
  final touchedCrates = <String>{
    for (final rel in stagedRsInitial)
      if (rel.startsWith('crates/'))
        rel.split('/').take(2).join('/')
      else if (rel.startsWith('tools/bistre-lint-ast/'))
        'tools/bistre-lint-ast',
  };

  // Pre-fetch ONLY the exact staged/needed index blobs in ONE `git cat-file --batch` call.
  final needed = <String>{policyLockRelPath, ...staged};
  if (touchesPolicy) {
    needed.addAll(policyCoveredFiles(indexFiles));
  }
  if (touchedCrates.isNotEmpty) {
    for (final rel in indexFiles) {
      if (!rel.endsWith('.rs') || isExactGeneratedFile(rel)) continue;
      if (touchedCrates.any((prefix) => rel.startsWith('$prefix/'))) {
        needed.add(rel);
      }
    }
  }

  final batchBlobs = await readStagedBlobsBatch(repoRoot, needed);
  Uint8List? getBlob(String rel) =>
      batchBlobs[rel] ?? readStagedBlob(repoRoot, rel);

  final violations = <GuardViolation>[];
  final errors = <String>[];
  if (touchesPolicy) {
    checkPolicyLock(repoRoot, indexFiles, errors, readBytes: getBlob);
  }
  checkMonotonicRatchets(
    repoRoot,
    indexFiles,
    errors,
    readBytes: getBlob,
    onlyCheckFileLines: staged.toSet(),
  );

  final stageTemp = Directory.systemTemp.createTempSync('bistre_precommit_');
  try {
    final stagedRs = <String>[];
    final stagedDart = <String>[];
    for (final rel in staged) {
      final bytes = getBlob(rel);
      if (bytes == null) continue;
      File('${stageTemp.path}/$rel')
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(bytes);
      if (rel.endsWith('.rs') && !isExactGeneratedFile(rel)) stagedRs.add(rel);
      if (rel.endsWith('.dart') && !isExactGeneratedFile(rel)) {
        stagedDart.add(rel);
      }
    }

    checkStagedBlobsHygiene(stageTemp, staged, errors);
    checkGeneratedFileHeaders(
      stageTemp,
      staged,
      errors,
      readText: (rel) => utf8.decode(getBlob(rel) ?? const <int>[]),
    );

    if (stagedRs.isNotEmpty) {
      final astBlobSources = <String, String>{};
      final astPaths = <String>[];
      for (final rel in indexFiles) {
        if (!rel.endsWith('.rs') || isExactGeneratedFile(rel)) continue;
        if (!touchedCrates.any((p) => rel.startsWith('$p/'))) continue;
        final bytes = getBlob(rel);
        if (bytes == null) continue;
        astPaths.add(rel);
        astBlobSources[rel] = utf8.decode(bytes);
      }
      final stagedRsSet = stagedRs.toSet();
      for (final f in runRustAstGate(
        repoRoot,
        astPaths,
        blobSources: astBlobSources,
        readBytes: getBlob,
      )) {
        if (stagedRsSet.contains(f.file) || f.file == policyLockRelPath) {
          violations.add(f);
        }
      }
    }

    if (stagedRs.isNotEmpty) {
      final fmtRs = await Process.run('rustfmt', <String>[
        '--edition',
        '2024',
        '--check',
        for (final rel in stagedRs) '${stageTemp.path}/$rel',
      ], runInShell: Platform.isWindows);
      if (fmtRs.exitCode != 0) {
        errors.add(
          '[fmt] ${stagedRs.first}:1 staged Rust file(s) are not formatted; run `just fmt` and re-stage.',
        );
      }
    }
    if (stagedDart.isNotEmpty) {
      final fmtDart = await Process.run('dart', <String>[
        'format',
        '--output=none',
        '--set-exit-if-changed',
        for (final rel in stagedDart) '${stageTemp.path}/$rel',
      ], runInShell: Platform.isWindows);
      if (fmtDart.exitCode != 0) {
        errors.add(
          '[fmt] ${stagedDart.first}:1 staged Dart file(s) are not formatted; run `just fmt` and re-stage.',
        );
      }
    }
  } finally {
    stageTemp.deleteSync(recursive: true);
  }

  for (final e in errors) {
    violations.add(GuardViolation.fromLegacyError(e));
  }

  sw.stop();
  final reporter = TerminalReporter.auto();
  if (violations.isNotEmpty) {
    if (jsonl) {
      for (final v in violations) {
        stdout.writeln(v.toJsonLine());
      }
    } else {
      for (final v in violations.take(
        BistreLayoutTokens.defaultMaxViolations,
      )) {
        stderr.writeln(
          renderDiagnosticCard(
            violationToCard(v),
            reporter.style,
            repoRoot: repoRoot,
          ),
        );
      }
      stderr.writeln(
        reporter.renderVerdict(
          passed: false,
          title: 'pre-commit failed',
          summary: '${violations.length} staged-blob violation(s) detected.',
          elapsedMs: sw.elapsedMilliseconds,
        ),
      );
    }
    return 1;
  }

  final detail = stagedDeleted.isEmpty
      ? 'verified ${staged.length} staged blob(s)'
      : staged.isEmpty
      ? 'verified ${stagedDeleted.length} staged deletion(s)'
      : 'verified ${staged.length} staged blob(s), ${stagedDeleted.length} deletion(s)';
  stdout.writeln(
    reporter.renderCheckRow(
      CheckStatus.pass,
      'pre-commit',
      detail: detail,
      elapsedMs: sw.elapsedMilliseconds,
    ),
  );
  return 0;
}

/// Checks whether any pushed ref range modifies `crates/**`.
bool pushRangeTouchesCrates(Directory repoRoot, List<String> refLines) {
  const zeroSha = '0000000000000000000000000000000000000000';
  for (final raw in refLines) {
    final parts = raw.trim().split(RegExp(r'\s+'));
    if (parts.length < 4) continue;
    final localSha = parts[1];
    final remoteSha = parts[3];
    if (localSha == zeroSha) continue;
    final List<String> diffArgs = remoteSha == zeroSha
        ? <String>[
            'diff-tree',
            '--no-commit-id',
            '--name-only',
            '-r',
            localSha,
            '--',
            'crates/',
          ]
        : <String>[
            'diff',
            '--name-only',
            '$remoteSha..$localSha',
            '--',
            'crates/',
          ];
    final res = Process.runSync(
      'git',
      diffArgs,
      workingDirectory: repoRoot.path,
    );
    if (res.exitCode != 0 || (res.stdout as String).trim().isNotEmpty) {
      return true;
    }
  }
  return false;
}

/// Pre-push gate: clean tree, full `just check-all`, mandatory real FFI test on `crates/**`
/// edits, TOCTOU tree-SHA verification, and HMAC-SHA256 signed verification receipt.
Future<int> runPrePush(Directory repoRoot, List<String> refLines) async {
  if (!isWorkingTreeClean(repoRoot)) {
    stderr.writeln(
      'PRE-PUSH ERROR: working tree has uncommitted changes; commit or stash before pushing.',
    );
    return 1;
  }

  final before = readGitHeadTree(repoRoot);
  if (before == null) {
    stderr.writeln('PRE-PUSH ERROR: could not resolve git HEAD^{tree}.');
    return 1;
  }

  const zeroSha = '0000000000000000000000000000000000000000';
  for (final raw in refLines) {
    final parts = raw.trim().split(RegExp(r'\s+'));
    if (parts.length < 4) continue;
    final localSha = parts[1];
    if (localSha == zeroSha) continue;
    final refTree = Process.runSync('git', <String>[
      'rev-parse',
      '$localSha^{tree}',
    ], workingDirectory: repoRoot.path);
    if (refTree.exitCode != 0 ||
        (refTree.stdout as String).trim() != before.treeSha) {
      stderr.writeln(
        'PRE-PUSH ERROR: pushed ref $localSha does not match checked-out HEAD tree ${before.treeSha}.',
      );
      return 1;
    }
  }

  final checkCode = await runFastCheckAll(repoRoot);
  if (checkCode != 0) return checkCode;

  final touchesCrates = pushRangeTouchesCrates(repoRoot, refLines);
  if (touchesCrates) {
    stdout.writeln(
      '==> pre-push: crates/** changed; running mandatory real FFI round-trip test',
    );
    final ffiCode = await _runRealFfiRoundtripTest(repoRoot);
    if (ffiCode != 0) {
      stderr.writeln(
        'PRE-PUSH ERROR: mandatory real FFI round-trip test failed (exit $ffiCode).',
      );
      return ffiCode;
    }
  }

  if (!isWorkingTreeClean(repoRoot)) {
    stderr.writeln(
      'PRE-PUSH ERROR: working tree mutated during verification; aborting push.',
    );
    return 1;
  }
  final after = readGitHeadTree(repoRoot);
  if (after == null || after.treeSha != before.treeSha) {
    stderr.writeln(
      'PRE-PUSH ERROR: HEAD^{tree} changed during verification (TOCTOU detected).',
    );
    return 1;
  }

  writeVerificationReceipt(
    repoRoot,
    treeSha: after.treeSha,
    headSha: after.headSha,
    ffiTested: touchesCrates,
  );
  final verifyErr = verifyVerificationReceipt(
    repoRoot,
    expectedTreeSha: after.treeSha,
    requireFfiTested: touchesCrates,
  );
  if (verifyErr != null) {
    stderr.writeln('PRE-PUSH ERROR: $verifyErr');
    return 1;
  }
  final reporter = TerminalReporter.auto();
  stdout.writeln(
    reporter.renderCheckRow(
      CheckStatus.pass,
      'pre-push',
      detail: 'verified tree ${after.treeSha} (ffi_tested=$touchesCrates)',
    ),
  );
  return 0;
}

Future<int> _runRealFfiRoundtripTest(Directory repoRoot) async {
  final build = await Process.start(
    'cargo',
    const <String>['build', '--locked', '-p', 'bistre-ffi'],
    workingDirectory: repoRoot.path,
    mode: ProcessStartMode.inheritStdio,
    runInShell: Platform.isWindows,
  );
  final buildCode = await build.exitCode;
  if (buildCode != 0) return buildCode;

  final libFile = Platform.isWindows
      ? File('${repoRoot.path}/target/debug/bistre_ffi.dll')
      : Platform.isMacOS
      ? File('${repoRoot.path}/target/debug/libbistre_ffi.dylib')
      : File('${repoRoot.path}/target/debug/libbistre_ffi.so');
  if (!libFile.existsSync()) {
    stderr.writeln(
      'PRE-PUSH ERROR: expected built FFI library at ${libFile.path}.',
    );
    return 1;
  }

  final hookModeFile = File(
    '${repoRoot.path}/apps/bistre_app/.dart_tool/bistre_hook_mode.json',
  );
  hookModeFile.parent.createSync(recursive: true);
  hookModeFile.writeAsStringSync(
    '${jsonEncode(<String, String>{'prebuilt_ffi_lib': libFile.absolute.path.replaceAll('\\', '/')})}\n',
  );
  try {
    final testProc = await Process.start(
      'flutter',
      const <String>['test', 'test/ffi_roundtrip_test.dart'],
      workingDirectory: '${repoRoot.path}/apps/bistre_app',
      mode: ProcessStartMode.inheritStdio,
      runInShell: Platform.isWindows,
    );
    return await testProc.exitCode;
  } finally {
    if (hookModeFile.existsSync()) {
      hookModeFile.deleteSync();
    }
  }
}
