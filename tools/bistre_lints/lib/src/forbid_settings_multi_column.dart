import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/error/error.dart';
import 'package:bistre_lints/src/ast_helpers.dart';
import 'package:bistre_lints/src/target_path.dart';

/// Forbids dual sidebars, multi-column section splits, master-detail splits,
/// and grid menus inside `apps/bistre_app/lib/features/settings/**`:
/// 1. Forbids `SettingsTwoColumnBand`, `SettingsTwoColumnGrid`,
///    `SettingsMasterDetailPane`, and `GridView`.
/// 2. Forbids `Row` or `bistreRow` placing 2+ `BistreSettingsSection`,
///    `SchemaSettingsSheet`, or `SettingsDrilldownRow` widgets side-by-side.
///
/// Settings uses one navigation sidebar and one continuous vertically scrolling
/// column per page. Clean single-column drill-down subpages (using
/// `SettingsSubpageHeader` and vertically stacked `SettingsDrilldownRow` items)
/// are allowed for deep multi-entity configuration.
class ForbidSettingsMultiColumnRule extends AnalysisRule {
  static const LintCode code = LintCode(
    'bistre_forbid_settings_multi_column',
    'Settings views must use one sidebar and a single continuous scrolling vertical column (or a clean single-column drill-down subpage) instead of dual sidebars, two-column splits, master-detail panes, or grid menus.',
    correctionMessage: 'Stack BistreSettingsSection / SchemaSettingsSheet / SettingsDrilldownRow items vertically or drill into a single-column subpage with SettingsSubpageHeader (see docs/UI_DESIGN.md).',
    severity: DiagnosticSeverity.ERROR,
  );

  static const Set<String> _forbiddenWidgets = <String>{
    'SettingsTwoColumnBand',
    'SettingsTwoColumnGrid',
    'SettingsMasterDetailPane',
    'GridView',
  };

  static const Set<String> _sectionWidgets = <String>{
    'BistreSettingsSection',
    'SchemaSettingsSheet',
    'SettingsDrilldownRow',
  };

  static const Set<String> _rowCalls = <String>{'Row', 'bistreRow'};

  ForbidSettingsMultiColumnRule()
    : super(
        name: 'bistre_forbid_settings_multi_column',
        description: 'Forbids multi-column section splits and grid menus in apps/bistre_app/lib/features/settings/**.',
      );

  @override
  LintCode get diagnosticCode => code;

  @override
  void registerNodeProcessors(
    RuleVisitorRegistry registry,
    RuleContext context,
  ) {
    if (!isBistreSettingsLib(context)) return;
    final visitor = _SettingsMultiColumnVisitor(this);
    registry.addInstanceCreationExpression(this, visitor);
    registry.addMethodInvocation(this, visitor);
  }

  /// Pure helper for unit tests and plugin visitor.
  static bool isCallViolation(
    AstNode node,
    ArgumentList args, {
    Set<String>? importPrefixes,
  }) {
    final prefixes = importPrefixes ?? collectImportPrefixes(node);
    final target = extractCallTarget(node, prefixes);
    if (target == null) return false;

    if (_forbiddenWidgets.contains(target.typeName)) return true;

    if (!_rowCalls.contains(target.typeName)) return false;
    final listLiteral = _extractRowChildren(target.typeName, args);
    if (listLiteral == null) return false;

    var sectionSlotCount = 0;
    for (final elem in listLiteral.elements) {
      if (_containsSettingsSection(elem, prefixes)) {
        sectionSlotCount++;
        if (sectionSlotCount >= 2) return true;
      }
    }
    return false;
  }

  static ListLiteral? _extractRowChildren(String rowName, ArgumentList args) {
    if (rowName == 'bistreRow') {
      if (args.arguments.isNotEmpty && args.arguments.first is ListLiteral) {
        return args.arguments.first as ListLiteral;
      }
      return null;
    }
    for (final arg in args.arguments) {
      if (arg is NamedArgument && arg.name.lexeme == 'children') {
        final expr = arg.argumentExpression;
        if (expr is ListLiteral) return expr;
      }
    }
    return null;
  }

  static bool _containsSettingsSection(
    AstNode node,
    Set<String> importPrefixes,
  ) {
    final finder = _SectionFinder(importPrefixes);
    node.accept(finder);
    return finder.found;
  }
}

class _SectionFinder extends RecursiveAstVisitor<void> {
  _SectionFinder(this.importPrefixes);

  final Set<String> importPrefixes;
  bool found = false;

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    if (found) return;
    final target = extractCallTarget(node, importPrefixes);
    if (target != null &&
        ForbidSettingsMultiColumnRule._sectionWidgets.contains(
          target.typeName,
        )) {
      found = true;
      return;
    }
    super.visitInstanceCreationExpression(node);
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    if (found) return;
    final target = extractCallTarget(node, importPrefixes);
    if (target != null &&
        ForbidSettingsMultiColumnRule._sectionWidgets.contains(
          target.typeName,
        )) {
      found = true;
      return;
    }
    super.visitMethodInvocation(node);
  }
}

class _SettingsMultiColumnVisitor extends SimpleAstVisitor<void> {
  _SettingsMultiColumnVisitor(this.rule);

  final ForbidSettingsMultiColumnRule rule;

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    if (ForbidSettingsMultiColumnRule.isCallViolation(
      node,
      node.argumentList,
    )) {
      rule.reportAtNode(node);
    }
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    if (ForbidSettingsMultiColumnRule.isCallViolation(
      node,
      node.argumentList,
    )) {
      rule.reportAtNode(node);
    }
  }
}
