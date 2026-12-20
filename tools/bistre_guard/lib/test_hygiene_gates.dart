import 'dart:io';

import 'gates/test_quality_gates.dart';
import 'gates/version_sync_gates.dart' show checkPlatformManifestHandoffs;
import 'generated_files.dart';
import 'sloc_and_splinter_gates.dart'
    show
        countAssertionsInTestSource,
        countExecutableSloc,
        findDartRecordMatcherLines,
        matchDartBalancedParen;
import 'source_scanner.dart'
    show
        collectDartAssertionHelperNames,
        collectRustAssertionHelperNames,
        countAssertionHelperCalls,
        extractRustTestBlocks;
import 'static_gates.dart' show readCachedTextOrNull;

export 'gates/test_quality_gates.dart';
export 'sloc_and_splinter_gates.dart' show findDartRecordMatcherLines;

/// Flutter test pyramid & hygiene budgets locked post-50b9195.
const int maxFlutterTestFiles = 40;
const int maxFlutterSupportFiles = 16;
const int maxFakeGatewayBytes = 12000;
const int maxGoldenBaselines = 40;

/// Individual test-case granularity bounds (blocks both zero-assertion smoke tests and mega-tests).
const int maxSingleTestSloc = 100;
const int maxSingleTestAssertions = 20;

/// Only these two golden-harness helpers may call `expect(` inside `test/support/`.
const Set<String> _supportExpectAllowlist = <String>{
  'apps/bistre_app/test/support/gallery_harness.dart',
  'apps/bistre_app/test/support/gallery_scenes.dart',
};

/// Only these two gateway classes may implement/extend `BistreEngineGateway` in tests.
const Set<String> _gatewayTestAllowlist = <String>{
  'apps/bistre_app/test/support/recording_stub_gateway.dart',
  'apps/bistre_app/test/support/gallery_gateway.dart',
};

/// Only these two test harnesses may locate `../../l10n/catalog` for localization fixtures.
const Set<String> _l10nCatalogDotDotAllowlist = <String>{
  'apps/bistre_app/test/support/gallery_harness.dart',
  'apps/bistre_app/test/support/shell_harness.dart',
};

final RegExp _temporalFilePattern = RegExp(
  r'(?:^|[/_-])(?:wave\d+|v\d{3}|polish|regression|audit|parity|qol)(?:[._-]|$)',
  caseSensitive: false,
);

final RegExp _temporalHintPattern = RegExp(r'\b(?:Wave\s+\d+|v\d{3})\b');
final RegExp _temporalCommentPattern = RegExp(
  r'(?://|/\*|\*)[^\n]*(?:\bWave\s+\d+\b|\bv\d{3}\b)',
);

final RegExp _modelHintPattern = RegExp(
  r'(?:gpt|claude|gemini|mistral|deepseek|grok|o[134])-|llama|qwen',
);
final RegExp _testModelLiteralPattern = RegExp(
  '["\'`](?:gpt-[0-9]|o[134]-(?:mini|pro)|claude-(?:[0-9]|opus|sonnet|haiku)|'
  'gemini-[0-9]|llama-?[0-9]|mistral-(?:large|small|medium)|'
  'deepseek-(?:chat|r1|v[0-9])|grok-[0-9]|qwen[0-9])',
);

bool _hasModelLiteral(String content) =>
    _modelHintPattern.hasMatch(content) &&
    _testModelLiteralPattern.hasMatch(content);

/// Runs test-hygiene, manifest/installer handoff, anti-hardcoding-in-tests, single-test
/// granularity, and Dart Record-Matcher gates.
void checkTestHygiene(
  Directory root,
  List<String> files,
  List<String> errors, {
  Map<String, int>? legacyAllowlist,
}) {
  final rawHits = <String, List<String>>{};
  void record(String rel, String rule, String message) {
    rawHits.putIfAbsent('$rel::$rule', () => <String>[]).add(message);
  }

  _checkFlutterTestPyramidAndGoldens(root, files, errors);
  checkFlutterTestShardsCoverage(root, files, errors);
  checkPlatformManifestHandoffs(root, files, errors);

  final pumpSleepRe = RegExp(
    r'pump\s*\(\s*(?:const\s+)?Duration\s*\(\s*seconds\s*:\s*([2-9]|[1-9]\d+)\s*\)',
  );
  final futureDelayedRe = RegExp(
    r'\bFuture(?:<[^>]+>)?\.delayed\s*\(\s*(?!Duration\.zero\b)',
  );
  final gatewayImplRe = RegExp(
    r'\b(?:implements|extends)\s+BistreEngineGateway\b',
  );
  final supportExpectRe = RegExp(r'\b(?:expect|expectLater|verify)\s*\(');

  for (final rel in files) {
    if (isExactGeneratedFile(rel)) continue;
    if (rel.startsWith('tools/bistre_guard/test/') ||
        rel.startsWith('tools/bistre_lints/test/')) {
      continue;
    }

    final isFlutterTest =
        rel.startsWith('apps/bistre_app/test/') && rel.endsWith('.dart');
    final isFlutterSupport =
        rel.startsWith('apps/bistre_app/test/support/') &&
        rel.endsWith('.dart');
    final isRust = rel.startsWith('crates/') && rel.endsWith('.rs');
    final isDartLib =
        rel.startsWith('apps/bistre_app/lib/') && rel.endsWith('.dart');

    if (!(isFlutterTest || isRust || isDartLib)) continue;
    final content = readCachedTextOrNull(root, rel);
    if (content == null) continue;

    if ((isFlutterTest && rel.endsWith('_test.dart')) ||
        (isRust &&
            (rel.contains('/tests/') ||
                rel.endsWith('_tests.rs') ||
                rel.endsWith('/tests.rs')))) {
      final base = rel.split('/').last;
      if (_temporalFilePattern.hasMatch(base)) {
        record(
          rel,
          'temporal-label',
          '[temporal-label] $rel:1 uses a temporal test filename (`$base`); name by domain behavior.',
        );
      }
    }

    if (_temporalHintPattern.hasMatch(content) &&
        _temporalCommentPattern.hasMatch(content)) {
      final lines = content.split('\n');
      for (var i = 0; i < lines.length; i++) {
        if (_temporalCommentPattern.hasMatch(lines[i])) {
          record(
            rel,
            'temporal-label',
            '[temporal-label] $rel:${i + 1} contains temporal milestone comment (`Wave N`/`vNNN`).',
          );
        }
      }
    }

    if (isFlutterTest) {
      _scanFlutterTestFile(
        rel,
        content,
        isFlutterSupport: isFlutterSupport,
        pumpSleepRe: pumpSleepRe,
        futureDelayedRe: futureDelayedRe,
        gatewayImplRe: gatewayImplRe,
        supportExpectRe: supportExpectRe,
        record: record,
      );
    }

    if (isRust) {
      _scanRustTestFile(rel, content, record);
    }
  }

  for (final entry in rawHits.entries) {
    final cap = legacyAllowlist?[entry.key] ?? 0;
    if (entry.value.length > cap) {
      errors.addAll(entry.value.skip(cap));
    }
  }
}

void _scanFlutterTestFile(
  String rel,
  String content, {
  required bool isFlutterSupport,
  required RegExp pumpSleepRe,
  required RegExp futureDelayedRe,
  required RegExp gatewayImplRe,
  required RegExp supportExpectRe,
  required void Function(String rel, String rule, String msg) record,
}) {
  final checkSupportExpect =
      isFlutterSupport && !_supportExpectAllowlist.contains(rel);
  final checkDotDot = content.contains('../../');
  final checkModel = _hasModelLiteral(content);
  if (checkSupportExpect || checkDotDot || checkModel) {
    final lines = content.split('\n');
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      if (line.trimLeft().startsWith('//')) continue;
      if (checkSupportExpect && supportExpectRe.hasMatch(line)) {
        record(
          rel,
          'test-support-assertion',
          '[test-support-assertion] $rel:${i + 1} calls expect/verify inside `apps/bistre_app/test/support/`.',
        );
      }
      if (checkDotDot && line.contains('../../')) {
        final isAllowedL10n =
            _l10nCatalogDotDotAllowlist.contains(rel) &&
            line.contains('../../l10n/catalog');
        if (!isAllowedL10n) {
          record(
            rel,
            'test-hygiene',
            '[test-hygiene] $rel:${i + 1} reads outside `apps/bistre_app/` via `../../` in a test.',
          );
        }
      }
      if (checkModel && _testModelLiteralPattern.hasMatch(line)) {
        record(
          rel,
          'hardcoded-model',
          '[hardcoded-model] $rel:${i + 1} hardcodes a commercial model ID in test code; use synthetic `test-*` fixtures.',
        );
      }
    }
  }

  if (content.contains('Duration')) {
    for (final m in pumpSleepRe.allMatches(content)) {
      final line = '\n'.allMatches(content.substring(0, m.start)).length + 1;
      record(
        rel,
        'test-sleep',
        '[test-sleep] $rel:$line uses magic sleep `${m.group(0)}` (seconds >= 2).',
      );
    }
  }
  if (content.contains('.delayed')) {
    for (final m in futureDelayedRe.allMatches(content)) {
      final line = '\n'.allMatches(content.substring(0, m.start)).length + 1;
      record(
        rel,
        'test-sleep',
        '[test-sleep] $rel:$line uses raw `Future.delayed` in a Flutter test.',
      );
    }
  }
  if (!_gatewayTestAllowlist.contains(rel) &&
      content.contains('BistreEngineGateway')) {
    for (final m in gatewayImplRe.allMatches(content)) {
      final line = '\n'.allMatches(content.substring(0, m.start)).length + 1;
      record(
        rel,
        'test-gateway',
        '[test-gateway] $rel:$line directly `${m.group(0)}` outside RecordingStubGateway/GalleryGateway.',
      );
    }
  }

  if (content.contains('expect(')) {
    for (final hitLine in findDartRecordMatcherLines(content)) {
      record(
        rel,
        'record-matcher',
        '[record-matcher] $rel:$hitLine embeds a Matcher inside a Dart Record in `expect(...)`.',
      );
    }
  }
  if (rel.endsWith('_test.dart') && !isFlutterShardEntrypoint(rel)) {
    _checkDartSingleTestBounds(rel, content, record);
    checkFlutterTestAssertionDensity(rel, content, record);
  }
}

void _scanRustTestFile(
  String rel,
  String content,
  void Function(String rel, String rule, String msg) record,
) {
  if (_hasModelLiteral(content)) {
    final lines = content.split('\n');
    for (var i = 0; i < lines.length; i++) {
      if (lines[i].trimLeft().startsWith('//')) continue;
      if (_testModelLiteralPattern.hasMatch(lines[i])) {
        record(
          rel,
          'hardcoded-model',
          '[hardcoded-model] $rel:${i + 1} hardcodes a commercial model ID in Rust test/source; use synthetic `test-*` fixtures.',
        );
      }
    }
  }

  if (!content.contains('test]') && !content.contains('::test')) return;
  final helperNames = collectRustAssertionHelperNames(
    content,
    (body) => countAssertionsInTestSource(body, isRust: true),
  );
  for (final block in extractRustTestBlocks(content)) {
    final sloc = countExecutableSloc(block.body, isRust: true);
    final asserts =
        countAssertionsInTestSource(block.body, isRust: true) +
        countAssertionHelperCalls(block.body, helperNames);
    if (!block.shouldPanic && asserts == 0) {
      record(
        rel,
        'test-bounds',
        '[test-bounds] $rel:${block.startLine} `#[test] fn ${block.name}` has 0 assertions.',
      );
    }
    if (sloc > maxSingleTestSloc) {
      record(
        rel,
        'test-bounds',
        '[test-bounds] $rel:${block.startLine} `#[test] fn ${block.name}` is $sloc SLOC (> $maxSingleTestSloc cap).',
      );
    }
    if (asserts > maxSingleTestAssertions) {
      record(
        rel,
        'test-bounds',
        '[test-bounds] $rel:${block.startLine} `#[test] fn ${block.name}` has $asserts assertions (> $maxSingleTestAssertions cap).',
      );
    }
  }
}

void _checkFlutterTestPyramidAndGoldens(
  Directory root,
  List<String> files,
  List<String> errors,
) {
  final flutterTests = <String>[
    for (final rel in files)
      if (rel.startsWith('apps/bistre_app/test/') &&
          rel.endsWith('_test.dart') &&
          !isFlutterShardEntrypoint(rel))
        rel,
  ];
  if (flutterTests.length > maxFlutterTestFiles) {
    errors.add(
      '[test-hygiene] apps/bistre_app/test has ${flutterTests.length} `*_test.dart` files (> $maxFlutterTestFiles cap).',
    );
  }

  final supportFiles = <String>[
    for (final rel in files)
      if (rel.startsWith('apps/bistre_app/test/support/') &&
          rel.endsWith('.dart'))
        rel,
  ];
  if (supportFiles.length > maxFlutterSupportFiles) {
    errors.add(
      '[test-hygiene] apps/bistre_app/test/support has ${supportFiles.length} files (> $maxFlutterSupportFiles cap).',
    );
  }

  for (final rel in files) {
    if (rel.startsWith('apps/bistre_app/test/') &&
        rel.contains('fake_engine_gateway')) {
      errors.add(
        '[test-gateway] $rel:1 legacy `fake_engine_gateway` is retired; use `RecordingStubGateway`.',
      );
    }
  }

  const stubRel = 'apps/bistre_app/test/support/recording_stub_gateway.dart';
  final stubFile = File('${root.path}/$stubRel');
  if (stubFile.existsSync()) {
    final bytes = stubFile.lengthSync();
    if (bytes > maxFakeGatewayBytes) {
      errors.add(
        '[test-gateway] $stubRel:1 is $bytes bytes (> $maxFakeGatewayBytes cap).',
      );
    }
  }

  final goldenPngs = <String>{
    for (final rel in files)
      if (rel.startsWith('apps/bistre_app/test/goldens/linux/') &&
          rel.endsWith('.png'))
        rel.split('/').last,
  };
  if (goldenPngs.length > maxGoldenBaselines) {
    errors.add(
      '[test-hygiene] apps/bistre_app/test/goldens/linux has ${goldenPngs.length} PNG baselines (> $maxGoldenBaselines cap).',
    );
  }

  final galleryTest = File(
    '${root.path}/apps/bistre_app/test/gallery_test.dart',
  );
  final galleryScenes = File(
    '${root.path}/apps/bistre_app/test/support/gallery_scenes.dart',
  );
  final galleryHarness = File(
    '${root.path}/apps/bistre_app/test/support/gallery_harness.dart',
  );
  if (galleryTest.existsSync() && goldenPngs.isNotEmpty) {
    final helperText =
        '${galleryScenes.existsSync() ? galleryScenes.readAsStringSync() : ''}\n'
        '${galleryHarness.existsSync() ? galleryHarness.readAsStringSync() : ''}';
    final rendered = _extractRenderedGalleryPngs(
      galleryTest.readAsStringSync(),
      helperText,
    );
    if (rendered.isNotEmpty) {
      final orphans = goldenPngs.difference(rendered).toList()..sort();
      final missing = rendered.difference(goldenPngs).toList()..sort();
      if (orphans.isNotEmpty) {
        errors.add(
          '[test-hygiene] apps/bistre_app/test/goldens/linux:1 has ${orphans.length} orphan golden PNG(s): ${orphans.take(5).join(', ')}.',
        );
      }
      if (missing.isNotEmpty) {
        errors.add(
          '[test-hygiene] apps/bistre_app/test/gallery_test.dart:1 renders ${missing.length} scene(s) missing committed PNG baseline(s): ${missing.take(5).join(', ')}.',
        );
      }
    }
  }
}

Set<String> _extractRenderedGalleryPngs(
  String galleryTestText,
  String helperText,
) {
  final out = <String>{};
  for (final m in RegExp(
    r"\b[A-Za-z_][A-Za-z0-9_]*\.shoot\(\s*'([a-z0-9_-]+)'",
  ).allMatches(galleryTestText)) {
    out.add('${m.group(1)!}.png');
  }
  for (final m in RegExp(
    r"'(matrix-[a-z0-9_-]+)'",
  ).allMatches(galleryTestText)) {
    out.add('${m.group(1)!}.png');
  }
  for (final source in <String>[galleryTestText, helperText]) {
    for (final m in RegExp(
      r"'(sheet-[a-z0-9_-]+)(?:\.png)?'",
    ).allMatches(source)) {
      out.add('${m.group(1)!}.png');
    }
  }
  return out;
}

void _checkDartSingleTestBounds(
  String rel,
  String content,
  void Function(String rel, String rule, String msg) record,
) {
  final helperNames = collectDartAssertionHelperNames(
    content,
    (body) => countAssertionsInTestSource(body, isRust: false),
  );
  final testCallRe = RegExp(r'(?:^|[^\w.])(?:test|testWidgets)\s*\(');
  for (final m in testCallRe.allMatches(content)) {
    final openParen = content.indexOf('(', m.start);
    if (openParen < 0) continue;
    final closeEnd = matchDartBalancedParen(content, openParen);
    final callText = content.substring(m.start, closeEnd);
    final startLine = '\n'.allMatches(content.substring(0, m.start)).length + 1;
    final sloc = countExecutableSloc(callText, isRust: false);
    final asserts =
        countAssertionsInTestSource(callText, isRust: false) +
        countAssertionHelperCalls(callText, helperNames);

    if (asserts == 0) {
      record(
        rel,
        'test-bounds',
        '[test-bounds] $rel:$startLine Dart test block has 0 assertions.',
      );
    }
    if (sloc > maxSingleTestSloc) {
      record(
        rel,
        'test-bounds',
        '[test-bounds] $rel:$startLine Dart test block is $sloc SLOC (> $maxSingleTestSloc cap).',
      );
    }
    if (asserts > maxSingleTestAssertions) {
      record(
        rel,
        'test-bounds',
        '[test-bounds] $rel:$startLine Dart test block has $asserts assertions (> $maxSingleTestAssertions cap).',
      );
    }
  }
}
