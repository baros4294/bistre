import 'dart:io';

import 'generated_files.dart';
import 'guard_violation.dart';
import 'policy_lock.dart';
import 'sloc_and_splinter_gates.dart';

/// Post-format executable SLOC measurement vs default limit and legacy allowlist cap.
class FileSlocStatus {
  const FileSlocStatus({
    required this.relPath,
    required this.sloc,
    required this.defaultLimit,
    required this.allowlistCap,
    required this.missing,
  });

  final String relPath;
  final int sloc;
  final int defaultLimit;
  final int? allowlistCap;
  final bool missing;

  int get effectiveCap => allowlistCap ?? defaultLimit;
  bool get isOverCap => !missing && sloc > effectiveCap;

  String describe() {
    if (missing) return 'MISSING $relPath';
    final status = isOverCap ? 'OVER' : 'OK  ';
    final capDesc = allowlistCap != null
        ? 'allowlist cap $allowlistCap (default $defaultLimit)'
        : 'limit $defaultLimit';
    final headroom = effectiveCap - sloc;
    final delta = headroom >= 0 ? '+$headroom headroom' : '${-headroom} over';
    return '$status $relPath: $sloc SLOC vs $capDesc ($delta)';
  }
}

/// Measures exact post-format executable SLOC vs allowlist cap for each requested path.
List<FileSlocStatus> inspectFilesSloc(
  Directory repoRoot,
  List<String> rawPaths,
) {
  final lock = loadPolicyLock(repoRoot);
  final rawAllow = lock?['file_lines_allowlist'];
  final allowlist = rawAllow is Map<String, dynamic>
      ? <String, int>{
          for (final e in rawAllow.entries)
            if (e.value is int) e.key: e.value as int,
        }
      : const <String, int>{};

  final rootPrefix = '${repoRoot.absolute.path.replaceAll('\\', '/')}/';
  final out = <FileSlocStatus>[];
  for (final raw in rawPaths) {
    final normalized = raw.replaceAll('\\', '/');
    final rel = normalized.startsWith(rootPrefix)
        ? normalized.substring(rootPrefix.length)
        : (normalized.startsWith('./') ? normalized.substring(2) : normalized);
    final file = File('${repoRoot.path}/$rel');
    final limit = isTestSourcePath(rel) ? maxTestFileSloc : maxFileSloc;
    if (!file.existsSync()) {
      out.add(
        FileSlocStatus(
          relPath: rel,
          sloc: 0,
          defaultLimit: limit,
          allowlistCap: allowlist[rel],
          missing: true,
        ),
      );
      continue;
    }
    final sloc = countExecutableSlocBytes(
      file.readAsBytesSync(),
      isRust: rel.endsWith('.rs'),
      isCrateRootBarrel: isRustCrateRootBarrelPath(rel),
    );
    out.add(
      FileSlocStatus(
        relPath: rel,
        sloc: sloc,
        defaultLimit: limit,
        allowlistCap: allowlist[rel],
        missing: false,
      ),
    );
  }
  return out;
}

/// CLI handler for `just guard --sloc <paths...>`.
int runSlocReportCli(Directory repoRoot, List<String> paths) {
  if (paths.isEmpty) {
    stderr.writeln('Usage: bistre_guard --sloc <path1> [path2 ...]');
    return 64;
  }
  final results = inspectFilesSloc(repoRoot, paths);
  for (final r in results) {
    stdout.writeln(r.describe());
  }
  return results.any((r) => r.missing || r.isOverCap) ? 1 : 0;
}

/// Result of comparing total test assertion counts between two git commits.
class AssertionDeltaReport {
  const AssertionDeltaReport({
    required this.baseCount,
    required this.headCount,
    required this.changedTestFiles,
  });

  final int baseCount;
  final int headCount;
  final int changedTestFiles;

  double get dropPercent => baseCount == 0 || headCount >= baseCount
      ? 0.0
      : ((baseCount - headCount) * 100.0) / baseCount;

  bool get exceedsDropBudget => dropPercent > maxAssertionDropPercent;
}

/// Computes net assertion count delta across test files changed between [baseSha] and [headSha].
AssertionDeltaReport computeGitAssertionDelta(
  Directory repoRoot, {
  required String baseSha,
  required String headSha,
}) {
  final diffRes = Process.runSync('git', <String>[
    'diff',
    '--name-only',
    '-z',
    '$baseSha...$headSha',
  ], workingDirectory: repoRoot.path);
  if (diffRes.exitCode != 0) {
    throw StateError('git diff failed: ${diffRes.stderr}');
  }
  final changed =
      (diffRes.stdout as String)
          .split('\u0000')
          .where((p) => p.isNotEmpty && _isCountedTestFile(p))
          .toList()
        ..sort();
  var baseTotal = 0;
  var headTotal = 0;
  for (final rel in changed) {
    final isRust = rel.endsWith('.rs');
    final baseText = _gitShowText(repoRoot, baseSha, rel);
    final headText = _gitShowText(repoRoot, headSha, rel);
    if (baseText != null) {
      baseTotal += countAssertionsInTestSource(baseText, isRust: isRust);
    }
    if (headText != null) {
      headTotal += countAssertionsInTestSource(headText, isRust: isRust);
    }
  }
  return AssertionDeltaReport(
    baseCount: baseTotal,
    headCount: headTotal,
    changedTestFiles: changed.length,
  );
}

/// CLI handler for `bistre_guard assertion-delta`.
int runAssertionDeltaCli(
  Directory repoRoot,
  List<String> args, {
  required bool jsonl,
}) {
  String flagValue(String name) {
    final idx = args.indexOf(name);
    if (idx != -1 && idx + 1 < args.length) return args[idx + 1];
    final prefix = '$name=';
    for (final a in args) {
      if (a.startsWith(prefix)) return a.substring(prefix.length);
    }
    return '';
  }

  final baseSha = flagValue('--base-sha');
  final headSha = flagValue('--head-sha');
  final allowReduction = args.contains('--allow-reduction');
  if (baseSha.isEmpty || headSha.isEmpty) {
    stderr.writeln(
      'ERROR: assertion-delta requires --base-sha <sha> and --head-sha <sha>.',
    );
    return 64;
  }
  final report = computeGitAssertionDelta(
    repoRoot,
    baseSha: baseSha,
    headSha: headSha,
  );
  if (report.exceedsDropBudget && !allowReduction) {
    final v = GuardViolation(
      file: '',
      line: 0,
      rule: 'assertion-delta',
      severity: 'error',
      message:
          'Net test assertions dropped by ${report.dropPercent.toStringAsFixed(1)}% '
          '(${report.baseCount} -> ${report.headCount} across ${report.changedTestFiles} changed test file(s); cap ${maxAssertionDropPercent.toStringAsFixed(0)}%).',
      fixHint: fixHintForRule('assertion-delta'),
    );
    if (jsonl) {
      stdout.writeln(v.toJsonLine());
    } else {
      stderr.writeln('GUARD ERROR: ${v.formatHuman()}');
    }
    return 1;
  }
  if (!jsonl) {
    stdout.writeln(
      'OK: assertion-delta (${report.baseCount} -> ${report.headCount} across '
      '${report.changedTestFiles} changed test file(s), drop ${report.dropPercent.toStringAsFixed(1)}%).',
    );
  }
  return 0;
}

/// Appends Rust and Dart format violations when `--with-fmt` is passed to `bistre_guard`.
void appendFormatCheckViolations(
  Directory repoRoot,
  List<GuardViolation> violations,
) {
  final rustFmt = Process.runSync(
    'cargo',
    const <String>['fmt', '--all', '--', '--check'],
    workingDirectory: repoRoot.path,
    runInShell: Platform.isWindows,
  );
  if (rustFmt.exitCode != 0) {
    violations.add(
      const GuardViolation(
        file: 'Cargo.toml',
        line: 1,
        rule: 'fmt',
        severity: 'error',
        message: 'Rust workspace has unformatted files (`cargo fmt --all -- --check` failed).',
        fixHint: 'Run `just fmt` (`cargo fmt --all`); never pack lines to stay under SLOC caps.',
      ),
    );
  }
  final dartFmt = Process.runSync(
    'dart',
    const <String>[
      'format',
      '--output=none',
      '--set-exit-if-changed',
      'apps/bistre_app/lib',
      'apps/bistre_app/test',
      'apps/bistre_app/hook',
      'tools/bistre_lints',
      'tools/bistre_i18n',
      'tools/bistre_guard',
    ],
    workingDirectory: repoRoot.path,
    runInShell: Platform.isWindows,
  );
  if (dartFmt.exitCode != 0) {
    violations.add(
      const GuardViolation(
        file: 'apps/bistre_app/pubspec.yaml',
        line: 1,
        rule: 'fmt',
        severity: 'error',
        message: 'Dart workspace has unformatted files (`dart format --output=none --set-exit-if-changed` failed).',
        fixHint: 'Run `just fmt` (`dart format`); never pack expressions onto long lines to dodge SLOC caps.',
      ),
    );
  }
}

/// Enforces monotonic structural ratchets (`max_files_per_dir`, `file_lines_allowlist`,
/// `subsystem_sloc_ratchets`, `splinter_file_allowlist`, root `*.md` allowlist).
/// Legacy allowlisted files that shrink to `<= limit` emit `INFO` instead of hard-failing.
void checkMonotonicRatchets(
  Directory repoRoot,
  List<String> files,
  List<String> errors, {
  List<int>? Function(String rel)? readBytes,
  Set<String>? onlyCheckFileLines,
  List<String>? infos,
}) {
  final lock = loadPolicyLock(repoRoot, readBytes: readBytes);
  final dirAllowlist = readPolicyIntMap(lock?['dir_file_count_allowlist']);
  final fileLinesAllowlist = readPolicyIntMap(lock?['file_lines_allowlist']);

  for (final rel in files) {
    if (!rel.contains('/') &&
        rel.toLowerCase().endsWith('.md') &&
        !rootMdAllowlist.contains(rel)) {
      errors.add(
        '[ratchet-root-md] $rel:1 root-level Markdown file is not in rootMdAllowlist (move under docs/).',
      );
    }
  }

  final dirCounts = <String, int>{};
  for (final rel in files) {
    final slash = rel.lastIndexOf('/');
    final dir = slash < 0 ? '.' : rel.substring(0, slash);
    if (!isSourceCodeDir(dir)) continue;
    dirCounts[dir] = (dirCounts[dir] ?? 0) + 1;
  }
  for (final entry in dirCounts.entries) {
    if (entry.value <= maxFilesPerDir) continue;
    final cap = dirAllowlist[entry.key];
    if (cap == null) {
      errors.add(
        '[ratchet-dir-files] ${entry.key}:1 has ${entry.value} files (> $maxFilesPerDir ratchet).',
      );
    } else if (entry.value > cap) {
      errors.add(
        '[ratchet-dir-files] ${entry.key}:1 grew to ${entry.value} files (> pre-2B cap $cap).',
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
    final sloc = countExecutableSlocBytes(
      bytes,
      isRust: rel.endsWith('.rs'),
      isCrateRootBarrel: isRustCrateRootBarrelPath(rel),
    );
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
    if (bytes != null) {
      final sloc = countExecutableSlocBytes(
        bytes,
        isRust: rel.endsWith('.rs'),
        isCrateRootBarrel: isRustCrateRootBarrelPath(rel),
      );
      if (sloc <= limit) {
        final msg =
            'INFO: [ratchet-file-lines] $policyLockRelPath:1 allowlisted `$rel` shrank to $sloc <= $limit SLOC; prune during next policy update.';
        if (infos != null) {
          infos.add(msg);
        } else {
          stdout.writeln(msg);
        }
      }
    }
  }

  if (onlyCheckFileLines == null) {
    final subsystemCaps = readPolicyIntMap(lock?['subsystem_sloc_ratchets']);
    checkSubsystemSlocRatchets(
      repoRoot,
      files,
      subsystemCaps,
      errors,
      readBytes: readBytes,
    );
  }
  final splinterAllowlist = readPolicyStringSet(
    lock?['splinter_file_allowlist'],
  );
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

bool _isCountedTestFile(String rel) {
  if (isExactGeneratedFile(rel)) return false;
  if (rel.startsWith('apps/bistre_app/test/') && rel.endsWith('_test.dart')) {
    return true;
  }
  if (rel.startsWith('tools/') && rel.endsWith('_test.dart')) return true;
  return rel.startsWith('crates/') && rel.endsWith('.rs');
}

String? _gitShowText(Directory repoRoot, String sha, String rel) {
  final res = Process.runSync('git', <String>[
    'show',
    '$sha:$rel',
  ], workingDirectory: repoRoot.path);
  if (res.exitCode != 0) return null;
  return res.stdout as String;
}

List<int>? _readFileBytes(File f) =>
    f.existsSync() ? f.readAsBytesSync() : null;
