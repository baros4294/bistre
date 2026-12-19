import 'dart:convert';
import 'dart:io';

import 'generated_files.dart';
import 'quality_gates.dart'
    show maxEngineClientMethods, maxFolioControllerLines;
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
        maxFakeGatewayBytes,
        maxFlutterSupportFiles,
        maxFlutterTestFiles,
        maxGoldenBaselines;
import 'writing_gates.dart'
    show
        maxAgentsBytes,
        maxAgentsInvariants,
        maxAgentsLines,
        maxDocsTotalBytes,
        maxSessionStateBytes,
        maxSessionStateLines;

/// Path to the tamper-evident policy lockfile (SHA-256 hashes + monotonic ratchets).
const String policyLockRelPath = '.guard/policy.lock.json';

/// Monotonic structural ratchets.
const int maxFilesPerDir = 25;
const int maxFileLines = maxFileSloc;

/// Allowed root-level Markdown files (blocks unapproved top-level `*.md` sprawl).
const Set<String> rootMdAllowlist = <String>{
  'AGENTS.md',
  'CODE_OF_CONDUCT.md',
  'CONTRIBUTING.md',
  'README.md',
  'SECURITY.md',
  'THIRD_PARTY_NOTICES.md',
  'changelog.md',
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
  '.githooks/',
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
  'max_fake_gateway_bytes': maxFakeGatewayBytes,
  'max_golden_baselines': maxGoldenBaselines,
  'max_tracked_file_bytes': maxTrackedFileBytes,
  'max_total_font_bytes': maxTotalFontBytes,
};

/// Reads the monotonically shrinking `legacy_hygiene_allowlist` map from [lock].
Map<String, int> readLegacyHygieneAllowlist(Map<String, dynamic>? lock) =>
    _readIntMap(lock?['legacy_hygiene_allowlist']);

/// Reads the monotonically shrinking per-crate `clippy_complexity_baseline` map from [lock].
Map<String, int> readClippyComplexityBaseline(Map<String, dynamic>? lock) =>
    _readIntMap(lock?['clippy_complexity_baseline']);

/// Returns true for production/tooling source directories governed by `max_files_per_dir`.
bool _isSourceCodeDir(String dir) {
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

/// Enforces monotonic ratchets:
/// - `max_files_per_dir = 25` (with shrinking pre-2B allowlist in `.guard/policy.lock.json`)
/// - `max_file_lines = 450` (with shrinking pre-2B allowlist in `.guard/policy.lock.json`)
/// - Root `*.md` allowlist
void checkMonotonicRatchets(
  Directory repoRoot,
  List<String> files,
  List<String> errors, {
  List<int>? Function(String rel)? readBytes,
  Set<String>? onlyCheckFileLines,
}) {
  final lock = loadPolicyLock(repoRoot, readBytes: readBytes);
  final dirAllowlist = _readIntMap(lock?['dir_file_count_allowlist']);
  final fileLinesAllowlist = _readIntMap(lock?['file_lines_allowlist']);

  // 1. Root *.md allowlist.
  for (final rel in files) {
    if (!rel.contains('/') &&
        rel.toLowerCase().endsWith('.md') &&
        !rootMdAllowlist.contains(rel)) {
      errors.add(
        '[ratchet-root-md] $rel:1 root-level Markdown file is not in rootMdAllowlist (move under docs/).',
      );
    }
  }

  // 2. max_files_per_dir = 25 on source code directories (shrinking allowlist).
  final dirCounts = <String, int>{};
  for (final rel in files) {
    final slash = rel.lastIndexOf('/');
    final dir = slash < 0 ? '.' : rel.substring(0, slash);
    if (!_isSourceCodeDir(dir)) continue;
    dirCounts[dir] = (dirCounts[dir] ?? 0) + 1;
  }
  for (final entry in dirCounts.entries) {
    final dir = entry.key;
    final count = entry.value;
    if (count <= maxFilesPerDir) continue;
    final cap = dirAllowlist[dir];
    if (cap == null) {
      errors.add(
        '[ratchet-dir-files] $dir:1 has $count files (> $maxFilesPerDir ratchet).',
      );
    } else if (count > cap) {
      errors.add(
        '[ratchet-dir-files] $dir:1 grew to $count files (> pre-2B cap $cap).',
      );
    }
  }
  for (final entry in dirAllowlist.entries) {
    final count = dirCounts[entry.key] ?? 0;
    if (count <= maxFilesPerDir) {
      errors.add(
        '[ratchet-dir-files] $policyLockRelPath:1 stale dir_file_count_allowlist entry `${entry.key}` (now $count <= $maxFilesPerDir; remove it).',
      );
    }
  }

  // 3. Executable SLOC caps: <= 450 SLOC production, <= 650 SLOC tests (shrinking allowlist).
  final presentFiles = files.toSet();
  for (final rel in files) {
    if (onlyCheckFileLines != null && !onlyCheckFileLines.contains(rel)) {
      continue;
    }
    if ((!rel.endsWith('.rs') && !rel.endsWith('.dart')) ||
        isExactGeneratedFile(rel)) {
      continue;
    }
    final bytes = readBytes != null
        ? readBytes(rel)
        : _readFileBytes(File('${repoRoot.path}/$rel'));
    if (bytes == null) continue;
    final sloc = countExecutableSlocBytes(bytes, isRust: rel.endsWith('.rs'));
    final limit = isTestSourcePath(rel) ? maxTestFileSloc : maxFileSloc;
    if (sloc <= limit) continue;
    final cap = fileLinesAllowlist[rel];
    if (cap == null) {
      errors.add(
        '[ratchet-file-lines] $rel:$sloc has $sloc executable SLOC (> $limit ratchet).',
      );
    } else if (sloc > cap) {
      errors.add(
        '[ratchet-file-lines] $rel:$sloc grew to $sloc executable SLOC (> legacy cap $cap).',
      );
    }
  }
  for (final entry in fileLinesAllowlist.entries) {
    final rel = entry.key;
    if (!presentFiles.contains(rel)) {
      errors.add(
        '[ratchet-file-lines] $policyLockRelPath:1 stale file_lines_allowlist entry `$rel` (file removed; prune it).',
      );
      continue;
    }
    if (onlyCheckFileLines != null && !onlyCheckFileLines.contains(rel)) {
      continue;
    }
    final bytes = readBytes != null
        ? readBytes(rel)
        : _readFileBytes(File('${repoRoot.path}/$rel'));
    final limit = isTestSourcePath(rel) ? maxTestFileSloc : maxFileSloc;
    if (bytes != null &&
        countExecutableSlocBytes(bytes, isRust: rel.endsWith('.rs')) <= limit) {
      errors.add(
        '[ratchet-file-lines] $policyLockRelPath:1 stale file_lines_allowlist entry `$rel` (now <= $limit SLOC; prune it).',
      );
    }
  }

  // 4. Monotonic subsystem total-SLOC ratchets & `< 30`-SLOC splinter guard.
  if (onlyCheckFileLines == null) {
    final subsystemCaps = _readIntMap(lock?['subsystem_sloc_ratchets']);
    checkSubsystemSlocRatchets(
      repoRoot,
      files,
      subsystemCaps,
      errors,
      readBytes: readBytes,
    );
  }
  final splinterAllowlist = _readStringSet(lock?['splinter_file_allowlist']);
  final splinterScope = onlyCheckFileLines == null
      ? files
      : <String>[
          for (final rel in files)
            if (onlyCheckFileLines.contains(rel)) rel,
        ];
  checkSplinterFiles(
    repoRoot,
    splinterScope,
    splinterAllowlist,
    errors,
    readBytes: readBytes,
    checkStaleAllowlist: onlyCheckFileLines == null,
  );
}

/// Computes a fresh `.guard/policy.lock.json` document from current workspace files.
/// Preserves existing `pre_2b_ast_allowlist` (shrinking only when entries are provided).
Map<String, Object?> buildPolicyLockPayload(
  Directory repoRoot,
  List<String> files, {
  Map<String, int>? astAllowlist,
  Map<String, int>? clippyComplexityBaseline,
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
    if (!_isSourceCodeDir(dir)) continue;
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
  final existingSubsystems = _readIntMap(existing?['subsystem_sloc_ratchets']);
  final measuredSubsystems = measureSubsystemSloc(repoRoot, files);
  final sortedSubsystems = <String, int>{
    for (final key in (measuredSubsystems.keys.toList()..sort()))
      key: existingSubsystems[key] ?? measuredSubsystems[key]!,
  };
  final existingSplinters = _readStringSet(
    existing?['splinter_file_allowlist'],
  ).where((rel) => files.contains(rel)).toList()..sort();
  final resolvedAst =
      astAllowlist ?? _readIntMap(existing?['pre_2b_ast_allowlist']);
  final sortedAst = <String, int>{
    for (final key in (resolvedAst.keys.toList()..sort()))
      key: resolvedAst[key]!,
  };
  final existingLegacy = _readIntMap(existing?['legacy_hygiene_allowlist']);
  final sortedLegacy = <String, int>{
    for (final key in (existingLegacy.keys.toList()..sort()))
      key: existingLegacy[key]!,
  };
  final resolvedClippy =
      clippyComplexityBaseline ??
      _readIntMap(existing?['clippy_complexity_baseline']);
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

Map<String, int> _readIntMap(Object? raw) {
  if (raw is! Map<String, dynamic>) return const <String, int>{};
  return <String, int>{
    for (final e in raw.entries)
      if (e.value is int) e.key: e.value as int,
  };
}

Set<String> _readStringSet(Object? raw) {
  if (raw is! List<dynamic>) return const <String>{};
  return <String>{
    for (final item in raw)
      if (item is String) item,
  };
}

List<int>? _readFileBytes(File f) =>
    f.existsSync() ? f.readAsBytesSync() : null;
