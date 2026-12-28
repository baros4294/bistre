import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/error/error.dart';
import 'package:bistre_lints/src/ast_helpers.dart';
import 'package:bistre_lints/src/target_path.dart';

/// Enforces `docs/UI_DESIGN.md` Section 6: require smooth scrolling across
/// desktop and mobile scroll views via `BistreScrollBehavior` with zero bounce
/// or overshoot. Forbids `BouncingScrollPhysics`, direct `ClampingScrollPhysics`
/// overrides on scrollable views, and ad-hoc `ScrollBehavior` subclasses outside
/// `apps/bistre_app/lib/design/controls/bistre_scrollbar.dart`.
class ForbidNonSmoothScrollRule extends AnalysisRule {
  static const LintCode code = LintCode(
    'bistre_forbid_non_smooth_scroll',
    'Non-smooth or bouncing scroll physics override violates smooth scrolling (docs/UI_DESIGN.md Section 6).',
    correctionMessage: 'Inherit BistreScrollBehavior smooth scroll physics instead of BouncingScrollPhysics, direct ClampingScrollPhysics, or ad-hoc ScrollBehavior overrides.',
    severity: DiagnosticSeverity.ERROR,
  );

  static const String _canonicalScrollBehaviorPath =
      'apps/bistre_app/lib/design/controls/bistre_scrollbar.dart';

  /// Narrow pre-migration baseline allowlist.
  /// Phase 2 removes this allowlist once all scroll views inherit smooth
  /// scrolling through BistreScrollBehavior.
  static const Set<String> baselineAllowlist = <String>{
    'apps/bistre_app/lib/features/chat/feed/branch_compare_views.dart',
  };

  static const Set<String> _forbiddenPhysics = <String>{
    'BouncingScrollPhysics',
    'ClampingScrollPhysics',
  };

  ForbidNonSmoothScrollRule()
    : super(
        name: 'bistre_forbid_non_smooth_scroll',
        description: 'Forbids BouncingScrollPhysics, direct ClampingScrollPhysics overrides, and ad-hoc ScrollBehavior subclasses in apps/bistre_app/lib.',
      );

  @override
  LintCode get diagnosticCode => code;

  @override
  void registerNodeProcessors(
    RuleVisitorRegistry registry,
    RuleContext context,
  ) {
    if (!isBistreAppLib(context)) return;
    final rel = repoRelativePath(normalizedRulePath(context));
    if (rel == _canonicalScrollBehaviorPath ||
        baselineAllowlist.contains(rel)) {
      return;
    }
    final visitor = _NonSmoothScrollVisitor(this);
    registry.addInstanceCreationExpression(this, visitor);
    registry.addMethodInvocation(this, visitor);
    registry.addClassDeclaration(this, visitor);
  }

  /// Pure helper exposed for unit tests and plugin visitor.
  static bool isCallViolation(
    AstNode node, {
    Set<String>? importPrefixes,
    String? filePath,
  }) {
    if (_isExemptPath(filePath)) return false;
    final prefixes = importPrefixes ?? collectImportPrefixes(node);
    final target = extractCallTarget(node, prefixes);
    if (target == null || target.ctorName != null) return false;
    return _forbiddenPhysics.contains(target.typeName) ||
        target.typeName == 'ScrollBehavior';
  }

  /// Pure helper exposed for unit tests and plugin visitor.
  static bool isClassViolation(ClassDeclaration node, {String? filePath}) {
    if (_isExemptPath(filePath)) return false;
    final superclass = node.extendsClause?.superclass.name.lexeme;
    return superclass == 'ScrollBehavior';
  }

  static bool _isExemptPath(String? filePath) {
    if (filePath == null) return false;
    final rel = repoRelativePath(filePath.replaceAll('\\', '/'));
    return rel == _canonicalScrollBehaviorPath ||
        baselineAllowlist.contains(rel);
  }
}

class _NonSmoothScrollVisitor extends SimpleAstVisitor<void> {
  _NonSmoothScrollVisitor(this.rule);

  final AnalysisRule rule;

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    if (ForbidNonSmoothScrollRule.isCallViolation(node)) {
      rule.reportAtNode(node);
    }
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    if (ForbidNonSmoothScrollRule.isCallViolation(node)) {
      rule.reportAtNode(node);
    }
  }

  @override
  void visitClassDeclaration(ClassDeclaration node) {
    if (ForbidNonSmoothScrollRule.isClassViolation(node)) {
      rule.reportAtNode(node);
    }
  }
}
