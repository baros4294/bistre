import 'package:analyzer/dart/ast/ast.dart';
import 'package:bistre_lints/src/ast_helpers.dart';
import 'package:bistre_lints/src/lint_rule.dart';

/// Forbids multi-column section splits and grid menus inside
/// `apps/bistre_app/lib/features/settings/**`:
/// 1. Forbids `GridView`.
/// 2. Forbids `Row` or `bistreRow` placing 2+ `BistreSettingsSection`,
///    `SchemaSettingsSheet`, or `SettingsDrilldownRow` widgets side-by-side.
///
/// Settings uses one navigation sidebar and one continuous vertically scrolling
/// column per page, plus single-column drill-down subpages
/// (`SettingsSubpageHeader` + `SettingsDrilldownRow`).
abstract final class ForbidSettingsMultiColumnRule {
  static const BistreLintCode code = BistreLintCode(
    'bistre_forbid_settings_multi_column',
    'Multi-column Settings layout: GridView or side-by-side Settings sections violate the single-column Settings layout.',
    correctionMessage: 'Stack BistreSettingsSection, SchemaSettingsSheet, or SettingsDrilldownRow vertically, or drill into a single-column subpage with SettingsSubpageHeader (see docs/UI_DESIGN.md).',
  );

  static const Set<String> _sectionWidgets = <String>{
    'BistreSettingsSection',
    'SchemaSettingsSheet',
    'SettingsDrilldownRow',
  };

  static const Set<String> _rowCalls = <String>{'Row', 'bistreRow'};

  /// Pure helper for unit tests and CLI visitor.
  static bool isCallViolation(
    AstNode node,
    ArgumentList args, {
    Set<String>? importPrefixes,
  }) {
    final prefixes = importPrefixes ?? collectImportPrefixes(node);
    final target = extractCallTarget(node, prefixes);
    if (target == null) return false;

    if (target.typeName == 'GridView') return true;

    if (!_rowCalls.contains(target.typeName)) return false;
    final listLiteral = _extractRowChildren(target.typeName, args);
    if (listLiteral == null) return false;

    var sectionSlotCount = 0;
    for (final elem in listLiteral.elements) {
      if (containsCallTarget(elem, _sectionWidgets, prefixes)) {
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
    final expr = findNamedArg(args, 'children');
    return expr is ListLiteral ? expr : null;
  }
}
