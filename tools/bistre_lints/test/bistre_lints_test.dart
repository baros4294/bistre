import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:bistre_lints/src/ast_helpers.dart';
import 'package:bistre_lints/src/forbid_bare_tap_gesture.dart';
import 'package:bistre_lints/src/forbid_complex_functions.dart';
import 'package:bistre_lints/src/forbid_empty_catch.dart';
import 'package:bistre_lints/src/forbid_folio_controller_extension.dart';
import 'package:bistre_lints/src/forbid_hardcoded_ui_strings.dart';
import 'package:bistre_lints/src/forbid_layout_animations.dart';
import 'package:bistre_lints/src/forbid_non_directional_geometry.dart';
import 'package:bistre_lints/src/forbid_perf_slop_widgets.dart';
import 'package:bistre_lints/src/forbid_raw_colors.dart';
import 'package:bistre_lints/src/forbid_raw_radii_and_breakpoints.dart';
import 'package:bistre_lints/src/forbid_record_matcher.dart';
import 'package:bistre_lints/src/forbid_sync_io_in_features.dart';
import 'package:bistre_lints/src/forbid_ui_kits.dart';
import 'package:bistre_lints/src/forbid_unconfigured_typography.dart';
import 'package:bistre_lints/src/forbid_undisposed_resources.dart';
import 'package:bistre_lints/src/require_finite_custom_painter.dart';
import 'package:bistre_lints/src/require_mounted_before_notifier_write.dart';
import 'package:bistre_lints/src/require_technical_input_ltr.dart';
import 'package:test/test.dart';

class _TestAstCollector extends RecursiveAstVisitor<void> {
  final List<String> forbiddenImports = <String>[];
  final List<AstNode> hardcodedStrings = <AstNode>[];
  final List<String> layoutAnimations = <String>[];
  final List<AstNode> rawColors = <AstNode>[];
  final List<AstNode> nonDirectionalGeometry = <AstNode>[];
  final List<AstNode> emptyCatches = <AstNode>[];
  final List<AstNode> designTimers = <AstNode>[];
  final List<AstNode> bareTaps = <AstNode>[];
  final List<AstNode> rawRadiiAndBreakpoints = <AstNode>[];
  final List<AstNode> folioExtensions = <AstNode>[];
  final List<AstNode> syncIoCalls = <AstNode>[];
  final List<AstNode> undisposedResources = <AstNode>[];
  final List<AstNode> unguardedNotifierWrites = <AstNode>[];
  final List<AstNode> nonFinitePainters = <AstNode>[];
  final List<AstNode> complexFunctions = <AstNode>[];
  final List<AstNode> recordMatchers = <AstNode>[];
  final List<AstNode> perfSlopWidgets = <AstNode>[];
  final List<AstNode> unconfiguredTypography = <AstNode>[];
  final List<AstNode> technicalInputs = <AstNode>[];
  final List<AstNode> staticFadeTransitions = <AstNode>[];
  final List<AstNode> rawOverlayEntries = <AstNode>[];

  void _checkCall(AstNode node, ArgumentList args) {
    final prefixes = collectImportPrefixes(node);
    if (ForbidUnconfiguredTypographyRule.isViolation(
      node,
      args,
      importPrefixes: prefixes,
    )) {
      unconfiguredTypography.add(node);
    }
    final target = extractCallTarget(node, prefixes);
    if (target == null) return;

    hardcodedStrings.addAll(
      ForbidHardcodedUiStringsRule.findViolations(target.typeName, args),
    );
    if (target.ctorName == null) {
      if (ForbidLayoutAnimationsRule.isForbiddenWidget(target.typeName)) {
        layoutAnimations.add(target.typeName);
      }
      if (ForbidBareTapGestureRule.isViolation(
        target.typeName,
        args,
        node,
        importPrefixes: prefixes,
      )) {
        bareTaps.add(node);
      }
    }
    if (ForbidLayoutAnimationsRule.isForbiddenDesignTimer(
      target.typeName,
      target.ctorName,
    )) {
      designTimers.add(node);
    }
    if (ForbidLayoutAnimationsRule.isStaticFadeTransition(
      target.typeName,
      args,
      prefixes,
    )) {
      staticFadeTransitions.add(node);
    }
    if (ForbidLayoutAnimationsRule.isForbiddenRawOverlayEntry(
      target.typeName,
    )) {
      rawOverlayEntries.add(node);
    }
    if (ForbidRawColorsRule.isRawColorCall(target.typeName)) {
      rawColors.add(node);
    }
    if (ForbidNonDirectionalGeometryRule.isForbiddenEdgeInsetsCall(
      target.typeName,
      target.ctorName,
      args,
    )) {
      nonDirectionalGeometry.add(node);
    }
    if (ForbidRawRadiiAndBreakpointsRule.isRawRadiusViolation(
      node,
      args,
      importPrefixes: prefixes,
    )) {
      rawRadiiAndBreakpoints.add(node);
    }
    rawRadiiAndBreakpoints.addAll(
      ForbidRawRadiiAndBreakpointsRule.findRawBorderRadiusArgs(args),
    );
    if (ForbidUndisposedResourcesRule.isViolation(
      node,
      importPrefixes: prefixes,
    )) {
      undisposedResources.add(node);
    }
    if (ForbidPerfSlopWidgetsRule.isViolation(
      node,
      args,
      importPrefixes: prefixes,
    )) {
      perfSlopWidgets.add(node);
    }
    if (RequireTechnicalInputLtrRule.isViolation(
      node,
      args,
      importPrefixes: prefixes,
    )) {
      technicalInputs.add(node);
    }
  }

  void _checkMember(AstNode node) {
    final member = extractMemberAccess(node, collectImportPrefixes(node));
    if (member == null) return;
    if (ForbidNonDirectionalGeometryRule.isForbiddenAlignmentMember(
      member.typeName,
      member.memberName,
    )) {
      nonDirectionalGeometry.add(node);
    }
    if (ForbidLayoutAnimationsRule.isForbiddenClipMember(
      member.typeName,
      member.memberName,
    )) {
      layoutAnimations.add('${member.typeName}.${member.memberName}');
    }
  }

  @override
  void visitCatchClause(CatchClause node) {
    if (ForbidEmptyCatchRule.isEmptyCatch(node)) {
      emptyCatches.add(node);
    }
    super.visitCatchClause(node);
  }

  @override
  void visitImportDirective(ImportDirective node) {
    final uri = node.uri.stringValue;
    if (ForbidUiKitsRule.isForbiddenUri(uri)) {
      forbiddenImports.add(uri!);
    }
    super.visitImportDirective(node);
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    if (ForbidEmptyCatchRule.isEmptyCatchErrorCall(node)) {
      emptyCatches.add(node);
    }
    if (ForbidSyncIoInFeaturesRule.isViolation(node)) {
      syncIoCalls.add(node);
    }
    if (ForbidRecordMatcherRule.isViolation(node)) {
      recordMatchers.add(node);
    }
    _checkCall(node, node.argumentList);
    super.visitMethodInvocation(node);
  }

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    _checkCall(node, node.argumentList);
    super.visitInstanceCreationExpression(node);
  }

  @override
  void visitPrefixedIdentifier(PrefixedIdentifier node) {
    _checkMember(node);
    super.visitPrefixedIdentifier(node);
  }

  @override
  void visitPropertyAccess(PropertyAccess node) {
    _checkMember(node);
    super.visitPropertyAccess(node);
  }

  @override
  void visitBinaryExpression(BinaryExpression node) {
    if (ForbidRawRadiiAndBreakpointsRule.isRawBreakpointViolation(node)) {
      rawRadiiAndBreakpoints.add(node);
    }
    super.visitBinaryExpression(node);
  }

  @override
  void visitExtensionDeclaration(ExtensionDeclaration node) {
    if (ForbidFolioControllerExtensionRule.isViolation(node)) {
      folioExtensions.add(node);
    }
    super.visitExtensionDeclaration(node);
  }

  @override
  void visitBlockFunctionBody(BlockFunctionBody node) {
    unguardedNotifierWrites.addAll(
      RequireMountedBeforeNotifierWriteRule.findViolations(node),
    );
    super.visitBlockFunctionBody(node);
  }

  @override
  void visitFunctionDeclaration(FunctionDeclaration node) {
    if (ForbidComplexFunctionsRule.isViolation(
      node.functionExpression.body,
      node.functionExpression.parameters,
    )) {
      complexFunctions.add(node);
    }
    super.visitFunctionDeclaration(node);
  }

  @override
  void visitMethodDeclaration(MethodDeclaration node) {
    if (ForbidComplexFunctionsRule.isViolation(node.body, node.parameters)) {
      complexFunctions.add(node);
    }
    super.visitMethodDeclaration(node);
  }

  @override
  void visitClassDeclaration(ClassDeclaration node) {
    final badPaint = RequireFiniteCustomPainterRule.findViolation(node);
    if (badPaint != null) {
      nonFinitePainters.add(badPaint);
    }
    super.visitClassDeclaration(node);
  }
}

_TestAstCollector _analyze(String source) {
  final parsed = parseString(content: source);
  final collector = _TestAstCollector();
  parsed.unit.accept(collector);
  return collector;
}

void main() {
  test('forbids Material, Cupertino, state frameworks, and HTTP/SQL imports while allowing widgets.dart', () {
    final collector = _analyze('''
import 'package:flutter/widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter/cupertino.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dio/dio.dart';
import 'package:sqflite/sqflite.dart';
''');
    expect(collector.forbiddenImports, <String>[
      'package:flutter/material.dart',
      'package:flutter/cupertino.dart',
      'package:material_ui/material_ui.dart',
      'package:flutter_localizations/flutter_localizations.dart',
      'package:flutter_riverpod/flutter_riverpod.dart',
      'package:dio/dio.dart',
      'package:sqflite/sqflite.dart',
    ]);
  });

  test('resolves import prefixes (import ... as w;) across all widget, color, geometry, radius, and tap rules', () {
    final collector = _analyze('''
import 'dart:async' as a;
import 'dart:ui' as ui;
import 'package:flutter/widgets.dart' as w;

w.Widget sneak() {
  final c = ui.Color(0xFF19120D);
  final c2 = ui.Color.fromARGB(255, 1, 2, 3);
  final e = w.EdgeInsets.only(left: 8);
  final al = w.Alignment.centerLeft;
  final ta = w.TextAlign.left;
  final r1 = w.BorderRadius.circular(12);
  final r2 = w.BorderRadiusDirectional.all(w.Radius.circular(8));
  final t = a.Timer.periodic(Duration.zero, (_) {});
  return w.Opacity(
    opacity: 0.5,
    child: w.ClipRect(
      clipBehavior: w.Clip.antiAliasWithSaveLayer,
      child: w.GestureDetector(
        onTap: () {},
        child: w.Text('Hardcoded via alias'),
      ),
    ),
  );
}
''');
    expect(collector.rawColors, hasLength(2));
    expect(collector.nonDirectionalGeometry, hasLength(3));
    expect(collector.rawRadiiAndBreakpoints, hasLength(2));
    expect(collector.designTimers, hasLength(1));
    expect(collector.layoutAnimations, <String>[
      'Opacity',
      'Clip.antiAliasWithSaveLayer',
    ]);
    expect(collector.bareTaps, hasLength(1));
    expect(collector.hardcodedStrings, hasLength(1));
  });

  test('forbids hardcoded UI strings including ternaries, concatenations, and Ink Primitives while allowing l10n lookups', () {
    final collector = _analyze('''
Widget buildBad(bool flag, String? maybe) {
  return Semantics(
    label: 'Hardcoded Label',
    child: Column(
      children: [
        Text(flag ? 'Dark' : 'Light'),
        InkText(maybe ?? 'Fallback'),
        QuillInput(placeholder: 'Type here'),
        EngravedIcon(semanticsLabel: 'Logo'),
      ],
    ),
  );
}

Widget buildGood(dynamic l10n) {
  return Semantics(
    label: l10n.t('app.title'),
    child: Column(
      children: [
        Text(l10n.t('shell.composer.send')),
        Text(' · '),
        QuillInput(placeholder: l10n.t('shell.composer.placeholder')),
      ],
    ),
  );
}
''');
    expect(collector.hardcodedStrings, hasLength(6));
  });

  test('forbids hardcoded UI strings in named constructors, QuillInput.errorText, and TextSpan.semanticsLabel', () {
    final collector = _analyze('''
Widget buildBad(dynamic l10n, String ver) {
  return Column(
    children: [
      InkText.caption('Leaked caption'),
      EngravedButton.primary(label: 'Submit', onPressed: () {}),
      QuillInput(errorText: 'Invalid input'),
      QuillInput.multiline(placeholder: 'Write here', errorText: 'Too long'),
      Text.rich(TextSpan(text: 'Visible', semanticsLabel: 'Spoken label')),
      TextSpan(semanticsLabel: 'Only spoken'),
      InkText.caption(l10n.t('ok.key')),
      InkText.caption(' · '),
      InkText.caption('v\$ver'),
      QuillInput(errorText: l10n.t('err.key')),
      TextSpan(text: l10n.t('ok.key'), semanticsLabel: l10n.t('ok.spoken')),
    ],
  );
}
''');
    // Leaked caption, Submit, Invalid input, Write here, Too long, Visible, Spoken label, Only spoken = 8
    expect(collector.hardcodedStrings, hasLength(8));
  });

  test('catches empty catches, catch (_) { return null; }, and expression-bodied .catchError((_) => null)', () {
    final collector = _analyze('''
Future<Object?> bad(Future<Object?> f, void Function(Object) log) async {
  try { await f; } catch (_) {}
  try { await f; } catch (_) { return null; }
  try { await f; } on Object { return null; }
  try { await f; } on FormatException {}
  try { await f; } on FormatException { /* narrow typed reason */ }
  try { await f; } on FormatException { return null; }
  f.catchError((_) {});
  f.catchError((_) => null);
  f.catchError((_) => {});
  f.catchError((_) { return null; });
  f.catchError((Object e) => log(e));
  return null;
}
''');
    // 4 bad catch clauses + 4 bad catchError calls = 8
    expect(collector.emptyCatches, hasLength(8));
  });

  test('forbids bare GestureDetector taps and zero-action FocusableActionDetector while allowing real actions', () {
    final collector = _analyze('''
Widget badBare() => GestureDetector(onTap: () {}, child: SizedBox());
Widget badZeroAction() => FocusableActionDetector(
  onShowHoverHighlight: (_) {},
  child: GestureDetector(onTap: () {}, child: SizedBox()),
);
Widget badEmptyMap() => FocusableActionDetector(
  actions: const {},
  child: SizedBox(),
);
Widget goodFocus() => FocusableActionDetector(
  actions: <Type, Action<Intent>>{ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) => null)},
  child: GestureDetector(onTap: () {}, child: SizedBox()),
);
Widget goodBackdrop() => Positioned.fill(
  child: GestureDetector(onTap: () {}, child: SizedBox()),
);
''');
    // badBare (1) + badZeroAction FocusableActionDetector (1) + inner GestureDetector (1) + badEmptyMap (1) = 4
    expect(collector.bareTaps, hasLength(4));
  });

  test('forbids BorderRadius/BorderRadiusDirectional .circular/.all raw literals, numeric borderRadius args, and raw width breakpoints', () {
    final collector = _analyze('''
void f(Size size) {
  final a = BorderRadius.circular(8);
  final b = BorderRadiusDirectional.circular(12);
  final c = BorderRadius.all(Radius.circular(10));
  final d = BorderRadiusDirectional.all(Radius.circular(6));
  final e = size.width < 600;
  final f1 = FolioSurface(borderRadius: 10, child: SizedBox());
  final f2 = FolioSurface(borderRadius: 14.0, child: SizedBox());
  final ok1 = BistreRadius.card;
  final ok2 = size.width < BistreBreakpoints.phoneMaxWidth;
  final ok3 = FolioSurface(borderRadius: BistreRadius.r14, child: SizedBox());
}
''');
    expect(collector.rawRadiiAndBreakpoints, hasLength(7));
    expect(
      ForbidRawRadiiAndBreakpointsRule.isTargetPath(
        '/repo/apps/bistre_app/lib/design/controls/bistre_dropdown.dart',
      ),
      isTrue,
    );
    expect(
      ForbidRawRadiiAndBreakpointsRule.isTargetPath(
        '/repo/apps/bistre_app/lib/design/theme/bistre_theme_metrics.dart',
      ),
      isFalse,
    );
  });

  test('forbids EdgeInsets.all, EdgeInsets.symmetric, EdgeInsets.only, and EdgeInsets.fromLTRB while allowing EdgeInsetsDirectional', () {
    final collector = _analyze('''
void f() {
  final a = EdgeInsets.all(8);
  final b = EdgeInsets.symmetric(horizontal: 12, vertical: 6);
  final c = EdgeInsets.only(top: 4);
  final d = EdgeInsets.fromLTRB(1, 2, 3, 4);
  final ok1 = EdgeInsetsDirectional.all(8);
  final ok2 = EdgeInsetsDirectional.symmetric(horizontal: 12);
  final ok3 = EdgeInsetsDirectional.only(top: 4, start: 8);
}
''');
    expect(collector.nonDirectionalGeometry, hasLength(4));
  });

  test('forbids extension on FolioController', () {
    final collector = _analyze('''
extension SneakyActions on FolioController {
  void doMore() {}
}
extension StringHelper on String {
  bool get ok => isNotEmpty;
}
''');
    expect(collector.folioExtensions, hasLength(1));
  });

  test('quarantines dart:io *Sync calls in lib/features/**', () {
    final collector = _analyze('''
void badFeatureIo(dynamic file) {
  if (file.existsSync()) {
    final s = file.readAsStringSync();
    file.writeAsStringSync(s);
  }
}
Future<void> goodAsyncIo(dynamic file) async {
  if (await file.exists()) {
    await file.readAsString();
  }
}
''');
    expect(collector.syncIoCalls, hasLength(3));
  });

  test('forbids undisposed ui.ImmutableBuffer and TextPainter', () {
    final collector = _analyze('''
import 'dart:ui' as ui;

Future<void> bad(dynamic bytes) async {
  final buf = await ui.ImmutableBuffer.fromUint8List(bytes);
  final tp = TextPainter(text: TextSpan(text: 'x'))..layout();
}

Future<void> good(dynamic bytes) async {
  final buf = await ui.ImmutableBuffer.fromUint8List(bytes);
  try {
    final tp = TextPainter(text: TextSpan(text: 'x'))..layout();
    try {
      tp.width;
    } finally {
      tp.dispose();
    }
  } finally {
    buf.dispose();
  }
}
''');
    expect(collector.undisposedResources, hasLength(2));
  });

  test('requires _disposed or mounted guard after await before ValueNotifier.value =', () {
    final collector = _analyze('''
Future<void> badWrite(Future<int> fut, dynamic countNotifier) async {
  final n = await fut;
  countNotifier.value = n;
}

Future<void> goodGuardReturn(Future<int> fut, dynamic countNotifier, bool _disposed) async {
  final n = await fut;
  if (_disposed) return;
  countNotifier.value = n;
}

Future<void> goodGuardIf(Future<int> fut, dynamic countNotifier, bool mounted) async {
  final n = await fut;
  if (mounted) {
    countNotifier.value = n;
  }
}
''');
    expect(collector.unguardedNotifierWrites, hasLength(1));
  });

  test('requires .isFinite check inside CustomPainter.paint', () {
    final collector = _analyze('''
class BadPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint());
  }
  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

class GoodPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    if (!size.width.isFinite || !size.height.isFinite) return;
    canvas.drawRect(Offset.zero & size, Paint());
  }
  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
''');
    expect(collector.nonFinitePainters, hasLength(1));
  });

  test('forbids Matcher values inside Dart Record literals in expect(...)', () {
    final collector = _analyze('''
void f(bool ok, String msg) {
  expect((ok, msg), (isTrue, contains('hi')));
  expect((ok, msg), equals((isFalse, isNotEmpty)));
  expect((ok, msg), (true, 'hi'));
}
''');
    expect(collector.recordMatchers, hasLength(2));
  });

  test('forbids nested IntrinsicWidth, shrinkWrap lists, inline Markdown closures, and undisposed Picture', () {
    final collector = _analyze('''
import 'dart:ui' as ui;

Widget bad(dynamic rec) {
  final pic = rec.endRecording();
  return IntrinsicWidth(
    child: IntrinsicWidth(
      child: ListView(
        shrinkWrap: true,
        children: [
          FencedCodeCard(
            code: 'a',
            onCopy: () => print('x'),
          ),
        ],
      ),
    ),
  );
}

Widget good(dynamic rec, void Function(String) copy) {
  final pic = rec.endRecording();
  try {
    return MarkdownFolioView(markdown: 'ok', onCopyCode: copy);
  } finally {
    pic.dispose();
  }
}
''');
    expect(collector.perfSlopWidgets, hasLength(3));
    expect(collector.undisposedResources, hasLength(1));
  });

  test('forbids overly complex or oversized functions (>80 lines, >20 cognitive complexity, >6 positional args)', () {
    final longBody = List<String>.generate(
      85,
      (i) => '  final v$i = $i;',
    ).join('\n');
    final collector = _analyze('''
void tooManyArgs(int a, int b, int c, int d, int e, int f, int g) {}
void tooLong() {
$longBody
}
int tooComplex(int x, bool a, bool b, bool c, bool d) {
  if (a) {
    if (b) {
      for (var i = 0; i < x; i++) {
        if (c) {
          while (x > 0) {
            if (d || a) {
              x--;
            }
          }
        }
      }
    }
  }
  return x;
}
int ok(int a, int b) => a + b;
''');
    expect(collector.complexFunctions, hasLength(3));
  });

  test('ignores comments, doc comments, and blank lines when counting function body lines', () {
    final commentedBody = List<String>.generate(
      45,
      (i) => '  // explanatory comment line $i\n\n  final v$i = $i;',
    ).join('\n');
    final collector = _analyze('''
void wellCommented() {
  /*
   * Multi-line block comment explaining the algorithm
   * across several lines without adding executable SLOC.
   */
$commentedBody
}
''');
    expect(collector.complexFunctions, isEmpty);
  });

  test('forbids direct ui.instantiateImageCodecWithSize and ImageDescriptor disposed outside try/finally', () {
    final collector = _analyze('''
import 'dart:ui' as ui;

Future<void> badCodec(dynamic buf) async {
  final codec = await ui.instantiateImageCodecWithSize(buf);
}

Future<void> badDescriptorNoTry(dynamic buf) async {
  final desc = await ui.ImageDescriptor.encoded(buf);
  desc.dispose();
}

Future<void> goodDescriptor(dynamic bytes) async {
  final buf = await ui.ImmutableBuffer.fromUint8List(bytes);
  try {
    final desc = await ui.ImageDescriptor.encoded(buf);
    try {
      desc.width;
    } finally {
      desc.dispose();
    }
  } finally {
    buf.dispose();
  }
}
''');
    expect(collector.undisposedResources, hasLength(2));
  });

  test('exempts pure Unicode BiDi format control literals while rejecting mixed visible text', () {
    final collector = _analyze(r'''
Widget buildBidi(String url) {
  return Column(
    children: [
      const TextSpan(text: '\u2066'),
      const TextSpan(text: '\u2068'),
      const TextSpan(text: '\u2069'),
      const Text('\u200E'),
      const Text('\u200F\u202A\u202E'),
      Text('\u2066$url\u2069'),
      const TextSpan(text: '\u2066Hardcoded\u2069'),
      const Text('Visible\u200F'),
      Text('\u2068Label $url\u2069'),
    ],
  );
}
''');
    expect(collector.hardcodedStrings, hasLength(3));
  });

  test('forbids raw fontSize literals, unconfigured BistreTypography calls, and raw Text in features while allowing InkText and proportional sizing', () {
    final collector = _analyze('''
import 'package:flutter/widgets.dart' as w;

Widget bad(dynamic theme, double scale) {
  final s1 = TextStyle(fontSize: 12);
  final s2 = theme.style.copyWith(fontSize: 11.5);
  final s3 = draw(fontSize: 12.5 * scale);
  final s4 = BistreTypography.captionMeta(theme.inkMuted);
  final s5 = BistreTypography.titleMedium(theme.inkPrimary);
  return Column(children: [Text('a', style: s1), w.Text('b', style: s2)]);
}

Widget good(dynamic theme, double baseSize) {
  final s1 = BistreTypography.captionMeta(theme.inkMuted, config: theme.typography);
  final s2 = s1.copyWith(fontSize: baseSize * 1.18);
  final s3 = TextStyle(fontSize: (theme.typography.baseFontSizePx * 1.2).clamp(12.0, 24.0));
  final fam = BistreTypography.fontProse;
  return Column(children: [
    InkText.caption(fam),
    Text.rich(TextSpan(text: fam, style: s2)),
    Text.rich(TextSpan(text: fam, style: s3)),
  ]);
}
''');
    // s1, s2, s3 (raw fontSize) + s4, s5 (missing config:) + Text, w.Text (raw Text) = 7
    expect(collector.unconfiguredTypography, hasLength(7));
  });

  test('requires technical: true or textDirection on technical Settings inputs while allowing prose fields', () {
    final collector = _analyze('''
Widget buildSettings(dynamic l10n, dynamic c, dynamic f) {
  return Column(
    children: [
      SettingsInputActionBar(placeholder: l10n.t(L10nKey.skillsLinkPlaceholder), actionLabel: '', controller: c, focusNode: f, onSubmit: () {}),
      SettingsLabeledInput(label: l10n.t(L10nKey.automationsScheduleLabel), placeholder: '', controller: c, focusNode: f, onSubmitted: () {}),
      SettingsInputRow(label: l10n.t(L10nKey.providerFieldBaseUrl), placeholder: l10n.t(L10nKey.placeholderServerUrl), controller: c, focusNode: f, technical: false),
      SettingsInputRow(label: l10n.t(L10nKey.providerFieldApiKey), placeholder: '', controller: c, focusNode: f, technical: true),
      SettingsInputActionBar(placeholder: l10n.t(L10nKey.providerImportPlaceholder), actionLabel: '', controller: c, focusNode: f, textDirection: TextDirection.ltr, onSubmit: () {}),
      SettingsInputRow(label: l10n.t(L10nKey.providerFieldName), placeholder: l10n.t(L10nKey.providerFieldNamePlaceholder), controller: c, focusNode: f),
      SettingsLabeledInput(label: l10n.t(L10nKey.automationsPromptLabel), placeholder: '', controller: c, focusNode: f, onSubmitted: () {}),
    ],
  );
}
''');
    expect(collector.technicalInputs, hasLength(3));
  });

  test('forbids static FadeTransition(opacity: AlwaysStoppedAnimation(...)) and raw OverlayEntry', () {
    final collector = _analyze('''
import 'package:flutter/widgets.dart' as w;

Widget buildBad(Animation<double> anim) {
  final e1 = OverlayEntry(builder: (_) => SizedBox());
  final e2 = w.OverlayEntry(builder: (_) => w.SizedBox());
  return Column(
    children: [
      FadeTransition(
        opacity: const AlwaysStoppedAnimation<double>(0.65),
        child: SizedBox(),
      ),
      w.FadeTransition(
        opacity: w.AlwaysStoppedAnimation(0.5),
        child: w.SizedBox(),
      ),
      FadeTransition(
        opacity: anim,
        child: SizedBox(),
      ),
    ],
  );
}
''');
    expect(collector.staticFadeTransitions, hasLength(2));
    expect(collector.rawOverlayEntries, hasLength(2));
  });
}
