import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/error/error.dart';
import 'package:bistre_lints/src/target_path.dart';

/// Mechanically enforces design.md Section 2 / ADR-0011:
/// All UI colors must derive from WCAG-verified `BistreThemeData` tokens in `bistre_theme.dart`.
class ForbidRawColorsRule extends AnalysisRule {
  static const LintCode code = LintCode(
    'bistre_forbid_raw_colors',
    'Raw Color/HSLColor/HSVColor literal is forbidden outside bistre_theme.dart.',
    correctionMessage: 'Use semantic Sepia Book tokens from BistreTheme.of(context) (design.md).',
    severity: DiagnosticSeverity.ERROR,
  );

  static const Set<String> forbiddenColorTypes = <String>{
    'Color',
    'HSLColor',
    'HSVColor',
  };

  ForbidRawColorsRule()
    : super(
        name: 'bistre_forbid_raw_colors',
        description: 'Forbids raw Color/HSLColor/HSVColor construction outside lib/design/bistre_theme.dart.',
      );

  @override
  LintCode get diagnosticCode => code;

  @override
  void registerNodeProcessors(
    RuleVisitorRegistry registry,
    RuleContext context,
  ) {
    if (!isBistreAppLib(context) || isThemeFile(context)) return;
    final visitor = _RawColorVisitor(this);
    registry.addInstanceCreationExpression(this, visitor);
    registry.addMethodInvocation(this, visitor);
  }

  /// Pure helper exposed for unit tests.
  static bool isRawColorCall(String typeName) =>
      forbiddenColorTypes.contains(typeName);
}

class _RawColorVisitor extends SimpleAstVisitor<void> {
  _RawColorVisitor(this.rule);

  final AnalysisRule rule;

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    if (ForbidRawColorsRule.isRawColorCall(
      node.constructorName.type.name.lexeme,
    )) {
      rule.reportAtNode(node);
    }
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    final target = node.target;
    if (target == null &&
        ForbidRawColorsRule.isRawColorCall(node.methodName.name)) {
      rule.reportAtNode(node);
      return;
    }
    if (target is SimpleIdentifier &&
        ForbidRawColorsRule.isRawColorCall(target.name)) {
      rule.reportAtNode(node);
    }
  }
}
