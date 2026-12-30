import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:bistre_lints/src/ast_helpers.dart';
import 'package:bistre_lints/src/forbid_ai_slop_chrome.dart';
import 'package:bistre_lints/src/forbid_deep_nesting.dart';
import 'package:bistre_lints/src/forbid_empty_catch.dart';
import 'package:bistre_lints/src/forbid_feature_sync_io.dart';
import 'package:bistre_lints/src/forbid_hardcoded_presets.dart';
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

class TestAstCollector extends RecursiveAstVisitor<void> {
  TestAstCollector({this.filePath});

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
    final p = collectImportPrefixes(node);
    final t = extractCallTarget(node, p);
    if (t == null) return;

    if (t.ctorName == null &&
        ForbidLayoutAnimationsRule.isForbiddenWidget(t.typeName)) {
      layoutAnimations.add(t.typeName);
    }
    if (ForbidLayoutAnimationsRule.isForbiddenDesignTimer(
      t.typeName,
      t.ctorName,
    ))
      designTimers.add(node);
    if (ForbidLayoutAnimationsRule.isStaticFadeTransition(t.typeName, args, p))
      staticFadeTransitions.add(node);
    if (ForbidLayoutAnimationsRule.isForbiddenRawOverlayEntry(t.typeName))
      rawOverlayEntries.add(node);
    if (ForbidNonDirectionalGeometryRule.isForbiddenEdgeInsetsCall(
      t.typeName,
      t.ctorName,
      args,
    )) {
      nonDirectionalGeometry.add(node);
    }
    if (ForbidUndisposedResourcesRule.isViolation(node, importPrefixes: p))
      undisposedResources.add(node);
    if (ForbidPerfSlopWidgetsRule.isViolation(node, args, importPrefixes: p))
      perfSlopWidgets.add(node);
    if (RequireTechnicalInputLtrRule.isViolation(node, args, importPrefixes: p))
      technicalInputs.add(node);
    hardcodedUiStrings.addAll(
      ForbidHardcodedUiStringsRule.findViolations(
        node,
        args,
        importPrefixes: p,
      ),
    );
    if (ForbidHorizontalExtensibleChipsRule.isViolation(
      node,
      args,
      importPrefixes: p,
      filePath: filePath,
    )) {
      horizontalExtensibleChips.add(node);
    }
    if (ForbidAiSlopChromeRule.isCallViolation(
      node,
      args,
      importPrefixes: p,
      filePath: filePath,
    )) {
      aiSlopChrome.add(node);
    }
    if (RequireTabularTelemetryRule.isViolation(node, args, importPrefixes: p))
      tabularTelemetry.add(node);
    if (ForbidNonCriticalRedRule.isCallViolation(
      node,
      args,
      importPrefixes: p,
      filePath: filePath,
    )) {
      nonCriticalReds.add(node);
    }
    if (ForbidSettingsMultiColumnRule.isCallViolation(
      node,
      args,
      importPrefixes: p,
    ))
      settingsMultiColumn.add(node);
    if (ForbidInstantTransitionsRule.isViolation(node, args, importPrefixes: p))
      instantTransitions.add(node);
    if (ForbidNonSmoothScrollRule.isCallViolation(
      node,
      importPrefixes: p,
      filePath: filePath,
    )) {
      nonSmoothScroll.add(node);
    }
  }

  void _checkMember(AstNode node) {
    final p = collectImportPrefixes(node);
    if (ForbidNonCriticalRedRule.isMemberViolation(
      node,
      importPrefixes: p,
      filePath: filePath,
    )) {
      nonCriticalReds.add(node);
    }
    final m = extractMemberAccess(node, p);
    if (m == null) return;
    if (ForbidNonDirectionalGeometryRule.isForbiddenAlignmentMember(
      m.typeName,
      m.memberName,
    )) {
      nonDirectionalGeometry.add(node);
    }
    if (ForbidLayoutAnimationsRule.isForbiddenClipMember(
      m.typeName,
      m.memberName,
    )) {
      layoutAnimations.add('${m.typeName}.${m.memberName}');
    }
  }

  void _checkDeclName(AstNode node, String name) {
    if (ForbidHardcodedPresetsAndTemplatesRule.isForbiddenIdentifier(name)) {
      hardcodedPresetsAndTemplates.add(node);
    }
  }

  @override
  void visitCatchClause(CatchClause node) {
    if (ForbidEmptyCatchRule.isEmptyCatch(node)) emptyCatches.add(node);
    super.visitCatchClause(node);
  }

  @override
  void visitSimpleStringLiteral(SimpleStringLiteral node) {
    if (ForbidAiSlopChromeRule.containsDecorativeEmoji(node.value))
      aiSlopChrome.add(node);
    if (ForbidHardcodedPresetsAndTemplatesRule.isForbiddenLiteral(node.value)) {
      hardcodedPresetsAndTemplates.add(node);
    }
    super.visitSimpleStringLiteral(node);
  }

  @override
  void visitInterpolationString(InterpolationString node) {
    if (ForbidAiSlopChromeRule.containsDecorativeEmoji(node.value))
      aiSlopChrome.add(node);
    super.visitInterpolationString(node);
  }

  @override
  void visitImportDirective(ImportDirective node) {
    final uri = node.uri.stringValue;
    if (ForbidUiKitsRule.isForbiddenUri(uri)) forbiddenImports.add(uri!);
    super.visitImportDirective(node);
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    if (ForbidEmptyCatchRule.isEmptyCatchErrorCall(node))
      emptyCatches.add(node);
    if (ForbidSyncIoInFeaturesRule.isViolation(node)) syncIoCalls.add(node);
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
    if (badPaint != null) nonFinitePainters.add(badPaint);
    if (ForbidNonSmoothScrollRule.isClassViolation(node, filePath: filePath))
      nonSmoothScroll.add(node);
    super.visitClassDeclaration(node);
  }

  @override
  void visitFunctionDeclaration(FunctionDeclaration node) {
    _checkDeclName(node, node.name.lexeme);
    super.visitFunctionDeclaration(node);
  }

  @override
  void visitMethodDeclaration(MethodDeclaration node) {
    _checkDeclName(node, node.name.lexeme);
    super.visitMethodDeclaration(node);
  }

  @override
  void visitVariableDeclaration(VariableDeclaration node) {
    _checkDeclName(node, node.name.lexeme);
    super.visitVariableDeclaration(node);
  }
}

TestAstCollector analyzeLintSource(String source, {String? filePath}) {
  final parsed = parseString(content: source);
  final collector = TestAstCollector(filePath: filePath);
  parsed.unit.accept(collector);
  return collector;
}
