import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/error/error.dart';
import 'package:bistre_lints/src/target_path.dart';

/// Mechanically enforces design.md Section 7 / AGENTS.md Section 8:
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
    // `Positioned(left:/right:)` and `Border(left:/right:)` pin physical sides.
    if ((typeName == 'Positioned' || typeName == 'Border') &&
        constructorName == null) {
      return hasNamed(const <String>{'left', 'right'});
    }
    // `BorderRadius.only(topLeft:/topRight:/bottomLeft:/bottomRight:)` pins physical corners.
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
      // `start`/`end` follow the text direction; `left`/`right` do not.
      return memberName == 'left' || memberName == 'right';
    }
    return targetName == 'Alignment' &&
        forbiddenAlignmentConstants.contains(memberName);
  }
}

class _DirectionalGeometryVisitor extends SimpleAstVisitor<void> {
  _DirectionalGeometryVisitor(this.rule);

  final AnalysisRule rule;

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    final typeName = node.constructorName.type.name.lexeme;
    final ctorName = node.constructorName.name?.name;
    if (ForbidNonDirectionalGeometryRule.isForbiddenEdgeInsetsCall(
      typeName,
      ctorName,
      node.argumentList,
    )) {
      rule.reportAtNode(node);
    }
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    final target = node.target;
    // `Positioned(left: ...)` parses as a method call when the type is not resolved yet.
    final forbidden = target == null
        ? ForbidNonDirectionalGeometryRule.isForbiddenEdgeInsetsCall(
            node.methodName.name,
            null,
            node.argumentList,
          )
        : target is SimpleIdentifier &&
              ForbidNonDirectionalGeometryRule.isForbiddenEdgeInsetsCall(
                target.name,
                node.methodName.name,
                node.argumentList,
              );
    if (forbidden) {
      rule.reportAtNode(node);
    }
  }

  @override
  void visitPrefixedIdentifier(PrefixedIdentifier node) {
    if (ForbidNonDirectionalGeometryRule.isForbiddenAlignmentMember(
      node.prefix.name,
      node.identifier.name,
    )) {
      rule.reportAtNode(node);
    }
  }

  @override
  void visitPropertyAccess(PropertyAccess node) {
    final target = node.target;
    if (target is SimpleIdentifier &&
        ForbidNonDirectionalGeometryRule.isForbiddenAlignmentMember(
          target.name,
          node.propertyName.name,
        )) {
      rule.reportAtNode(node);
    }
  }
}
