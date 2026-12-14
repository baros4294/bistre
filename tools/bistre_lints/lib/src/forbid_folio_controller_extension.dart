import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/error/error.dart';
import 'package:bistre_lints/src/target_path.dart';

/// Bans `extension ... on FolioController` sprawl so domain state is extracted into
/// standalone notifiers/controllers instead of extending the monolithic controller.
class ForbidFolioControllerExtensionRule extends AnalysisRule {
  static const LintCode code = LintCode(
    'bistre_forbid_folio_controller_extension',
    'Adding an extension on FolioController is forbidden.',
    correctionMessage: 'Extract domain state and actions into a dedicated ChangeNotifier/controller instead of extending FolioController.',
    severity: DiagnosticSeverity.ERROR,
  );

  /// Temporary shrinking pre-2B baseline for legacy FolioController extensions.
  static const Set<String> _pre2bLegacyExtensions = <String>{
    'FolioQuickEntry',
    'FolioProjects',
    'FolioControllerPaging',
    'FolioBootActions',
    'FolioCatalogActions',
    'FolioChatActions',
    'FolioExtrasActions',
    'FolioLibrary',
    'FolioControllerMedia',
    'FolioNavigationAndSettingsActions',
    'FolioRunState',
    'FolioSessionActions',
    'FolioStudioActions',
    'FolioThreadActions',
  };

  ForbidFolioControllerExtensionRule()
    : super(
        name: 'bistre_forbid_folio_controller_extension',
        description: 'Forbids new `extension ... on FolioController` declarations in apps/bistre_app/lib.',
      );

  @override
  LintCode get diagnosticCode => code;

  @override
  void registerNodeProcessors(
    RuleVisitorRegistry registry,
    RuleContext context,
  ) {
    if (!isBistreAppLib(context)) return;
    registry.addExtensionDeclaration(
      this,
      _FolioExtensionVisitor(this, allowLegacyBaseline: true),
    );
  }

  /// Pure helper for unit tests and plugin visitor.
  static bool isViolation(
    ExtensionDeclaration node, {
    bool allowLegacyBaseline = false,
  }) {
    final onClause = node.onClause;
    if (onClause == null) return false;
    final extendedType = onClause.extendedType;
    final typeName = extendedType is NamedType
        ? extendedType.name.lexeme
        : extendedType.toSource().trim();
    if (typeName != 'FolioController') return false;
    final extName = node.name?.lexeme;
    if (allowLegacyBaseline &&
        extName != null &&
        _pre2bLegacyExtensions.contains(extName)) {
      return false;
    }
    return true;
  }
}

class _FolioExtensionVisitor extends SimpleAstVisitor<void> {
  _FolioExtensionVisitor(this.rule, {required this.allowLegacyBaseline});

  final AnalysisRule rule;
  final bool allowLegacyBaseline;

  @override
  void visitExtensionDeclaration(ExtensionDeclaration node) {
    if (ForbidFolioControllerExtensionRule.isViolation(
      node,
      allowLegacyBaseline: allowLegacyBaseline,
    )) {
      rule.reportAtNode(node);
    }
  }
}
