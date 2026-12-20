import 'dart:convert';
import 'dart:io';

import '../ledger.dart';
import '../policy_lock.dart';
import '../runner/workspace_cli_report.dart'
    show emitClippyReport, emitFfiIsolationReport;
import '../storage_qc.dart';

/// Clippy complexity lints governed by the monotonic per-crate baseline in `.guard/policy.lock.json`.
const Set<String> clippyComplexityCodes = <String>{
  'clippy::too_many_lines',
  'clippy::too_many_arguments',
  'clippy::cognitive_complexity',
};

/// One deduplicated Clippy compiler diagnostic extracted from `--message-format=json`.
class ClippyDiagnostic {
  const ClippyDiagnostic({
    required this.crateName,
    required this.level,
    required this.code,
    required this.filePath,
    required this.lineStart,
    required this.lineEnd,
    required this.columnStart,
    required this.message,
  });

  final String crateName;
  final String level;
  final String code;
  final String filePath;
  final int lineStart;
  final int lineEnd;
  final int columnStart;
  final String message;

  bool get isComplexity => clippyComplexityCodes.contains(code);

  String get dedupKey => '$crateName|$code|$filePath|$lineStart|$columnStart';
}

/// Evaluation outcome for a Clippy JSON stream against baseline caps and touched diff lines.
class ClippyEvaluation {
  const ClippyEvaluation({
    required this.errors,
    required this.infos,
    required this.complexityCounts,
  });

  final List<String> errors;
  final List<String> infos;
  final Map<String, int> complexityCounts;

  bool get isOk => errors.isEmpty;
}

/// Parses Cargo's `--message-format=json` output into deduplicated diagnostics.
List<ClippyDiagnostic> parseClippyJsonLines(String rawOutput) {
  final out = <ClippyDiagnostic>[];
  final seen = <String>{};
  for (final rawLine in rawOutput.split('\n')) {
    final trimmed = rawLine.trim();
    if (!trimmed.startsWith('{')) continue;
    final Object? decoded;
    try {
      decoded = jsonDecode(trimmed);
    } on FormatException {
      continue;
    }
    if (decoded is! Map<String, dynamic>) continue;
    if (decoded['reason'] != 'compiler-message') continue;
    final msg = decoded['message'];
    if (msg is! Map<String, dynamic>) continue;
    final level = msg['level'] as String? ?? '';
    if (level != 'error' && level != 'warning') continue;
    final codeObj = msg['code'];
    final code = codeObj is Map<String, dynamic>
        ? (codeObj['code'] as String? ?? '')
        : '';
    final text = msg['message'] as String? ?? '';
    // Skip Cargo summary lines (`warning: `crate` generated N warnings`, `aborting due to...`).
    if (code.isEmpty &&
        (text.contains('generated ') ||
            text.startsWith('aborting due to') ||
            text.startsWith('For more information'))) {
      continue;
    }
    final crateName = parseCargoPackageName(
      decoded['package_id'] as String? ?? '',
    );
    final spans = msg['spans'];
    var filePath = '';
    var lineStart = 0;
    var lineEnd = 0;
    var colStart = 0;
    if (spans is List<dynamic> && spans.isNotEmpty) {
      Map<String, dynamic>? primary;
      for (final item in spans) {
        if (item is Map<String, dynamic> && item['is_primary'] == true) {
          primary = item;
          break;
        }
      }
      primary ??= spans.first is Map<String, dynamic>
          ? spans.first as Map<String, dynamic>
          : null;
      if (primary != null) {
        filePath = (primary['file_name'] as String? ?? '').replaceAll(
          '\\',
          '/',
        );
        lineStart = primary['line_start'] as int? ?? 0;
        lineEnd = primary['line_end'] as int? ?? lineStart;
        colStart = primary['column_start'] as int? ?? 0;
      }
    }
    final diag = ClippyDiagnostic(
      crateName: crateName,
      level: level,
      code: code,
      filePath: filePath,
      lineStart: lineStart,
      lineEnd: lineEnd,
      columnStart: colStart,
      message: text,
    );
    if (seen.add(diag.dedupKey)) {
      out.add(diag);
    }
  }
  return out;
}

/// Extracts the bare crate name from Cargo's `package_id` field (v2 URI or legacy format).
String parseCargoPackageName(String packageId) {
  if (packageId.isEmpty) return 'unknown';
  final hashIdx = packageId.indexOf('#');
  if (hashIdx >= 0) {
    final frag = packageId.substring(hashIdx + 1);
    final atIdx = frag.indexOf('@');
    if (atIdx > 0) return frag.substring(0, atIdx);
    final pathPart = packageId.substring(0, hashIdx);
    final slash = pathPart.lastIndexOf('/');
    return slash >= 0 ? pathPart.substring(slash + 1) : frag;
  }
  return packageId.split(' ').first;
}

/// Parses `git diff -U0` output into a map of repo-relative file path -> touched 1-based line ranges.
Map<String, List<(int, int)>> parseGitDiffChangedRanges(String diffText) {
  final ranges = <String, List<(int, int)>>{};
  String? currentFile;
  final fileRe = RegExp(r'^\+\+\+ b/(.+)$');
  final hunkRe = RegExp(r'^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@');
  for (final line in diffText.split('\n')) {
    final fm = fileRe.firstMatch(line);
    if (fm != null) {
      currentFile = fm.group(1)!.trim().replaceAll('\\', '/');
      continue;
    }
    if (currentFile == null) continue;
    final hm = hunkRe.firstMatch(line);
    if (hm == null) continue;
    final start = int.parse(hm.group(1)!);
    final count = hm.group(2) == null ? 1 : int.parse(hm.group(2)!);
    if (count <= 0) continue;
    ranges.putIfAbsent(currentFile, () => <(int, int)>[]).add((
      start,
      start + count - 1,
    ));
  }
  return ranges;
}

/// Evaluates parsed Clippy diagnostics against `-D warnings` (all non-complexity warnings fail),
/// per-crate monotonic complexity baselines, and touched line ranges from `git diff`.
ClippyEvaluation evaluateClippyDiagnostics(
  List<ClippyDiagnostic> diagnostics, {
  required Map<String, int> crateBaseline,
  Map<String, List<(int, int)>> changedLineRanges =
      const <String, List<(int, int)>>{},
  bool hasCompileFailure = false,
  Set<String>? infoScope,
}) {
  final errors = <String>[];
  final infos = <String>[];
  final complexityCounts = <String, int>{};
  var hasErrorDiag = hasCompileFailure;

  for (final d in diagnostics) {
    final loc = d.filePath.isEmpty
        ? d.crateName
        : '${d.filePath}:${d.lineStart}';
    if (d.level == 'error' || !d.isComplexity) {
      if (d.level == 'error') hasErrorDiag = true;
      final tag = d.code.isEmpty ? d.level : d.code;
      errors.add('[clippy] $loc ($tag): ${d.message}');
      continue;
    }
    complexityCounts[d.crateName] = (complexityCounts[d.crateName] ?? 0) + 1;
    final touched = changedLineRanges[d.filePath];
    if (touched != null && _overlapsAny(d.lineStart, d.lineEnd, touched)) {
      errors.add(
        '[clippy-complexity] $loc introduces or modifies a function violating `${d.code}`: ${d.message}',
      );
    }
  }

  final crates = <String>{...crateBaseline.keys, ...complexityCounts.keys}
    ..remove('unknown');
  final sortedCrates = crates.toList()..sort();
  for (final crate in sortedCrates) {
    final count = complexityCounts[crate] ?? 0;
    final cap = crateBaseline[crate] ?? 0;
    if (count > cap) {
      errors.add(
        '[clippy-complexity] crate `$crate` has $count complexity warning(s) (> baseline $cap in $policyLockRelPath).',
      );
    } else if (count < cap &&
        !hasErrorDiag &&
        (infoScope == null || infoScope.contains(crate))) {
      infos.add(
        'INFO: crate `$crate` improved complexity warnings ($count < baseline $cap); tighten via `just policy-rehash`.',
      );
    }
  }

  return ClippyEvaluation(
    errors: errors,
    infos: infos,
    complexityCounts: complexityCounts,
  );
}

bool _overlapsAny(int start, int end, List<(int, int)> ranges) {
  final hi = end < start ? start : end;
  for (final (a, b) in ranges) {
    if (start <= b && hi >= a) return true;
  }
  return false;
}

/// Runs `cargo clippy` under [SingleRunLock] (when [acquireLock] is true) and enforces:
/// - zero non-complexity warnings or errors (`-D warnings` semantics),
/// - zero complexity warnings on newly added/modified functions (`git diff`),
/// - monotonic per-crate complexity counts <= `.guard/policy.lock.json` baseline.
Future<int> runClippyComplexityGate(
  Directory repoRoot, {
  String? targetTriple,
  List<String> packages = const <String>[],
  List<String> features = const <String>[],
  String? baseSha,
  String? headSha,
  bool acquireLock = true,
  bool autoPrune = true,
}) async {
  SingleRunLock? lock;
  if (acquireLock) {
    lock = SingleRunLock.tryAcquire(repoRoot);
    if (lock == null) {
      stderr.writeln(
        'ERROR: another heavy verification run holds $verificationDir/$lockFileName; wait for it to finish.',
      );
      return 75;
    }
  }
  try {
    final sw = Stopwatch()..start();
    final args = <String>['clippy', '--locked'];
    if (targetTriple != null && targetTriple.isNotEmpty) {
      args.addAll(<String>['--target', targetTriple]);
    }
    if (packages.isEmpty) {
      args.addAll(<String>['--workspace', '--all-targets']);
    } else {
      for (final pkg in packages) {
        args.addAll(<String>['-p', pkg]);
      }
      if (targetTriple == null || targetTriple.isEmpty) {
        args.add('--all-targets');
      }
    }
    if (features.isNotEmpty) {
      args.addAll(<String>['--features', features.join(',')]);
    }
    args.addAll(const <String>[
      '--message-format=json',
      '--',
      '-W',
      'clippy::too_many_lines',
      '-W',
      'clippy::too_many_arguments',
      '-W',
      'clippy::cognitive_complexity',
    ]);

    final res = await Process.run(
      'cargo',
      args,
      workingDirectory: repoRoot.path,
      runInShell: Platform.isWindows,
    );
    final rawStdout = res.stdout as String;
    final rawStderr = res.stderr as String;
    final diagnostics = parseClippyJsonLines(rawStdout);

    final lockDoc = loadPolicyLock(repoRoot);
    final baseline = readClippyComplexityBaseline(lockDoc);
    final changedResult = computeGitChangedRanges(
      repoRoot,
      baseSha: baseSha,
      headSha: headSha,
    );
    final eval = evaluateClippyDiagnostics(
      diagnostics,
      crateBaseline: baseline,
      changedLineRanges: changedResult.ranges,
      hasCompileFailure: res.exitCode != 0,
      infoScope: packages.isEmpty ? null : packages.toSet(),
    );
    final allErrors = <String>[
      if (changedResult.error != null) changedResult.error!,
      ...eval.errors,
    ];

    final stepLabel = packages.isEmpty
        ? 'cargo-clippy'
        : packages.length == 1 &&
              packages.first == 'bistre-ffi' &&
              features.contains('in-process-engine')
        ? 'cargo-clippy (ffi)'
        : 'cargo-clippy (${packages.join(',')}${features.isEmpty ? '' : '+${features.join(',')}'})';
    final summary = eval.complexityCounts.entries.toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    final countDesc = summary.isEmpty
        ? '0 complexity warnings'
        : summary
              .map((e) => '${e.key}=${e.value}/${baseline[e.key] ?? 0}')
              .join(', ');
    final code = emitClippyReport(
      repoRoot: repoRoot,
      stepLabel: stepLabel,
      processExitCode: res.exitCode,
      rawStderr: rawStderr,
      errors: allErrors,
      infos: eval.infos,
      countDesc: countDesc,
      elapsedMs: sw.elapsedMilliseconds,
    );
    if (code != 0) return code;
    if (acquireLock && autoPrune) {
      final pruned = autoEnforceStorageBudget(repoRoot);
      if (pruned != null) {
        stdout.writeln(
          'Storage budget exceeded: auto-pruned ${pruned.removedEntries} entries (${formatBytes(pruned.reclaimedBytes)}).',
        );
      }
    }
    return 0;
  } finally {
    lock?.release();
  }
}

/// Crates forbidden from leaking into the desktop IPC-only `bistre-ffi` dependency tree.
const List<String> forbiddenDesktopFfiDeps = <String>[
  'bistre-core',
  'rusqlite',
  'reqwest',
  'rustls',
  'tiktoken',
  'regex',
  'openssl-sys',
];

/// Returns matching forbidden lines from `cargo tree --locked -p bistre-ffi` output.
List<String> findForbiddenFfiTreeDeps(String cargoTreeOutput) {
  final re = RegExp(
    r'\b(?:' + forbiddenDesktopFfiDeps.map(RegExp.escape).join('|') + r')\b',
  );
  return <String>[
    for (final line in cargoTreeOutput.split('\n'))
      if (re.hasMatch(line)) line.trim(),
  ];
}

/// Local & CI desktop IPC-only `bistre-ffi` dependency isolation gate.
Future<int> runFfiIsolationGate(Directory repoRoot) async {
  final sw = Stopwatch()..start();
  final res = await Process.run(
    'cargo',
    const <String>['tree', '--locked', '-p', 'bistre-ffi'],
    workingDirectory: repoRoot.path,
    runInShell: Platform.isWindows,
  );
  sw.stop();
  final hits = res.exitCode == 0
      ? findForbiddenFfiTreeDeps('${res.stdout}')
      : const <String>[];
  return emitFfiIsolationReport(
    processExitCode: res.exitCode,
    rawStderr: '${res.stderr}',
    leakedDeps: hits,
    elapsedMs: sw.elapsedMilliseconds,
  );
}

/// Computes touched 1-based line ranges under `crates/` and `tools/` from `git diff`.
///
/// Fails closed with a non-null `error` when explicit [baseSha]/[headSha] flags are
/// incomplete or cause `git diff` to exit non-zero. Preserves the `git diff -U0 HEAD`
/// fallback when both SHA flags are omitted.
({Map<String, List<(int, int)>> ranges, String? error}) computeGitChangedRanges(
  Directory repoRoot, {
  String? baseSha,
  String? headSha,
}) {
  final hasBase = baseSha != null && baseSha.isNotEmpty;
  final hasHead = headSha != null && headSha.isNotEmpty;
  if (hasBase != hasHead) {
    return (
      ranges: const <String, List<(int, int)>>{},
      error: '[clippy-complexity] Both --base-sha and --head-sha must be provided together.',
    );
  }
  final explicitRange = hasBase && hasHead;
  final gitArgs = explicitRange
      ? <String>[
          'diff',
          '-U0',
          '$baseSha...$headSha',
          '--',
          'crates/',
          'tools/',
        ]
      : <String>['diff', '-U0', 'HEAD', '--', 'crates/', 'tools/'];
  final diffRes = Process.runSync(
    'git',
    gitArgs,
    workingDirectory: repoRoot.path,
  );
  if (diffRes.exitCode != 0) {
    if (explicitRange) {
      final detail = (diffRes.stderr as String).trim();
      final suffix = detail.isEmpty ? '' : ': $detail';
      return (
        ranges: const <String, List<(int, int)>>{},
        error:
            '[clippy-complexity] git diff $baseSha...$headSha failed (exit ${diffRes.exitCode}); ensure full git history (`fetch-depth: 0`)$suffix',
      );
    }
    return (ranges: const <String, List<(int, int)>>{}, error: null);
  }
  return (
    ranges: parseGitDiffChangedRanges(diffRes.stdout as String),
    error: null,
  );
}

/// CLI entrypoint for `bistre_guard clippy-check [--target <triple>] [-p <pkg>...] [--features <list>] [--base-sha <sha>] [--head-sha <sha>] [--no-lock] [--no-prune]`.
Future<int> runClippyCheckCli(Directory repoRoot, List<String> args) {
  String? target;
  String? baseSha;
  String? headSha;
  final packages = <String>[];
  final features = <String>[];
  var acquireLock = true;
  var autoPrune = true;
  for (var i = 1; i < args.length; i++) {
    final a = args[i];
    if (a == '--no-lock') {
      acquireLock = false;
    } else if (a == '--no-prune') {
      autoPrune = false;
    } else if (a == '--target' && i + 1 < args.length) {
      target = args[++i];
    } else if ((a == '-p' || a == '--package') && i + 1 < args.length) {
      packages.add(args[++i]);
    } else if ((a == '-F' || a == '--features') && i + 1 < args.length) {
      features.add(args[++i]);
    } else if (a.startsWith('--features=')) {
      features.add(a.substring('--features='.length));
    } else if (a == '--base-sha' && i + 1 < args.length) {
      baseSha = args[++i];
    } else if (a == '--head-sha' && i + 1 < args.length) {
      headSha = args[++i];
    }
  }
  return runClippyComplexityGate(
    repoRoot,
    targetTriple: target,
    packages: packages,
    features: features,
    baseSha: baseSha,
    headSha: headSha,
    acquireLock: acquireLock,
    autoPrune: autoPrune,
  );
}
