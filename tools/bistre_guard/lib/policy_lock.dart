import 'dart:convert';
import 'dart:io';

import 'generated_files.dart';
import 'guard_violation.dart';
import 'quality_gates.dart'
    show maxEngineClientMethods, maxFolioControllerLines;
import 'rust_static_perf_gates.dart' show checkRustStaticPerfSlop;
import 'sha256.dart';
import 'sloc_and_splinter_gates.dart';
import 'static_gates.dart'
    show
        maxCargoLockPackages,
        maxDuplicateCargoCrates,
        maxTotalFontBytes,
        maxTrackedFileBytes;
import 'test_hygiene_gates.dart'
    show
        checkTestHygiene,
        maxFakeGatewayBytes,
        maxFlutterSupportFiles,
        maxFlutterTestFiles,
        maxFlutterTestSuiteRuntimeMs,
        maxGoldenBaselines,
        minFlutterTestAssertionsPer100Sloc;
import 'writing_gates.dart'
    show
        maxAgentsBytes,
        maxAgentsInvariants,
        maxAgentsLines,
        maxDocsTotalBytes,
        maxSessionStateBytes,
        maxSessionStateLines;

export 'sloc_report.dart' show checkMonotonicRatchets;

/// Path to the tamper-evident policy lockfile (SHA-256 hashes + monotonic ratchets).
const String policyLockRelPath = '.guard/policy.lock.json';

/// Monotonic structural ratchets.
const int maxFilesPerDir = 25;
const int maxFileLines = maxFileSloc;

/// Allowed root-level Markdown files (blocks unapproved top-level `*.md` sprawl).
const Set<String> rootMdAllowlist = <String>{
  'AGENTS.md',
  'CHANGELOG.md',
  'CODE_OF_CONDUCT.md',
  'CONTRIBUTING.md',
  'README.md',
  'SECURITY.md',
  'THIRD_PARTY_NOTICES.md',
};

/// Exact single files covered by `.guard/policy.lock.json`.
const Set<String> policyExactFiles = <String>{
  'analysis_options.yaml',
  'apps/bistre_app/analysis_options.yaml',
  'clippy.toml',
  'deny.toml',
  'justfile',
};

/// Directory prefixes whose workspace files are all hashed in `.guard/policy.lock.json`.
const List<String> policyCoveredPrefixes = <String>[
  'tools/bistre_guard/',
  'tools/bistre_lints/',
  'tools/bistre_i18n/',
  'tools/bistre-lint-ast/',
  'tools/cli_ui/',
  '.githooks/',
  '.github/scripts/',
  '.github/codeql/',
  'packaging/',
];

/// Returns true if [rel] is a policy-protected file covered by `.guard/policy.lock.json`.
bool isPolicyCoveredFile(String rel) {
  if (policyExactFiles.contains(rel)) return true;
  for (final prefix in policyCoveredPrefixes) {
    if (rel.startsWith(prefix)) return true;
  }
  return false;
}

/// Returns sorted repo-relative paths covered by `.guard/policy.lock.json`.
List<String> policyCoveredFiles(List<String> workspaceFiles) {
  final covered = <String>[
    for (final rel in workspaceFiles)
      if (isPolicyCoveredFile(rel)) rel,
  ]..sort();
  return covered;
}

/// Canonical numeric ratchets compiled into `bistre_guard`.
Map<String, int> compiledNumericRatchets() => <String, int>{
  'max_cargo_lock_packages': maxCargoLockPackages,
  'max_duplicate_cargo_crates': maxDuplicateCargoCrates,
  'max_folio_controller_lines': maxFolioControllerLines,
  'max_engine_client_methods': maxEngineClientMethods,
  'max_files_per_dir': maxFilesPerDir,
  'max_file_lines': maxFileLines,
  'max_test_file_sloc': maxTestFileSloc,
  'max_agents_lines': maxAgentsLines,
  'max_agents_bytes': maxAgentsBytes,
  'max_agents_invariants': maxAgentsInvariants,
  'max_session_state_lines': maxSessionStateLines,
  'max_session_state_bytes': maxSessionStateBytes,
  'max_docs_total_bytes': maxDocsTotalBytes,
  'max_flutter_test_files': maxFlutterTestFiles,
  'max_flutter_support_files': maxFlutterSupportFiles,
  'max_flutter_test_suite_runtime_ms': maxFlutterTestSuiteRuntimeMs,
  'min_flutter_test_assertions_per_100_sloc':
      minFlutterTestAssertionsPer100Sloc,
  'max_fake_gateway_bytes': maxFakeGatewayBytes,
  'max_golden_baselines': maxGoldenBaselines,
  'max_tracked_file_bytes': maxTrackedFileBytes,
  'max_total_font_bytes': maxTotalFontBytes,
};

/// Reads the monotonically shrinking `legacy_hygiene_allowlist` map from [lock].
Map<String, int> readLegacyHygieneAllowlist(Map<String, dynamic>? lock) =>
    readPolicyIntMap(lock?['legacy_hygiene_allowlist']);

/// Reads the monotonically shrinking per-crate `clippy_complexity_baseline` map from [lock].
Map<String, int> readClippyComplexityBaseline(Map<String, dynamic>? lock) =>
    readPolicyIntMap(lock?['clippy_complexity_baseline']);

/// Returns true for production/tooling source directories governed by `max_files_per_dir`.
bool isSourceCodeDir(String dir) {
  if (dir.startsWith('crates/') &&
      (dir.endsWith('/src') || dir.contains('/src/'))) {
    return true;
  }
  if (dir == 'apps/bistre_app/lib' || dir.startsWith('apps/bistre_app/lib/')) {
    return true;
  }
  if (dir.startsWith('tools/') &&
      (dir.endsWith('/lib') ||
          dir.contains('/lib/') ||
          dir.endsWith('/src') ||
          dir.contains('/src/'))) {
    return true;
  }
  return false;
}

/// Reads and parses `.guard/policy.lock.json` (using [readBytes] override when provided).
Map<String, dynamic>? loadPolicyLock(
  Directory repoRoot, {
  List<int>? Function(String rel)? readBytes,
}) {
  final bytes = readBytes != null
      ? readBytes(policyLockRelPath)
      : _readFileBytes(File('${repoRoot.path}/$policyLockRelPath'));
  if (bytes == null) return null;
  try {
    final decoded = jsonDecode(utf8.decode(bytes));
    return decoded is Map<String, dynamic> ? decoded : null;
  } on FormatException {
    return null;
  }
}

/// Verifies `.guard/policy.lock.json` SHA-256 hashes and numeric ratchets.
/// Fail-closed with ZERO environment variable bypasses.
void checkPolicyLock(
  Directory repoRoot,
  List<String> files,
  List<String> errors, {
  List<int>? Function(String rel)? readBytes,
}) {
  final lock = loadPolicyLock(repoRoot, readBytes: readBytes);
  if (lock == null) {
    errors.add(
      '[policy-lock] $policyLockRelPath:1 missing or invalid JSON; run interactive `just policy-rehash` in a human TTY.',
    );
    return;
  }

  final lockedFilesRaw = lock['files'];
  if (lockedFilesRaw is! Map<String, dynamic>) {
    errors.add(
      '[policy-lock] $policyLockRelPath:1 missing `files` SHA-256 map.',
    );
    return;
  }

  final currentCovered = policyCoveredFiles(files);
  final currentSet = currentCovered.toSet();

  for (final rel in currentCovered) {
    final expectedHash = lockedFilesRaw[rel];
    if (expectedHash is! String || expectedHash.length != 64) {
      errors.add(
        '[policy-lock] $rel:1 policy-protected file is not locked in $policyLockRelPath.',
      );
      continue;
    }
    final bytes = readBytes != null
        ? readBytes(rel)
        : _readFileBytes(File('${repoRoot.path}/$rel'));
    if (bytes == null) {
      errors.add('[policy-lock] $rel:1 could not read policy-protected file.');
      continue;
    }
    final actualHash = sha256Hex(bytes);
    if (actualHash != expectedHash) {
      errors.add(
        '[policy-lock] $rel:1 SHA-256 mismatch against $policyLockRelPath (tamper detected; requires interactive TTY `just policy-rehash`).',
      );
    }
  }

  for (final lockedRel in lockedFilesRaw.keys) {
    if (!currentSet.contains(lockedRel)) {
      errors.add(
        '[policy-lock] $lockedRel:1 locked policy file was deleted or is missing from workspace.',
      );
    }
  }

  final ratchetsRaw = lock['ratchets'];
  if (ratchetsRaw is! Map<String, dynamic>) {
    errors.add('[policy-lock] $policyLockRelPath:1 missing `ratchets` object.');
    return;
  }
  final expectedRatchets = compiledNumericRatchets();
  for (final entry in expectedRatchets.entries) {
    final lockedVal = ratchetsRaw[entry.key];
    if (lockedVal is! int || lockedVal != entry.value) {
      errors.add(
        '[policy-lock] $policyLockRelPath:1 ratchet `${entry.key}` ($lockedVal) disagrees with guard constant (${entry.value}).',
      );
    }
  }
}

/// Computes a fresh `.guard/policy.lock.json` document from current workspace files.
/// Preserves existing `pre_2b_ast_allowlist` (shrinking only when entries are provided).
Map<String, Object?> buildPolicyLockPayload(
  Directory repoRoot,
  List<String> files, {
  Map<String, int>? astAllowlist,
  Map<String, int>? clippyComplexityBaseline,
  Map<String, int>? subsystemRatchetsOverride,
}) {
  final covered = policyCoveredFiles(files);
  final fileHashes = <String, String>{};
  for (final rel in covered) {
    final bytes = File('${repoRoot.path}/$rel').readAsBytesSync();
    fileHashes[rel] = sha256Hex(bytes);
  }

  final dirCounts = <String, int>{};
  for (final rel in files) {
    final slash = rel.lastIndexOf('/');
    final dir = slash < 0 ? '.' : rel.substring(0, slash);
    if (!isSourceCodeDir(dir)) continue;
    dirCounts[dir] = (dirCounts[dir] ?? 0) + 1;
  }
  final dirAllowlist = <String, int>{
    for (final key in (dirCounts.keys.toList()..sort()))
      if (dirCounts[key]! > maxFilesPerDir) key: dirCounts[key]!,
  };

  final fileLineMap = <String, int>{};
  for (final rel in files) {
    if ((!rel.endsWith('.rs') && !rel.endsWith('.dart')) ||
        isExactGeneratedFile(rel)) {
      continue;
    }
    final f = File('${repoRoot.path}/$rel');
    if (!f.existsSync()) continue;
    final sloc = countExecutableSlocBytes(
      f.readAsBytesSync(),
      isRust: rel.endsWith('.rs'),
      isCrateRootBarrel: isRustCrateRootBarrelPath(rel),
    );
    final limit = isTestSourcePath(rel) ? maxTestFileSloc : maxFileSloc;
    if (sloc > limit) {
      fileLineMap[rel] = sloc;
    }
  }
  final sortedFileLines = <String, int>{
    for (final key in (fileLineMap.keys.toList()..sort()))
      key: fileLineMap[key]!,
  };

  final existing = loadPolicyLock(repoRoot);
  final existingSubsystems = readPolicyIntMap(
    existing?['subsystem_sloc_ratchets'],
  );
  final measuredSubsystems = measureSubsystemSloc(repoRoot, files);
  final sortedSubsystems = <String, int>{
    for (final key in (measuredSubsystems.keys.toList()..sort()))
      key:
          subsystemRatchetsOverride?[key] ??
          existingSubsystems[key] ??
          measuredSubsystems[key]!,
  };
  final existingSplinters = _pruneSplinterAllowlist(
    repoRoot,
    files,
    readPolicyStringSet(existing?['splinter_file_allowlist']),
  );
  final resolvedAst =
      astAllowlist ?? readPolicyIntMap(existing?['pre_2b_ast_allowlist']);
  final sortedAst = <String, int>{
    for (final key in (resolvedAst.keys.toList()..sort()))
      key: resolvedAst[key]!,
  };
  final sortedLegacy = _pruneLegacyHygieneAllowlist(
    repoRoot,
    files,
    readPolicyIntMap(existing?['legacy_hygiene_allowlist']),
  );
  final resolvedClippy =
      clippyComplexityBaseline ??
      readPolicyIntMap(existing?['clippy_complexity_baseline']);
  final sortedClippy = <String, int>{
    for (final key in (resolvedClippy.keys.toList()..sort()))
      key: resolvedClippy[key]!,
  };

  return <String, Object?>{
    'schema_version': 1,
    'ratchets': compiledNumericRatchets(),
    'root_md_allowlist': rootMdAllowlist.toList()..sort(),
    'dir_file_count_allowlist': dirAllowlist,
    'subsystem_sloc_ratchets': sortedSubsystems,
    'splinter_file_allowlist': existingSplinters,
    'file_lines_allowlist': sortedFileLines,
    'pre_2b_ast_allowlist': sortedAst,
    'legacy_hygiene_allowlist': sortedLegacy,
    'clippy_complexity_baseline': sortedClippy,
    'files': fileHashes,
  };
}

/// Interactive human-TTY-only rehash (`just policy-rehash`).
/// Hard-fails when stdin or stdout is not an interactive terminal (ZERO env-var bypass).
int runInteractivePolicyRehash(
  Directory repoRoot,
  List<String> files, {
  bool? stdinHasTerminalOverride,
  bool? stdoutHasTerminalOverride,
  String? Function()? readConfirmationLine,
}) {
  final hasStdinTty = stdinHasTerminalOverride ?? stdin.hasTerminal;
  final hasStdoutTty = stdoutHasTerminalOverride ?? stdout.hasTerminal;
  if (!hasStdinTty || !hasStdoutTty) {
    stderr.writeln(
      'ERROR: `just policy-rehash` requires an interactive human TTY (stdin & stdout terminals). '
      'Automated or non-interactive policy rehash is forbidden.',
    );
    return 1;
  }

  final existing = loadPolicyLock(repoRoot);
  final next = buildPolicyLockPayload(repoRoot, files);
  final oldFiles = existing?['files'] is Map<String, dynamic>
      ? existing!['files'] as Map<String, dynamic>
      : const <String, dynamic>{};
  final newFiles = next['files']! as Map<String, String>;

  final changed = <String>[
    for (final e in newFiles.entries)
      if (oldFiles[e.key] != e.value) e.key,
    for (final k in oldFiles.keys)
      if (!newFiles.containsKey(k)) '$k (deleted)',
  ]..sort();

  stdout.writeln(
    'Policy lock update summary (${changed.length} changed file(s)):',
  );
  for (final path in changed) {
    stdout.writeln('  - $path');
  }
  stdout.write('Type "CONFIRM POLICY UPDATE" to write $policyLockRelPath: ');
  final input =
      (readConfirmationLine != null
              ? readConfirmationLine()
              : stdin.readLineSync())
          ?.trim();
  if (input != 'CONFIRM POLICY UPDATE') {
    stderr.writeln('ABORTED: confirmation phrase did not match.');
    return 1;
  }

  final lockFile = File('${repoRoot.path}/$policyLockRelPath')
    ..parent.createSync(recursive: true);
  final encoded = '${const JsonEncoder.withIndent('  ').convert(next)}\n';
  lockFile.writeAsStringSync(encoded, flush: true);
  stdout.writeln(
    'UPDATED: $policyLockRelPath (${newFiles.length} locked files).',
  );
  return 0;
}

Map<String, int> readPolicyIntMap(Object? raw) {
  if (raw is! Map<String, dynamic>) return const <String, int>{};
  return <String, int>{
    for (final e in raw.entries)
      if (e.value is int) e.key: e.value as int,
  };
}

Set<String> readPolicyStringSet(Object? raw) {
  if (raw is! List<dynamic>) return const <String>{};
  return <String>{
    for (final item in raw)
      if (item is String) item,
  };
}

List<int>? _readFileBytes(File f) =>
    f.existsSync() ? f.readAsBytesSync() : null;

List<String> _pruneSplinterAllowlist(
  Directory repoRoot,
  List<String> files,
  Set<String> existing,
) {
  final fileSet = files.toSet();
  final kept = <String>[];
  for (final rel in existing) {
    if (!fileSet.contains(rel)) continue;
    final bytes = _readFileBytes(File('${repoRoot.path}/$rel'));
    if (bytes == null) continue;
    final content = utf8.decode(bytes, allowMalformed: true);
    if (isBarrelOrEntrypointFile(rel, content)) continue;
    final sloc = countExecutableSloc(content, isRust: rel.endsWith('.rs'));
    if (sloc > 0 && sloc < minSplinterSloc) {
      kept.add(rel);
    }
  }
  return kept..sort();
}

Map<String, int> _pruneLegacyHygieneAllowlist(
  Directory repoRoot,
  List<String> files,
  Map<String, int> existing,
) {
  if (existing.isEmpty) return const <String, int>{};
  final errors = <String>[];
  checkTestHygiene(
    repoRoot,
    files,
    errors,
    legacyAllowlist: const <String, int>{},
  );
  checkRustStaticPerfSlop(
    repoRoot,
    files,
    errors,
    legacyAllowlist: const <String, int>{},
  );
  final actualCounts = <String, int>{};
  for (final raw in errors) {
    final v = GuardViolation.fromLegacyError(raw);
    if (v.file.isEmpty || v.rule.isEmpty) continue;
    final key = '${v.file}::${v.rule}';
    actualCounts[key] = (actualCounts[key] ?? 0) + 1;
  }
  final out = <String, int>{};
  for (final key in (existing.keys.toList()..sort())) {
    final prev = existing[key]!;
    final actual = actualCounts[key] ?? 0;
    final next = actual < prev ? actual : prev;
    if (next > 0) {
      out[key] = next;
    }
  }
  return out;
}
