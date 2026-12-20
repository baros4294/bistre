import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/error/error.dart';
import 'package:bistre_lints/src/ast_helpers.dart';
import 'package:bistre_lints/src/target_path.dart';

/// Mechanically enforces DESIGN.md Section 7 / AGENTS.md Section 8:
/// All directional geometry must use RTL-safe `EdgeInsetsDirectional`, `AlignmentDirectional`,
/// `PositionedDirectional`, `BorderDirectional`, `BorderRadiusDirectional`, and `TextAlign.start`/`end`.
class ForbidNonDirectionalGeometryRule extends AnalysisRule {
  static const LintCode code = LintCode(
    'bistre_forbid_non_directional_geometry',
    'Non-directional EdgeInsets/Alignment/Border/BorderRadius breaks RTL locales (Arabic).',
    correctionMessage: 'Use directional variants (start/end) instead of physical left/right geometry.',
    severity: DiagnosticSeverity.ERROR,
  );

  static const Set<String> forbiddenAlignmentConstants = <String>{
    'topLeft',
    'topRight',
    'centerLeft',
    'centerRight',
    'bottomLeft',
    'bottomRight',
  };

  ForbidNonDirectionalGeometryRule()
    : super(
        name: 'bistre_forbid_non_directional_geometry',
        description:
            'Forbids physical left/right geometry in apps/bistre_app/lib.',
      );

  @override
  LintCode get diagnosticCode => code;

  @override
  void registerNodeProcessors(
    RuleVisitorRegistry registry,
    RuleContext context,
  ) {
    if (!isBistreAppLib(context)) return;
    final visitor = _DirectionalGeometryVisitor(this);
    registry.addInstanceCreationExpression(this, visitor);
    registry.addMethodInvocation(this, visitor);
    registry.addPrefixedIdentifier(this, visitor);
    registry.addPropertyAccess(this, visitor);
  }

  /// Pure helper for checking physical geometry calls in both plugin and unit tests.
  static bool isForbiddenEdgeInsetsCall(
    String typeName,
    String? constructorName,
    ArgumentList args,
  ) {
    bool hasNamed(Set<String> names) => args.arguments.any(
      (arg) => arg is NamedArgument && names.contains(arg.name.lexeme),
    );
    if ((typeName == 'Positioned' || typeName == 'Border') &&
        constructorName == null) {
      return hasNamed(const <String>{'left', 'right'});
    }
    if (typeName == 'BorderRadius' && constructorName == 'only') {
      return hasNamed(const <String>{
        'topLeft',
        'topRight',
        'bottomLeft',
        'bottomRight',
      });
    }
    if (typeName != 'EdgeInsets') return false;
    if (constructorName == 'fromLTRB') return true;
    if (constructorName == 'only') {
      return hasNamed(const <String>{'left', 'right'});
    }
    return false;
  }

  /// Pure helper for checking `Alignment.<constant>` / `TextAlign.<left|right>`.
  static bool isForbiddenAlignmentMember(String targetName, String memberName) {
    if (targetName == 'TextAlign') {
      return memberName == 'left' || memberName == 'right';
    }
    return targetName == 'Alignment' &&
        forbiddenAlignmentConstants.contains(memberName);
  }
}

class _DirectionalGeometryVisitor extends SimpleAstVisitor<void> {
  _DirectionalGeometryVisitor(this.rule);

  final AnalysisRule rule;

  void _checkCall(AstNode node, ArgumentList args) {
    final target = extractCallTarget(node, collectImportPrefixes(node));
    if (target != null &&
        ForbidNonDirectionalGeometryRule.isForbiddenEdgeInsetsCall(
          target.typeName,
          target.ctorName,
          args,
        )) {
      rule.reportAtNode(node);
    }
  }

  void _checkMember(AstNode node) {
    final member = extractMemberAccess(node, collectImportPrefixes(node));
    if (member != null &&
        ForbidNonDirectionalGeometryRule.isForbiddenAlignmentMember(
          member.typeName,
          member.memberName,
        )) {
      rule.reportAtNode(node);
    }
  }

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) =>
      _checkCall(node, node.argumentList);

  @override
  void visitMethodInvocation(MethodInvocation node) =>
      _checkCall(node, node.argumentList);

  @override
  void visitPrefixedIdentifier(PrefixedIdentifier node) => _checkMember(node);

  @override
  void visitPropertyAccess(PropertyAccess node) => _checkMember(node);
}
