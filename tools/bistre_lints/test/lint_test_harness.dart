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

TestAstCollector analyzeLintSource(String source, {String? filePath}) {
  final parsed = parseString(content: source);
  final collector = TestAstCollector(filePath: filePath);
  parsed.unit.accept(collector);
  return collector;
}
