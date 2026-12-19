import 'dart:convert';
import 'dart:io';

import 'generated_files.dart';
import 'guard_violation.dart';
import 'policy_lock.dart';

/// Resolves the `bistre-lint-ast` native binary, building it on demand if missing or stale.
File? resolveAstLinterBinary(Directory repoRoot, {bool autoBuild = true}) {
  final ext = Platform.isWindows ? '.exe' : '';
  final debugBin = File('${repoRoot.path}/target/debug/bistre-lint-ast$ext');
  final releaseBin = File(
    '${repoRoot.path}/target/release/bistre-lint-ast$ext',
  );
  final crateDir = Directory('${repoRoot.path}/tools/bistre-lint-ast');
  if (!crateDir.existsSync()) return null;

  final newestSrcMtime = _newestSourceMtime(crateDir);
  for (final candidate in <File>[releaseBin, debugBin]) {
    if (candidate.existsSync()) {
      final binMtime = candidate.statSync().modified;
      if (!binMtime.isBefore(newestSrcMtime)) {
        return candidate;
      }
    }
  }

  if (!autoBuild) {
    return releaseBin.existsSync()
        ? releaseBin
        : (debugBin.existsSync() ? debugBin : null);
  }

  final build = Process.runSync(
    'cargo',
    const <String>['build', '--locked', '--release', '-p', 'bistre-lint-ast'],
    workingDirectory: repoRoot.path,
    runInShell: Platform.isWindows,
  );
  if (build.exitCode == 0 && releaseBin.existsSync()) {
    return releaseBin;
  }
  return null;
}

/// Runs the `syn`-based `bistre-lint-ast` linter over workspace `.rs` files (or in-memory
/// staged [blobSources]) and enforces the monotonic shrinking `pre_2b_ast_allowlist`.
List<GuardViolation> runRustAstGate(
  Directory repoRoot,
  List<String> files, {
  Map<String, String>? blobSources,
  List<int>? Function(String rel)? readBytes,
  bool applyPre2bAllowlist = true,
  bool autoBuild = true,
}) {
  final rsFiles = <String>[
    for (final rel in files)
      if (rel.endsWith('.rs') &&
          (rel.startsWith('crates/') ||
              rel.startsWith('tools/bistre-lint-ast/')) &&
          !isExactGeneratedFile(rel))
        rel,
  ]..sort();
  if (rsFiles.isEmpty) return const <GuardViolation>[];

  final bin = resolveAstLinterBinary(repoRoot, autoBuild: autoBuild);
  if (bin == null) {
    return <GuardViolation>[
      const GuardViolation(
        file: 'tools/bistre-lint-ast/Cargo.toml',
        line: 1,
        rule: 'rust-ast-linter',
        severity: 'error',
        message: 'bistre-lint-ast binary is missing and could not be built.',
        fixHint: 'Run `cargo build --locked -p bistre-lint-ast` and retry.',
      ),
    ];
  }

  final ProcessResult res;
  if (blobSources != null) {
    final payload = <String, String>{
      for (final rel in rsFiles)
        if (blobSources.containsKey(rel)) rel: blobSources[rel]!,
    };
    res = _runWithTempPayload(
      bin.path,
      '--blobs-file',
      jsonEncode(payload),
      repoRoot.path,
    );
  } else {
    // Pass only newline-separated paths (~6 KiB) so native Rust reads files directly off disk.
    res = _runWithTempPayload(
      bin.path,
      '--paths-file',
      rsFiles.join('\n'),
      repoRoot.path,
      extraArgs: <String>['--root', repoRoot.path],
    );
  }

  if (res.exitCode != 0 && res.exitCode != 1) {
    return <GuardViolation>[
      GuardViolation(
        file: 'tools/bistre-lint-ast',
        line: 1,
        rule: 'rust-ast-linter',
        severity: 'error',
        message: 'bistre-lint-ast failed (exit ${res.exitCode}): ${res.stderr}',
        fixHint: 'Run `cargo test -p bistre-lint-ast` to diagnose.',
      ),
    ];
  }

  final rawViolations = <GuardViolation>[];
  for (final line in (res.stdout as String).split('\n')) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) continue;
    final decoded = jsonDecode(trimmed) as Map<String, dynamic>;
    rawViolations.add(
      GuardViolation(
        file: decoded['file'] as String? ?? '',
        line: decoded['line'] as int? ?? 0,
        rule: decoded['rule'] as String? ?? 'rust-ast',
        severity: decoded['severity'] as String? ?? 'error',
        message: decoded['message'] as String? ?? '',
        fixHint: decoded['fix_hint'] as String? ?? '',
      ),
    );
  }

  if (!applyPre2bAllowlist) return rawViolations;

  final lock = loadPolicyLock(repoRoot, readBytes: readBytes);
  final rawAllow = lock?['pre_2b_ast_allowlist'];
  final allowlist = rawAllow is Map<String, dynamic>
      ? <String, int>{
          for (final e in rawAllow.entries)
            if (e.value is int) e.key: e.value as int,
        }
      : const <String, int>{};

  final countsByKey = <String, int>{};
  final byKey = <String, List<GuardViolation>>{};
  for (final v in rawViolations) {
    final key = '${v.file}::${v.rule}';
    countsByKey[key] = (countsByKey[key] ?? 0) + 1;
    byKey.putIfAbsent(key, () => <GuardViolation>[]).add(v);
  }

  final out = <GuardViolation>[];
  for (final entry in byKey.entries) {
    final cap = allowlist[entry.key] ?? 0;
    if (entry.value.length > cap) {
      // Emit every finding beyond the allowlisted pre-2B baseline.
      out.addAll(entry.value.skip(cap));
    }
  }

  // Monotonic shrink check: if a pre-2B item was fixed, fail until it is pruned from policy.lock.json.
  final scannedSet = rsFiles.toSet();
  for (final entry in allowlist.entries) {
    final sep = entry.key.indexOf('::');
    if (sep < 0) continue;
    final rel = entry.key.substring(0, sep);
    if (!scannedSet.contains(rel)) continue;
    final actual = countsByKey[entry.key] ?? 0;
    if (actual < entry.value) {
      out.add(
        GuardViolation(
          file: policyLockRelPath,
          line: 1,
          rule: 'policy-lock',
          severity: 'error',
          message:
              'Stale pre_2b_ast_allowlist entry `${entry.key}` (baseline ${entry.value}, now $actual). Tighten the baseline.',
          fixHint: 'Update `pre_2b_ast_allowlist` via interactive `just policy-rehash` to lock in the improvement.',
        ),
      );
    }
  }
  return out;
}

/// Runs the single-pass native Rust workspace scanner (`--workspace-scan`) covering encoding,
/// secrets/artifacts, prose/emoji, external inspiration mentions, models/brands, and per-file
/// code hygiene. Returns `null` when the native binary is absent so Dart falls back cleanly.
List<String>? runNativeWorkspaceScan(
  Directory repoRoot,
  List<String> files, {
  bool autoBuild = false,
}) {
  if (files.isEmpty) return const <String>[];
  final bin = resolveAstLinterBinary(repoRoot, autoBuild: autoBuild);
  if (bin == null) return null;
  final res = _runWithTempPayload(
    bin.path,
    '--paths-file',
    files.join('\n'),
    repoRoot.path,
    extraArgs: <String>['--workspace-scan', '--root', repoRoot.path],
  );
  if (res.exitCode != 0 && res.exitCode != 1) return null;
  final errors = <String>[];
  for (final line in (res.stdout as String).split('\n')) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) continue;
    final decoded = jsonDecode(trimmed) as Map<String, dynamic>;
    final msg = decoded['message'] as String? ?? '';
    if (msg.isNotEmpty) errors.add(msg);
  }
  return errors;
}

ProcessResult _runWithTempPayload(
  String executable,
  String flag,
  String payload,
  String workingDir, {
  List<String> extraArgs = const <String>[],
}) {
  final tmpDir = Directory.systemTemp.createTempSync('bistre_ast_');
  try {
    final payloadFile = File('${tmpDir.path}/payload.txt')
      ..writeAsStringSync(payload);
    return Process.runSync(executable, <String>[
      ...extraArgs,
      flag,
      payloadFile.path,
    ], workingDirectory: workingDir);
  } finally {
    tmpDir.deleteSync(recursive: true);
  }
}

DateTime _newestSourceMtime(Directory dir) {
  var newest = DateTime.fromMillisecondsSinceEpoch(0);
  for (final entity in dir.listSync(recursive: true)) {
    if (entity is! File) continue;
    final p = entity.path;
    if (!p.endsWith('.rs') && !p.endsWith('Cargo.toml')) continue;
    final m = entity.statSync().modified;
    if (m.isAfter(newest)) newest = m;
  }
  return newest;
}
