import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/token.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/error/error.dart';
import 'package:bistre_lints/src/target_path.dart';

/// Mechanically enforces canonical `BistreRadius.*` and `BistreBreakpoints.*` tokens
/// outside `lib/design/` and `desktop_window_bounds.dart`.
class ForbidRawRadiiAndBreakpointsRule extends AnalysisRule {
  static const LintCode code = LintCode(
    'bistre_forbid_raw_radii_and_breakpoints',
    'Raw BorderRadius.circular(N) or numeric width breakpoint literal is forbidden outside design/.',
    correctionMessage: 'Use BistreRadius.* for radii and isPhoneWidth(context) / BistreBreakpoints.* for breakpoints.',
    severity: DiagnosticSeverity.ERROR,
  );

  ForbidRawRadiiAndBreakpointsRule()
    : super(
        name: 'bistre_forbid_raw_radii_and_breakpoints',
        description: 'Forbids raw BorderRadius.circular(literal) and raw width breakpoint literals outside lib/design/.',
      );

  @override
  LintCode get diagnosticCode => code;

  @override
  void registerNodeProcessors(
    RuleVisitorRegistry registry,
    RuleContext context,
  ) {
    if (!isBistreAppLib(context) ||
        isBistreDesignLib(context) ||
        isWindowBoundsFile(context)) {
      return;
    }
    final visitor = _RadiiBreakpointVisitor(this);
    registry.addInstanceCreationExpression(this, visitor);
    registry.addMethodInvocation(this, visitor);
    registry.addBinaryExpression(this, visitor);
  }
}

class _RadiiBreakpointVisitor extends SimpleAstVisitor<void> {
  _RadiiBreakpointVisitor(this.rule);

  final AnalysisRule rule;

  static bool _isNumericLiteral(Object? expr) =>
      expr is IntegerLiteral || expr is DoubleLiteral;

  static bool _isBreakpointWidthExpr(Expression expr) {
    final src = expr.toSource();
    return src.endsWith('.width') || src.endsWith('.maxWidth');
  }

  static bool _isNonTrivialBreakpointLiteral(Expression expr) {
    if (expr is IntegerLiteral) return (expr.value ?? 0) >= 200;
    if (expr is DoubleLiteral) return expr.value >= 200.0;
    return false;
  }

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    if (node.constructorName.type.name.lexeme == 'BorderRadius' &&
        node.constructorName.name?.name == 'circular') {
      final args = node.argumentList.arguments;
      if (args.length == 1 && _isNumericLiteral(args.first)) {
        rule.reportAtNode(node);
      }
    }
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    final target = node.target;
    if (target is SimpleIdentifier &&
        target.name == 'BorderRadius' &&
        node.methodName.name == 'circular') {
      final args = node.argumentList.arguments;
      if (args.length == 1 && _isNumericLiteral(args.first)) {
        rule.reportAtNode(node);
      }
    }
  }

  @override
  void visitBinaryExpression(BinaryExpression node) {
    final op = node.operator.type;
    if (op != TokenType.LT &&
        op != TokenType.LT_EQ &&
        op != TokenType.GT &&
        op != TokenType.GT_EQ) {
      return;
    }
    if ((_isBreakpointWidthExpr(node.leftOperand) &&
            _isNonTrivialBreakpointLiteral(node.rightOperand)) ||
        (_isBreakpointWidthExpr(node.rightOperand) &&
            _isNonTrivialBreakpointLiteral(node.leftOperand))) {
      rule.reportAtNode(node);
    }
  }
}
