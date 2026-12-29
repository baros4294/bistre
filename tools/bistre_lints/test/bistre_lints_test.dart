import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:bistre_lints/src/ast_helpers.dart';
import 'package:bistre_lints/src/forbid_ai_slop_chrome.dart';
import 'package:bistre_lints/src/forbid_deep_nesting.dart';
import 'package:bistre_lints/src/forbid_empty_catch.dart';
import 'package:bistre_lints/src/forbid_feature_sync_io.dart';
import 'package:bistre_lints/src/forbid_hardcoded_presets_and_templates.dart';
import 'package:bistre_lints/src/forbid_hardcoded_ui_strings.dart';
import 'package:bistre_lints/src/forbid_horizontal_extensible_chips.dart';
import 'package:bistre_lints/src/forbid_instant_transitions.dart';
import 'package:bistre_lints/src/forbid_layout_animations.dart';
import 'package:bistre_lints/src/forbid_non_critical_red.dart';
import 'package:bistre_lints/src/forbid_non_directional_geometry.dart';
import 'package:bistre_lints/src/forbid_non_smooth_scroll.dart';
import 'package:bistre_lints/src/forbid_perf_slop_widgets.dart';
import 'package:bistre_lints/src/forbid_settings_multi_column.dart';
import 'package:bistre_lints/src/forbid_ui_kits.dart';
import 'package:bistre_lints/src/forbid_undisposed_resources.dart';
import 'package:bistre_lints/src/require_finite_custom_painter.dart';
import 'package:bistre_lints/src/require_mounted_notifier_write.dart';
import 'package:bistre_lints/src/require_tabular_telemetry.dart';
import 'package:bistre_lints/src/require_technical_input_ltr.dart';
import 'package:test/test.dart';

class _TestAstCollector extends RecursiveAstVisitor<void> {
  _TestAstCollector({this.filePath});

  final String? filePath;
  final List<String> forbiddenImports = <String>[];
  final List<String> layoutAnimations = <String>[];
  final List<AstNode> nonDirectionalGeometry = <AstNode>[];
  final List<AstNode> emptyCatches = <AstNode>[];
  final List<AstNode> designTimers = <AstNode>[];
  final List<AstNode> syncIoCalls = <AstNode>[];
  final List<AstNode> undisposedResources = <AstNode>[];
  final List<AstNode> unguardedNotifierWrites = <AstNode>[];
  final List<AstNode> nonFinitePainters = <AstNode>[];
  final List<AstNode> perfSlopWidgets = <AstNode>[];
  final List<AstNode> technicalInputs = <AstNode>[];
  final List<AstNode> staticFadeTransitions = <AstNode>[];
  final List<AstNode> rawOverlayEntries = <AstNode>[];
  final List<AstNode> hardcodedUiStrings = <AstNode>[];
  final List<AstNode> horizontalExtensibleChips = <AstNode>[];
  final List<AstNode> aiSlopChrome = <AstNode>[];
  final List<AstNode> nonCriticalReds = <AstNode>[];
  final List<AstNode> deepNesting = <AstNode>[];
  final List<AstNode> settingsMultiColumn = <AstNode>[];
  final List<AstNode> tabularTelemetry = <AstNode>[];
  final List<AstNode> instantTransitions = <AstNode>[];
  final List<AstNode> nonSmoothScroll = <AstNode>[];
  final List<AstNode> hardcodedPresetsAndTemplates = <AstNode>[];

  void _checkCall(AstNode node, ArgumentList args) {
    final prefixes = collectImportPrefixes(node);
    final target = extractCallTarget(node, prefixes);
    if (target == null) return;

    if (target.ctorName == null) {
      if (ForbidLayoutAnimationsRule.isForbiddenWidget(target.typeName)) {
        layoutAnimations.add(target.typeName);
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
    if (ForbidNonDirectionalGeometryRule.isForbiddenEdgeInsetsCall(
      target.typeName,
      target.ctorName,
      args,
    )) {
      nonDirectionalGeometry.add(node);
    }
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
    hardcodedUiStrings.addAll(
      ForbidHardcodedUiStringsRule.findViolations(
        node,
        args,
        importPrefixes: prefixes,
      ),
    );
    if (ForbidHorizontalExtensibleChipsRule.isViolation(
      node,
      args,
      importPrefixes: prefixes,
      filePath: filePath,
    )) {
      horizontalExtensibleChips.add(node);
    }
    if (ForbidAiSlopChromeRule.isCallViolation(
      node,
      args,
      importPrefixes: prefixes,
      filePath: filePath,
    )) {
      aiSlopChrome.add(node);
    }
    if (RequireTabularTelemetryRule.isViolation(
      node,
      args,
      importPrefixes: prefixes,
    )) {
      tabularTelemetry.add(node);
    }
    if (ForbidNonCriticalRedRule.isCallViolation(
      node,
      args,
      importPrefixes: prefixes,
      filePath: filePath,
    )) {
      nonCriticalReds.add(node);
    }
    if (ForbidSettingsMultiColumnRule.isCallViolation(
      node,
      args,
      importPrefixes: prefixes,
    )) {
      settingsMultiColumn.add(node);
    }
    if (ForbidInstantTransitionsRule.isViolation(
      node,
      args,
      importPrefixes: prefixes,
      filePath: filePath,
    )) {
      instantTransitions.add(node);
    }
    if (ForbidNonSmoothScrollRule.isCallViolation(
      node,
      importPrefixes: prefixes,
      filePath: filePath,
    )) {
      nonSmoothScroll.add(node);
    }
  }

  void _checkMember(AstNode node) {
    final prefixes = collectImportPrefixes(node);
    if (ForbidNonCriticalRedRule.isMemberViolation(
      node,
      importPrefixes: prefixes,
      filePath: filePath,
    )) {
      nonCriticalReds.add(node);
    }
    final member = extractMemberAccess(node, prefixes);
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
  void visitSimpleStringLiteral(SimpleStringLiteral node) {
    if (ForbidAiSlopChromeRule.containsDecorativeEmoji(node.value)) {
      aiSlopChrome.add(node);
    }
    if (ForbidHardcodedPresetsAndTemplatesRule.isForbiddenLiteral(
      node.value,
      filePath: filePath,
    )) {
      hardcodedPresetsAndTemplates.add(node);
    }
    super.visitSimpleStringLiteral(node);
  }

  @override
  void visitInterpolationString(InterpolationString node) {
    if (ForbidAiSlopChromeRule.containsDecorativeEmoji(node.value)) {
      aiSlopChrome.add(node);
    }
    super.visitInterpolationString(node);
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
  void visitBlockFunctionBody(BlockFunctionBody node) {
    unguardedNotifierWrites.addAll(
      RequireMountedBeforeNotifierWriteRule.findViolations(node),
    );
    deepNesting.addAll(ForbidDeepNestingRule.findViolations(node));
    super.visitBlockFunctionBody(node);
  }

  @override
  void visitClassDeclaration(ClassDeclaration node) {
    final badPaint = RequireFiniteCustomPainterRule.findViolation(node);
    if (badPaint != null) {
      nonFinitePainters.add(badPaint);
    }
    if (ForbidNonSmoothScrollRule.isClassViolation(node, filePath: filePath)) {
      nonSmoothScroll.add(node);
    }
    super.visitClassDeclaration(node);
  }

  @override
  void visitFunctionDeclaration(FunctionDeclaration node) {
    if (ForbidHardcodedPresetsAndTemplatesRule.isForbiddenIdentifier(
      node.name.lexeme,
      filePath: filePath,
    )) {
      hardcodedPresetsAndTemplates.add(node);
    }
    super.visitFunctionDeclaration(node);
  }

  @override
  void visitMethodDeclaration(MethodDeclaration node) {
    if (ForbidHardcodedPresetsAndTemplatesRule.isForbiddenIdentifier(
      node.name.lexeme,
      filePath: filePath,
    )) {
      hardcodedPresetsAndTemplates.add(node);
    }
    super.visitMethodDeclaration(node);
  }

  @override
  void visitVariableDeclaration(VariableDeclaration node) {
    if (ForbidHardcodedPresetsAndTemplatesRule.isForbiddenIdentifier(
      node.name.lexeme,
      filePath: filePath,
    )) {
      hardcodedPresetsAndTemplates.add(node);
    }
    super.visitVariableDeclaration(node);
  }
}

_TestAstCollector _analyze(String source, {String? filePath}) {
  final parsed = parseString(content: source);
  final collector = _TestAstCollector(filePath: filePath);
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

  test(
    'resolves import prefixes across geometry, timer, and animation rules',
    () {
      final collector = _analyze('''
import 'dart:async' as a;
import 'package:flutter/widgets.dart' as w;

w.Widget sneak() {
  final e = w.EdgeInsets.only(left: 8);
  final al = w.Alignment.centerLeft;
  final ta = w.TextAlign.left;
  final t = a.Timer.periodic(Duration.zero, (_) {});
  return w.Opacity(
    opacity: 0.5,
    child: w.ClipRect(
      clipBehavior: w.Clip.antiAliasWithSaveLayer,
      child: w.SizedBox(),
    ),
  );
}
''');
      expect(collector.nonDirectionalGeometry, hasLength(3));
      expect(collector.designTimers, hasLength(1));
      expect(collector.layoutAnimations, <String>[
        'Opacity',
        'Clip.antiAliasWithSaveLayer',
      ]);
    },
  );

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
    expect(collector.emptyCatches, hasLength(8));
  });

  test('catches silent return false, empty list, and empty string in broad catches and catchError', () {
    final collector = _analyze('''
Future<Object?> silentReturns(Future<Object?> f, void Function(Object) log) async {
  try { await f; } catch (_) { return false; }
  try { await f; } on Exception { return []; }
  try { await f; } on Object { return const []; }
  try { await f; } on Error { return ''; }
  try { await f; } catch (_) { return ""; }
  f.catchError((_) => false);
  f.catchError((_) => []);
  f.catchError((_) => const []);
  f.catchError((_) => '');
  f.catchError((_) { return false; });
  try { await f; } on Exception catch (e) { log(e); return false; }
  try { await f; } catch (_) { return true; }
  try { await f; } catch (_) { return ['ok']; }
  try { await f; } catch (_) { return 'ok'; }
  try { await f; } on FormatException { return false; }
  f.catchError((_) => true);
  return null;
}
''');
    expect(collector.emptyCatches, hasLength(10));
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
          MarkdownFolioView(
            markdown: 'b',
            onCopyCode: (s) => print(s),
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
    expect(collector.perfSlopWidgets, hasLength(4));
    expect(collector.undisposedResources, hasLength(1));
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

  test('forbids multi-word hardcoded string literals in showBistreConfirmDialog message and semanticsLabel', () {
    final collector = _analyze('''
Future<void> checkStrings(dynamic ctx, dynamic l10n, String name, int done, int total, String profile, String summary, String? opt) async {
  await showBistreConfirmDialog(
    ctx,
    title: l10n.t(L10nKey.title),
    message: 'Remove this API key from \$name?',
    confirmLabel: l10n.t(L10nKey.ok),
    cancelLabel: l10n.t(L10nKey.cancel),
  );
  await showBistreConfirmDialog(
    ctx,
    title: l10n.t(L10nKey.title),
    message: l10n.t(L10nKey.msg, {'name': name}),
    confirmLabel: l10n.t(L10nKey.ok),
    cancelLabel: l10n.t(L10nKey.cancel),
  );
  BistreInteractive(semanticsLabel: 'Work tasks: \$done of \$total done');
  BistreIconButton(semanticsLabel: opt ?? 'Close settings panel');
  BistreIconButton(semanticsLabel: '');
  BistreIconButton(semanticsLabel: 'settings');
  BistreIconButton(semanticsLabel: '\$profile · \$summary');
  BistreIconButton(semanticsLabel: l10n.t(L10nKey.close));
  BistreIconButton(semanticsLabel: l10n?.t(L10nKey.copy) ?? 'Copy CSV');
}
''');
    expect(collector.hardcodedUiStrings, hasLength(3));
  });

  test('forbids horizontal extensible chip/wrap rows, unapproved Axis.horizontal scrollers, and dynamic/oversized segmented controls while allowing fixed 2-3 item enums and narrow allowlists', () {
    final collector = _analyze('''
Widget buildBad(List<String> items, bool useDropdown) {
  return Column(
    children: [
      Wrap(
        children: [
          for (final item in items) InkChip(label: item),
        ],
      ),
      Wrap(
        children: items.map((e) => InkChip(label: e)).toList(),
      ),
      bistreWrap([
        ...items.map((e) => InkChip(label: e)),
      ]),
      bistreWrap(
        List.generate(items.length, (i) => InkChip(label: items[i])),
      ),
      Row(
        children: [
          InkChip(label: 'A'),
          InkChip(label: 'B'),
          InkChip(label: 'C'),
          InkChip(label: 'D'),
        ],
      ),
      bistreRow([
        InkChip(label: 'A'),
        InkChip(label: 'B'),
        InkChip(label: 'C'),
        InkChip(label: 'D'),
      ]),
      SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(children: [EngravedButton(label: 'A')]),
      ),
      ListView.builder(
        scrollDirection: Axis.horizontal,
        itemBuilder: (_, __) => EngravedButton(label: 'A'),
      ),
      BistreSegmentedControl<String>(
        options: [
          BistreSegmentedOption(value: 'a', label: 'A'),
          BistreSegmentedOption(value: 'b', label: 'B'),
          BistreSegmentedOption(value: 'c', label: 'C'),
          BistreSegmentedOption(value: 'd', label: 'D'),
        ],
      ),
      BistreSegmentedControl<String>(
        options: settingsSegmentedOptions(l10n, const [
          ('a', k1),
          ('b', k2),
          ('c', k3),
          ('d', k4),
        ]),
      ),
      BistreSegmentedControl<String>(
        options: [
          for (final item in items)
            BistreSegmentedOption(value: item, label: item),
        ],
      ),
      BistreSegmentedControl<String>(
        options: items.map((e) => BistreSegmentedOption(value: e, label: e)).toList(),
      ),
      // Non-allowlisted fallback branch must still fail
      if (useDropdown)
        BistreDropdown<String>(searchable: true, options: [])
      else
        bistreWrap([
          for (final item in items) InkChip(label: item),
        ]),
      // Allowed: fixed 2-item chip pair (including static conditional spread)
      bistreWrap([
        if (useDropdown) ...[
          InkChip(label: 'Bearer'),
          InkChip(label: 'OAuth'),
        ],
      ]),
      // Allowed: fixed 3-item segmented control
      BistreSegmentedControl<String>(
        options: [
          BistreSegmentedOption(value: 'a', label: 'A'),
          BistreSegmentedOption(value: 'b', label: 'B'),
          BistreSegmentedOption(value: 'c', label: 'C'),
        ],
      ),
      // Allowed: vertical ListView.builder
      ListView.builder(
        itemBuilder: (_, __) => InkChip(label: 'A'),
      ),
    ],
  );
}
''', filePath: '/repo/apps/bistre_app/lib/features/chat/some_view.dart');
    expect(collector.horizontalExtensibleChips, hasLength(13));

    final allowedScroller = _analyze(
      '''
Widget buildScroller() => SingleChildScrollView(
  scrollDirection: Axis.horizontal,
  child: Row(children: []),
);
''',
      filePath: '/repo/apps/bistre_app/lib/features/shell/chrome/global_search_modal.dart',
    );
    expect(allowedScroller.horizontalExtensibleChips, isEmpty);

    final allowedFallback = _analyze(
      '''
Widget buildFallback(List<String> items, bool useDropdown) => Column(
  children: [
    if (useDropdown)
      BistreDropdown<String>(searchable: true, options: [])
    else
      bistreWrap([
        for (final item in items) InkChip(label: item),
      ]),
  ],
);
''',
      filePath: '/repo/apps/bistre_app/lib/features/chat/composer/media_options_popover.dart',
    );
    expect(allowedFallback.horizontalExtensibleChips, isEmpty);

    final unsearchableFallback = _analyze(
      '''
Widget buildFallback(List<String> items, bool useDropdown) => Column(
  children: [
    if (useDropdown)
      BistreDropdown<String>(options: [])
    else
      bistreWrap([
        for (final item in items) InkChip(label: item),
      ]),
  ],
);
''',
      filePath: '/repo/apps/bistre_app/lib/features/chat/composer/media_options_popover.dart',
    );
    expect(unsearchableFallback.horizontalExtensibleChips, hasLength(1));

    final allowedSchemaSegmented = _analyze(
      '''
Widget buildSchema(List<dynamic> choices) => BistreSegmentedControl<String>(
  options: [
    for (final c in choices) BistreSegmentedOption(value: c, label: c),
  ],
);
''',
      filePath: '/repo/apps/bistre_app/lib/features/settings/shared/schema_settings_sheet.dart',
    );
    expect(allowedSchemaSegmented.horizontalExtensibleChips, isEmpty);
  });

  test('forbids gratuitous gradients, heavy/raw BoxShadow glows, nested bordered boxes, and decorative emoji while allowing approved shaders and tokens', () {
    final bad = _analyze('''
Widget buildSlop(dynamic theme) {
  return Column(
    children: [
      // 1. BoxDecoration gradient (2 hits: BoxDecoration + LinearGradient)
      DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(colors: [theme.bgCanvas, theme.bgSurface]),
        ),
      ),
      // 2. RadialGradient & SweepGradient (2 hits)
      RadialGradient(colors: []),
      SweepGradient(colors: []),
      // 3. Heavy blurRadius > 16 (1 hit)
      BoxShadow(color: theme.accentBrass, blurRadius: 24),
      // 4. Excessive spreadRadius > 4 (1 hit)
      BoxShadow(color: theme.accentBrass, blurRadius: 8, spreadRadius: 6),
      // 5. Raw hardcoded Color in BoxShadow (1 hit)
      BoxShadow(color: Color(0xFF00FFAA), blurRadius: 8),
      // 6. Direct nested bordered DecoratedBox (1 hit)
      DecoratedBox(
        decoration: BoxDecoration(border: Border.all(color: theme.borderHairline)),
        child: Padding(
          padding: EdgeInsetsDirectional.all(8),
          child: DecoratedBox(
            decoration: BoxDecoration(border: Border.all(color: theme.borderHairline)),
            child: SizedBox(),
          ),
        ),
      ),
      // 7. Direct nested bordered FolioSurface (1 hit)
      FolioSurface(
        child: FolioSurface(child: SizedBox()),
      ),
      // 8. Decorative emoji in UI strings (2 hits)
      Text('Launch \\u{1F680}'),
      Text('Sparkle \\u{2728} \$theme'),
    ],
  );
}
''', filePath: '/repo/apps/bistre_app/lib/features/chat/bad_chrome.dart');
    expect(bad.aiSlopChrome, hasLength(11));

    final good = _analyze('''
Widget buildClean(dynamic theme) {
  return Column(
    children: [
      // Allowed: subtle theme-token BoxShadow within blur <= 16, spread <= 4
      BoxShadow(color: theme.accentBrass.withValues(alpha: 0.16), blurRadius: 8, spreadRadius: 1.5),
      // Allowed: outer bordered FolioSurface with borderless inner FolioSurface
      FolioSurface(
        child: FolioSurface(bordered: false, child: SizedBox()),
      ),
      // Allowed: plain ASCII/punctuation text
      Text('Verified status: 100%'),
    ],
  );
}
''', filePath: '/repo/apps/bistre_app/lib/features/chat/clean_chrome.dart');
    expect(good.aiSlopChrome, isEmpty);

    final allowedShader = _analyze('''
final g = LinearGradient(colors: []);
''', filePath: '/repo/apps/bistre_app/lib/design/motion/scroll_edge_fade.dart');
    expect(allowedShader.aiSlopChrome, isEmpty);

    final allowedTokenShadow = _analyze(
      '''
final s = BoxShadow(color: Color(0xFF19120D), blurRadius: 28, spreadRadius: 6);
''',
      filePath:
          '/repo/apps/bistre_app/lib/design/theme/bistre_decorations.dart',
    );
    expect(allowedTokenShadow.aiSlopChrome, isEmpty);
  });

  test('forbids aggressive red Color literals and Colors.red outside critical/destructive semantic tokens', () {
    final bad = _analyze('''
Widget buildBadButton() {
  final primaryBg = const Color(0xFFEF4444);
  final badgeColor = Color.fromARGB(255, 220, 38, 38);
  final accent = Color.fromRGBO(255, 59, 48, 1.0);
  final fromRed = Color.from(alpha: 1.0, red: 0.94, green: 0.27, blue: 0.27);
  final dot = Colors.red;
  final chip = Colors.redAccent;
  return SizedBox(key: ValueKey([primaryBg, badgeColor, accent, fromRed, dot, chip]));
}
''', filePath: '/repo/apps/bistre_app/lib/features/chat/bad_red.dart');
    expect(bad.nonCriticalReds, hasLength(6));

    final good = _analyze('''
class ThemeTokens {
  static const statusErr = Color(0xFFDC2626);
  static const dangerFill = Color(0xFFEF4444);
  static const destructiveAction = Colors.red;
  static const criticalBanner = Color(0xFFFF0000);
  static const accentWax = Color(0xFF8E291A);
  static const deepWax = Color(0xFF7D2D1B);
  static const warmAmber = Color(0xFFE5965A);
  static const warmFrom = Color.from(alpha: 1.0, red: 0.56, green: 0.16, blue: 0.10);
  static const transparent = Color(0x00000000);
}
''', filePath: '/repo/apps/bistre_app/lib/features/chat/good_colors.dart');
    expect(good.nonCriticalReds, isEmpty);

    final allowedSpectrum = _analyze('''
class BistreHsv {
  static List<Color> hueSpectrumColors() => const <Color>[
    Color(0xFFFF0000),
    Color(0xFFFFFF00),
  ];
}
''', filePath: '/repo/apps/bistre_app/lib/design/theme/bistre_theme.dart');
    expect(allowedSpectrum.nonCriticalReds, isEmpty);
  });

  test('forbids control-flow nesting deeper than 6 while allowing early returns, else-if chains, and nested closures', () {
    final bad = _analyze('''
void deeplyNested(bool a, bool b, List<int> items, int mode) {
  if (a) {
    for (final x in items) {
      if (b) {
        switch (mode) {
          case 1:
            while (x > 0) {
              try {
                if (x == 1) {
                  return;
                }
              } catch (e) {
                rethrow;
              }
            }
        }
      }
    }
  }
}
''', filePath: '/repo/apps/bistre_app/lib/features/chat/deep.dart');
    expect(bad.deepNesting, hasLength(1));

    final good = _analyze('''
int flatWithGuards(bool a, bool b, List<int> items, int mode) {
  if (!a || !b) return 0;
  for (final x in items) {
    if (x == 0) {
      continue;
    } else if (x == 1) {
      return 1;
    } else if (x == 2) {
      return 2;
    } else if (x == 3) {
      return 3;
    } else if (x == 4) {
      return 4;
    } else if (x == 5) {
      return 5;
    } else if (x == 6) {
      return 6;
    }
  }
  if (a) {
    if (b) {
      if (mode == 1) {
        final cb = () {
          if (a) {
            if (b) {
              if (mode == 1) {
                return 1;
              }
            }
          }
          return 0;
        };
        return cb();
      }
    }
  }
  return 0;
}
''', filePath: '/repo/apps/bistre_app/lib/features/chat/flat.dart');
    expect(good.deepNesting, isEmpty);
  });

  test('bistre_forbid_settings_multi_column flags two-column bands, master-detail panes, grids, and side-by-side section rows', () {
    final bad = _analyze('''
Widget buildBad() {
  return Column(children: [
    SettingsTwoColumnBand(start: a(), end: b()),
    SettingsTwoColumnGrid(children: [a(), b()]),
    SettingsMasterDetailPane(master: a(), detail: b()),
    GridView.count(crossAxisCount: 2, children: [a(), b()]),
    Row(children: [
      Expanded(child: BistreSettingsSection(children: [a()])),
      Expanded(child: BistreSettingsSection(children: [b()])),
    ]),
    bistreRow([
      SchemaSettingsSheet(sectionIds: const ['a']),
      SchemaSettingsSheet(sectionIds: const ['b']),
    ]),
  ]);
}
''', filePath: '/repo/apps/bistre_app/lib/features/settings/bad.dart');
    expect(bad.settingsMultiColumn, hasLength(6));

    final good = _analyze('''
Widget buildGood() {
  return bistreColumn([
    SettingsSubpageHeader(onBack: () {}, title: 'Provider settings'),
    BistreSettingsSection(children: [
      SettingsDrilldownRow(label: 'OpenAI', onTap: () {}),
      SettingsDrilldownRow(label: 'Anthropic', onTap: () {}),
      Row(children: [Text('Label'), Button()]),
    ]),
    SchemaSettingsSheet(sectionIds: const ['a', 'b']),
  ]);
}
''', filePath: '/repo/apps/bistre_app/lib/features/settings/good.dart');
    expect(good.settingsMultiColumn, isEmpty);
  });

  test('bistre_forbid_ai_slop_chrome rejects standalone >1.5dp or colorized left/start blockquote borders while allowing rounded-rectangle paired colorized blockquotes and neutral hairlines', () {
    final bad = _analyze('''
Widget buildBad(dynamic theme, bool hc) {
  return ClipRRect(
    borderRadius: BorderRadius.circular(10),
    child: Column(children: [
      DecoratedBox(
        decoration: BoxDecoration(
          border: Border(left: BorderSide(color: c, width: 2.5)),
        ),
        child: Text('standalone quote inside outer column'),
      ),
      DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.zero,
          border: BorderDirectional(start: BorderSide(color: c, width: hc ? 3 : 2)),
        ),
        child: Text('zero-radius callout'),
      ),
      ClipRRect(
        borderRadius: BorderRadius.zero,
        child: DecoratedBox(
          decoration: BoxDecoration(
            border: Border(left: BorderSide(color: theme.accentBrass)),
          ),
          child: Text('zero-radius clip accent quote'),
        ),
      ),
      DecoratedBox(
        decoration: BoxDecoration(
          border: BorderDirectional(
            start: BorderSide(color: theme.statusWarn.withValues(alpha: 0.65), width: 1.5),
          ),
        ),
        child: Text('start-only status callout'),
      ),
    ]),
  );
}
''', filePath: '/repo/apps/bistre_app/lib/features/chat/bad_quote.dart');
    expect(bad.aiSlopChrome, hasLength(4));

    final good = _analyze('''
Widget buildGood(dynamic theme) {
  return Column(children: [
    DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: theme.borderHairline),
      ),
      child: Text('rounded callout'),
    ),
    DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BistreRadius.card,
        border: Border(left: BorderSide(color: theme.accentBrass, width: 3)),
      ),
      child: Text('colorized blockquote with same-box rounded corners'),
    ),
    ClipRRect(
      borderRadius: BorderRadius.circular(10),
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: BorderDirectional(
            start: BorderSide(color: theme.statusWarn, width: 3),
          ),
        ),
        child: Text('colorized blockquote wrapped in ClipRRect'),
      ),
    ),
    Container(
      decoration: BoxDecoration(
        borderRadius: BistreRadius.card,
        color: theme.bgSurface,
      ),
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: Border(left: BorderSide(color: theme.accentWax, width: 2.5)),
        ),
        child: Text('colorized blockquote wrapped in rounded Container'),
      ),
    ),
    DecoratedBox(
      decoration: BoxDecoration(
        border: BorderDirectional(start: BorderSide(color: theme.borderHairline, width: 1.5)),
      ),
      child: Text('neutral hairline divider'),
    ),
  ]);
}
''', filePath: '/repo/apps/bistre_app/lib/features/chat/good_quote.dart');
    expect(good.aiSlopChrome, isEmpty);
  });

  test('Guard 6: bans Chip/ActionChip/ChoiceChip, IntrinsicHeight/Width in ListView/SliverList, and non-tabular numeric telemetry Text', () {
    final badChips = _analyze('''
Widget buildChips() {
  return Column(children: [
    Chip(label: Text('A')),
    ActionChip(label: Text('B'), onPressed: () {}),
    ChoiceChip(label: Text('C'), selected: true),
  ]);
}
''', filePath: '/repo/apps/bistre_app/lib/features/settings/bad_chips.dart');
    expect(badChips.horizontalExtensibleChips, hasLength(3));

    final badListIntrinsic = _analyze('''
Widget buildLists() {
  return Column(children: [
    ListView(children: [IntrinsicHeight(child: Row())]),
    SliverList(delegate: SliverChildBuilderDelegate((_, __) => IntrinsicWidth(child: Row()))),
  ]);
}
''', filePath: '/repo/apps/bistre_app/lib/features/chat/bad_list.dart');
    expect(badListIntrinsic.perfSlopWidgets, hasLength(2));

    final badTelemetry = _analyze('''
Widget buildTelemetry(int tokens, int latencyMs, double pct) {
  return Column(children: [
    Text('\$tokens tok'),
    Text('\$latencyMs ms', style: TextStyle(fontSize: 12)),
    Text('\$pct%', style: TextStyle(fontFeatures: [FontFeature.tabularFigures()])),
    Text('Plain prose label'),
  ]);
}
''', filePath: '/repo/apps/bistre_app/lib/features/chat/telemetry.dart');
    expect(badTelemetry.tabularTelemetry, hasLength(2));
  });

  test('forbids un-animated dialogs, instant PageRouteBuilder, and unconditional Duration.zero switch transitions', () {
    final bad = _analyze('''
Widget buildRoutes(BuildContext context, Widget child) {
  showDialog(context: context, builder: (_) => child);
  showGeneralDialog(context: context, pageBuilder: (_, __, ___) => child);
  final raw = RawDialogRoute(pageBuilder: (_, __, ___) => child);
  final instantRoute = PageRouteBuilder(
    pageBuilder: (_, __, ___) => child,
    transitionDuration: BistreMotion.instant,
    transitionsBuilder: (_, a, __, c) => FadeTransition(opacity: a, child: c),
  );
  final bareRoute = PageRouteBuilder(pageBuilder: (_, __, ___) => child);
  return AnimatedSwitcher(
    duration: Duration.zero,
    child: child,
  );
}
''', filePath: '/repo/apps/bistre_app/lib/features/chat/bad_motion.dart');
    expect(bad.instantTransitions, hasLength(6));

    final good = _analyze('''
Widget buildSmooth(BuildContext context, Widget child, bool reduceMotion) {
  final route = PageRouteBuilder(
    pageBuilder: (_, __, ___) => child,
    transitionDuration: BistreMotion.resolve(context, BistreMotion.open),
    reverseTransitionDuration: BistreMotion.resolve(context, BistreMotion.close),
    transitionsBuilder: (_, a, __, c) => FadeTransition(opacity: a, child: c),
  );
  return FolioSwitchTransition(
    duration: reduceMotion ? Duration.zero : BistreMotion.open,
    child: child,
  );
}
''', filePath: '/repo/apps/bistre_app/lib/features/chat/good_motion.dart');
    expect(good.instantTransitions, isEmpty);

    final enforcedRootShell = _analyze('''
Route<void> buildLegacy(Widget child) {
  return PageRouteBuilder(
    pageBuilder: (_, __, ___) => child,
    transitionDuration: BistreMotion.instant,
  );
}
''', filePath: '/repo/apps/bistre_app/lib/app/bistre_root_app_shell.dart');
    expect(enforcedRootShell.instantTransitions, hasLength(1));
  });

  test('forbids BouncingScrollPhysics, direct ClampingScrollPhysics, and ad-hoc ScrollBehavior subclasses', () {
    final bad = _analyze('''
class CustomScroll extends ScrollBehavior {}

Widget buildLists() {
  return Column(children: [
    ListView(physics: const BouncingScrollPhysics()),
    ListView(physics: const ClampingScrollPhysics()),
    ScrollConfiguration(behavior: const ScrollBehavior(), child: SizedBox()),
  ]);
}
''', filePath: '/repo/apps/bistre_app/lib/features/chat/bad_scroll.dart');
    expect(bad.nonSmoothScroll, hasLength(4));

    final canonical = _analyze(
      '''
class BistreScrollBehavior extends ScrollBehavior {
  ScrollPhysics buildPhysics() => const ClampingScrollPhysics();
}
''',
      filePath:
          '/repo/apps/bistre_app/lib/design/controls/bistre_scrollbar.dart',
    );
    expect(canonical.nonSmoothScroll, isEmpty);

    final enforcedCompare = _analyze(
      '''
Widget buildLegacyCompare() {
  return ListView(physics: const ClampingScrollPhysics());
}
''',
      filePath: '/repo/apps/bistre_app/lib/features/chat/feed/branch_compare_views.dart',
    );
    expect(enforcedCompare.nonSmoothScroll, hasLength(1));
  });

  test('forbids hardcoded extra provider preset URLs and canned prompt template catalogs', () {
    final bad = _analyze('''
const String deepseekUrl = 'https://api.deepseek.com/v1';
const String ollamaUrl = 'http://127.0.0.1:11434/v1';
const List<String> starterTemplates = <String>['Coding', 'Writing'];
List<String> _templateOptions() => const <String>[];
''', filePath: '/repo/apps/bistre_app/lib/features/settings/bad_presets.dart');
    expect(bad.hardcodedPresetsAndTemplates, hasLength(4));

    final good = _analyze(
      '''
const List<String> builtInProviders = <String>[
  'https://openrouter.ai/api/v1',
  'https://api.openai.com/v1',
  'https://api.anthropic.com/v1',
  'https://generativelanguage.googleapis.com/v1beta',
];
''',
      filePath:
          '/repo/apps/bistre_app/lib/features/settings/good_providers.dart',
    );
    expect(good.hardcodedPresetsAndTemplates, isEmpty);

    final allowlisted = _analyze(
      '''
List<String> _templateOptions() => const <String>[];
''',
      filePath: '/repo/apps/bistre_app/lib/features/assistants/system_prompt_workbench.dart',
    );
    expect(allowlisted.hardcodedPresetsAndTemplates, isEmpty);
  });
}
