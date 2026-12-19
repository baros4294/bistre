import 'dart:convert';
import 'dart:io';

import 'generated_files.dart';

/// Production source executable SLOC ceiling (excludes blank lines, imports/exports, comments).
const int maxFileSloc = 450;

/// Test file executable SLOC ceiling (accommodates Dart tall-formatter readability).
const int maxTestFileSloc = 650;

/// Minimum executable SLOC for non-barrel production files (blocks pass-through splinters).
const int minSplinterSloc = 30;

/// Maximum permitted net assertion drop percentage in a PR without owner refactor approval.
const double maxAssertionDropPercent = 10.0;

/// Subsystem prefixes tracked by monotonic total-SLOC ratchets in `.guard/policy.lock.json`.
const List<String> ratchetedSubsystems = <String>[
  'crates/bistre-core',
  'crates/bistre-storage',
  'crates/bistre-daemon',
  'apps/bistre_app/lib',
  'apps/bistre_app/test',
  'apps/bistre_app/test/support',
];

/// Returns true if [rel] is a Dart or Rust test source file governed by [maxTestFileSloc].
bool isTestSourcePath(String rel) {
  if (rel.endsWith('_test.dart')) return true;
  if (rel.endsWith('.rs') &&
      (rel.contains('/tests/') ||
          rel.endsWith('_tests.rs') ||
          rel.endsWith('/tests.rs'))) {
    return true;
  }
  return false;
}

/// Counts executable SLOC in a Dart or Rust source file, excluding:
/// - blank / whitespace-only lines
/// - single-line and doc comments (`//`, `///`, `//!`)
/// - block comments (`/* ... */`)
/// - Dart `import` and `export` directives (single or multi-line ending in `;`)
/// - Rust `use` and `pub ... use` directives (single or multi-line with balanced `{...}` ending in `;`)
int countExecutableSloc(String content, {required bool isRust}) {
  var sloc = 0;
  var inBlockComment = false;
  var inDartDirective = false;
  var inRustUse = false;
  var rustUseBraceDepth = 0;
  final dartDirectiveStart = RegExp(r'^(?:import|export)\s+');
  final rustUseStart = RegExp(r'^(?:pub(?:\s*\([^)]*\))?\s+)?use\s+');

  for (final rawLine in content.split('\n')) {
    var line = rawLine.trim();
    if (line.isEmpty) continue;

    if (inBlockComment) {
      final endIdx = line.indexOf('*/');
      if (endIdx < 0) continue;
      inBlockComment = false;
      line = line.substring(endIdx + 2).trim();
      if (line.isEmpty) continue;
    }

    while (line.startsWith('/*')) {
      final endIdx = line.indexOf('*/', 2);
      if (endIdx < 0) {
        inBlockComment = true;
        line = '';
        break;
      }
      line = line.substring(endIdx + 2).trim();
    }
    if (line.isEmpty || line.startsWith('//')) continue;

    if (!isRust) {
      if (inDartDirective) {
        if (line.contains(';')) inDartDirective = false;
        continue;
      }
      if (dartDirectiveStart.hasMatch(line)) {
        if (!line.contains(';')) inDartDirective = true;
        continue;
      }
    } else {
      final slashIdx = line.indexOf('//');
      final codePart = slashIdx < 0 ? line : line.substring(0, slashIdx).trim();
      if (inRustUse) {
        rustUseBraceDepth = _advanceBraceDepth(rustUseBraceDepth, codePart);
        if (rustUseBraceDepth == 0 && codePart.contains(';')) {
          inRustUse = false;
        }
        continue;
      }
      if (rustUseStart.hasMatch(codePart)) {
        rustUseBraceDepth = _advanceBraceDepth(0, codePart);
        if (!(rustUseBraceDepth == 0 && codePart.contains(';'))) {
          inRustUse = true;
        }
        continue;
      }
    }

    sloc++;
  }
  return sloc;
}

int _advanceBraceDepth(int depth, String text) {
  var next = depth;
  for (var i = 0; i < text.length; i++) {
    final cu = text.codeUnitAt(i);
    if (cu == 0x7B) {
      next++;
    } else if (cu == 0x7D && next > 0) {
      next--;
    }
  }
  return next;
}

/// Counts executable SLOC directly from raw UTF-8 [bytes].
int countExecutableSlocBytes(List<int> bytes, {required bool isRust}) {
  if (bytes.isEmpty) return 0;
  return countExecutableSloc(
    utf8.decode(bytes, allowMalformed: true),
    isRust: isRust,
  );
}

/// Returns true for legitimate thin barrel/re-export entrypoints exempt from splinter checks.
bool isBarrelOrEntrypointFile(String rel, String content) {
  final base = rel.split('/').last;
  if (rel.endsWith('.rs')) {
    if (base == 'mod.rs') return true;
    if (rel.contains('/src/bin/')) return true;
    if (base == 'lib.rs') {
      final nonBarrel = content.split('\n').where((raw) {
        final s = raw.trim();
        if (s.isEmpty || s.startsWith('//') || s.startsWith('#')) return false;
        return !RegExp(r'^(?:pub(?:\([^)]*\))?\s+)?(?:mod|use|extern)\b')
            .hasMatch(s);
      });
      if (nonBarrel.isEmpty) return true;
    }
    return false;
  }
  if (rel == 'tools/bistre_lints/lib/main.dart') return true;
  if (rel.startsWith('tools/') && rel.contains('/bin/')) return true;
  final nonExport = content.split('\n').where((raw) {
    final s = raw.trim();
    if (s.isEmpty || s.startsWith('//') || s.startsWith('library')) {
      return false;
    }
    return !RegExp(r'^(?:export|part|import)\b').hasMatch(s);
  });
  return nonExport.isEmpty;
}

/// Computes executable SLOC totals for every subsystem in [ratchetedSubsystems].
Map<String, int> measureSubsystemSloc(
  Directory repoRoot,
  List<String> files, {
  List<int>? Function(String rel)? readBytes,
}) {
  final totals = <String, int>{for (final sub in ratchetedSubsystems) sub: 0};
  for (final rel in files) {
    if ((!rel.endsWith('.rs') && !rel.endsWith('.dart')) ||
        isExactGeneratedFile(rel)) {
      continue;
    }
    final matching = <String>[
      for (final sub in ratchetedSubsystems)
        if (rel.startsWith('$sub/')) sub,
    ];
    if (matching.isEmpty) continue;
    final bytes = readBytes != null
        ? readBytes(rel)
        : _readBytesIfExists(File('${repoRoot.path}/$rel'));
    if (bytes == null) continue;
    final sloc = countExecutableSlocBytes(bytes, isRust: rel.endsWith('.rs'));
    for (final sub in matching) {
      totals[sub] = (totals[sub] ?? 0) + sloc;
    }
  }
  return totals;
}

/// Enforces monotonic subsystem total-SLOC ratchets so splitting files cannot mask growth.
void checkSubsystemSlocRatchets(
  Directory repoRoot,
  List<String> files,
  Map<String, int> caps,
  List<String> errors, {
  List<int>? Function(String rel)? readBytes,
}) {
  if (caps.isEmpty) return;
  final actual = measureSubsystemSloc(repoRoot, files, readBytes: readBytes);
  for (final entry in caps.entries) {
    final measured = actual[entry.key] ?? 0;
    if (measured > entry.value) {
      errors.add(
        '[ratchet-subsystem-sloc] ${entry.key}:1 totals $measured SLOC (> ${entry.value} ratchet).',
      );
    }
  }
}

/// Flags trivial `< 30`-SLOC non-barrel production splinter files added to dodge file SLOC caps.
void checkSplinterFiles(
  Directory repoRoot,
  List<String> files,
  Set<String> allowlist,
  List<String> errors, {
  List<int>? Function(String rel)? readBytes,
  bool checkStaleAllowlist = true,
}) {
  final present = files.toSet();
  for (final rel in files) {
    if ((!rel.endsWith('.rs') && !rel.endsWith('.dart')) ||
        isExactGeneratedFile(rel) ||
        isTestSourcePath(rel)) {
      continue;
    }
    final isProdSource =
        rel.startsWith('crates/') ||
        rel.startsWith('apps/bistre_app/lib/') ||
        (rel.startsWith('tools/') &&
            (rel.contains('/lib/') || rel.contains('/src/')));
    if (!isProdSource) continue;

    final bytes = readBytes != null
        ? readBytes(rel)
        : _readBytesIfExists(File('${repoRoot.path}/$rel'));
    if (bytes == null) continue;
    final content = utf8.decode(bytes, allowMalformed: true);
    if (isBarrelOrEntrypointFile(rel, content)) continue;

    final sloc = countExecutableSloc(content, isRust: rel.endsWith('.rs'));
    if (sloc > 0 && sloc < minSplinterSloc && !allowlist.contains(rel)) {
      errors.add(
        '[splinter-file] $rel:1 has only $sloc executable SLOC (< $minSplinterSloc minimum for non-barrel source files).',
      );
    }
  }

  if (!checkStaleAllowlist) return;
  for (final allowed in allowlist) {
    if (!present.contains(allowed)) {
      errors.add(
        '[splinter-file] .guard/policy.lock.json:1 stale splinter_file_allowlist entry `$allowed` (file removed; prune it).',
      );
    }
  }
}

/// Counts static test assertion calls (`expect*`, `verify`, `assert*!`, `prop_assert*!`).
int countAssertionsInTestSource(String content, {required bool isRust}) {
  if (isRust) {
    return RegExp(r'\b(?:prop_)?assert(?:_eq|_ne|_matches)?\s*!')
        .allMatches(content)
        .length;
  }
  return RegExp(r'\b(?:expect|expectLater|verify|expectMatchesGoldenFile)\s*\(')
      .allMatches(content)
      .length;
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
    '$baseSha..$headSha',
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

List<int>? _readBytesIfExists(File f) =>
    f.existsSync() ? f.readAsBytesSync() : null;

final RegExp _dartMatcherTokenPattern = RegExp(
  r'\b(?:isTrue|isFalse|isNull|isNotNull|isEmpty|isNotEmpty|isZero|isNonZero|'
  r'isPositive|isNegative|isNaN|isNotNaN|isList|isMap|isA\s*<|'
  r'contains|hasLength|greaterThan|greaterThanOrEqualTo|lessThan|lessThanOrEqualTo|'
  r'closeTo|startsWith|endsWith|equals|anyOf|allOf|isNot|matches|inInclusiveRange|'
  r'inExclusiveRange|same|throwsA|predicate|everyElement|anyElement|unorderedEquals|'
  r'findsOneWidget|findsNothing|findsWidgets|findsNWidgets|findsAtLeast)\b',
);

/// Finds 1-based line numbers of `expect((...), (...matcher...))` calls in Dart test source.
List<int> findDartRecordMatcherLines(String content) {
  final hits = <int>[];
  for (final m in RegExp(r'\bexpect\s*\(').allMatches(content)) {
    final openParen = content.indexOf('(', m.start);
    if (openParen < 0) continue;
    final closeEnd = matchDartBalancedParen(content, openParen);
    final args = _splitDartTopLevelArgs(
      content.substring(openParen + 1, closeEnd - 1),
    );
    if (args.length < 2) continue;
    final rawExpected = args[1].trim();
    final eqMatch = RegExp(r'^equals\s*\(([\s\S]*)\)$').firstMatch(rawExpected);
    final expectedArg = eqMatch == null
        ? rawExpected
        : eqMatch.group(1)!.trim();
    if (expectedArg.startsWith('(') &&
        expectedArg.endsWith(')') &&
        _hasDartTopLevelComma(
          expectedArg.substring(1, expectedArg.length - 1),
        ) &&
        _dartMatcherTokenPattern.hasMatch(expectedArg)) {
      hits.add('\n'.allMatches(content.substring(0, m.start)).length + 1);
    }
  }
  return hits;
}

bool _hasDartTopLevelComma(String s) {
  var depth = 0;
  for (var i = 0; i < s.length; i++) {
    final skip = _skipDartNonCode(s, i);
    if (skip > i) {
      i = skip - 1;
      continue;
    }
    final cu = s.codeUnitAt(i);
    if (cu == 0x28 || cu == 0x5B || cu == 0x7B) {
      depth++;
    } else if ((cu == 0x29 || cu == 0x5D || cu == 0x7D) && depth > 0) {
      depth--;
    } else if (cu == 0x2C && depth == 0) {
      return true;
    }
  }
  return false;
}

List<String> _splitDartTopLevelArgs(String inner) {
  final args = <String>[];
  var depth = 0;
  var start = 0;
  for (var i = 0; i < inner.length; i++) {
    final skip = _skipDartNonCode(inner, i);
    if (skip > i) {
      i = skip - 1;
      continue;
    }
    final cu = inner.codeUnitAt(i);
    if (cu == 0x28 || cu == 0x5B || cu == 0x7B) {
      depth++;
    } else if ((cu == 0x29 || cu == 0x5D || cu == 0x7D) && depth > 0) {
      depth--;
    } else if (cu == 0x2C && depth == 0) {
      args.add(inner.substring(start, i));
      start = i + 1;
    }
  }
  if (start <= inner.length) args.add(inner.substring(start));
  return args;
}

int matchDartBalancedParen(String s, int openIdx) {
  var depth = 0;
  for (var i = openIdx; i < s.length; i++) {
    final skip = _skipDartNonCode(s, i);
    if (skip > i) {
      i = skip - 1;
      continue;
    }
    final cu = s.codeUnitAt(i);
    if (cu == 0x28) {
      depth++;
    } else if (cu == 0x29) {
      depth--;
      if (depth == 0) return i + 1;
    }
  }
  return s.length;
}

int _skipDartNonCode(String s, int i) {
  final len = s.length;
  final cu = s.codeUnitAt(i);
  if (cu == 0x2F && i + 1 < len && s.codeUnitAt(i + 1) == 0x2F) {
    var j = i + 2;
    while (j < len && s.codeUnitAt(j) != 0x0A) {
      j++;
    }
    return j;
  }
  if (cu == 0x2F && i + 1 < len && s.codeUnitAt(i + 1) == 0x2A) {
    final end = s.indexOf('*/', i + 2);
    return end < 0 ? len : end + 2;
  }
  if (cu == 0x27 || cu == 0x22) {
    final isTriple =
        i + 2 < len && s.codeUnitAt(i + 1) == cu && s.codeUnitAt(i + 2) == cu;
    if (isTriple) {
      for (var j = i + 3; j + 2 < len; j++) {
        if (s.codeUnitAt(j) == 0x5C) {
          j++;
          continue;
        }
        if (s.codeUnitAt(j) == cu &&
            s.codeUnitAt(j + 1) == cu &&
            s.codeUnitAt(j + 2) == cu) {
          return j + 3;
        }
      }
      return len;
    }
    for (var j = i + 1; j < len; j++) {
      final c = s.codeUnitAt(j);
      if (c == 0x5C) {
        j++;
        continue;
      }
      if (c == cu) return j + 1;
    }
    return len;
  }
  return i;
}
