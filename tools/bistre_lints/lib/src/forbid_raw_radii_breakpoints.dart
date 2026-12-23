import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/token.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/error/error.dart';
import 'package:bistre_lints/src/ast_helpers.dart';
import 'package:bistre_lints/src/target_path.dart';

/// Mechanically enforces canonical `BistreRadius.*` and `BistreBreakpoints.*` tokens
/// across `apps/bistre_app/lib/` (exempting only `bistre_theme_metrics.dart` and
/// `desktop_window_bounds.dart`).
/// Catches `BorderRadius.circular(N)`, `BorderRadiusDirectional.circular(N)`,
/// `BorderRadius.all(Radius.circular(N))`, `BorderRadiusDirectional.all(Radius.circular(N))`,
/// raw numeric `borderRadius: N` arguments, import-prefixed equivalents (`w.BorderRadius...`),
/// and raw numeric width breakpoints.
class ForbidRawRadiiAndBreakpointsRule extends AnalysisRule {
  static const LintCode code = LintCode(
    'bistre_forbid_raw_radii_and_breakpoints',
    'Raw BorderRadius/BorderRadiusDirectional literal, numeric borderRadius argument, or numeric width breakpoint is forbidden.',
    correctionMessage: 'Use BistreRadius.* for radii and isPhoneWidth(context) / BistreBreakpoints.* for breakpoints.',
    severity: DiagnosticSeverity.ERROR,
  );

  ForbidRawRadiiAndBreakpointsRule()
    : super(
        name: 'bistre_forbid_raw_radii_and_breakpoints',
        description: 'Forbids raw BorderRadius/BorderRadiusDirectional literals, numeric borderRadius arguments, and raw width breakpoint literals.',
      );

  /// Pure path check used by both the analyzer rule and unit tests.
  static bool isTargetPath(String normalizedPath) =>
      normalizedPath.contains('/apps/bistre_app/lib/') &&
      !isGeneratedDartPath(normalizedPath) &&
      !isThemeMetricsPath(normalizedPath) &&
      !normalizedPath.endsWith('/lib/platform/desktop_window_bounds.dart');

  @override
  LintCode get diagnosticCode => code;

  @override
  void registerNodeProcessors(
    RuleVisitorRegistry registry,
    RuleContext context,
  ) {
    if (!isBistreAppLib(context) ||
        isThemeMetricsFile(context) ||
        isWindowBoundsFile(context)) {
      return;
    }
    final visitor = _RadiiBreakpointVisitor(this, context);
    registry.addInstanceCreationExpression(this, visitor);
    registry.addMethodInvocation(this, visitor);
    registry.addBinaryExpression(this, visitor);
  }

  static bool _isNumericLiteral(Object? expr) =>
      expr is IntegerLiteral || expr is DoubleLiteral;

  static bool _isRawRadiusCall(Expression expr, Set<String> prefixes) {
    final target = extractCallTarget(expr, prefixes);
    if (target == null || target.typeName != 'Radius') return false;
    final args = expr is InstanceCreationExpression
        ? expr.argumentList.arguments
        : expr is MethodInvocation
        ? expr.argumentList.arguments
        : null;
    if (args == null || args.isEmpty) return false;
    if (target.ctorName == 'circular') {
      return args.length == 1 && _isNumericLiteral(args.first);
    }
    if (target.ctorName == 'elliptical') {
      return args.any(_isNumericLiteral);
    }
    return false;
  }

  /// Pure helper for checking raw `BorderRadius` / `BorderRadiusDirectional` calls.
  static bool isRawRadiusViolation(
    AstNode node,
    ArgumentList args, {
    Set<String>? importPrefixes,
  }) {
    final prefixes = importPrefixes ?? collectImportPrefixes(node);
    final target = extractCallTarget(node, prefixes);
    if (target == null) return false;
    if (target.typeName != 'BorderRadius' &&
        target.typeName != 'BorderRadiusDirectional') {
      return false;
    }
    if (target.ctorName == 'circular') {
      return args.arguments.length == 1 &&
          _isNumericLiteral(args.arguments.first);
    }
    if (target.ctorName == 'all') {
      return args.arguments.length == 1 &&
          args.arguments.first is Expression &&
          _isRawRadiusCall(args.arguments.first as Expression, prefixes);
    }
    return false;
  }

  /// Pure helper for finding raw numeric `borderRadius: N` named arguments.
  static List<NamedArgument> findRawBorderRadiusArgs(ArgumentList args) {
    final hits = <NamedArgument>[];
    for (final arg in args.arguments) {
      if (arg is NamedArgument &&
          arg.name.lexeme == 'borderRadius' &&
          _isNumericLiteral(arg.argumentExpression)) {
        hits.add(arg);
      }
    }
    return hits;
  }

  /// Pure helper for checking raw width breakpoint comparisons (`size.width < 600`).
  static bool isRawBreakpointViolation(BinaryExpression node) {
    final op = node.operator.type;
    if (op != TokenType.LT &&
        op != TokenType.LT_EQ &&
        op != TokenType.GT &&
        op != TokenType.GT_EQ) {
      return false;
    }
    return (_isBreakpointWidthExpr(node.leftOperand) &&
            _isNonTrivialBreakpointLiteral(node.rightOperand)) ||
        (_isBreakpointWidthExpr(node.rightOperand) &&
            _isNonTrivialBreakpointLiteral(node.leftOperand));
  }

  static bool _isBreakpointWidthExpr(Expression expr) {
    final src = expr.toSource();
    return src.endsWith('.width') || src.endsWith('.maxWidth');
  }

  static bool _isNonTrivialBreakpointLiteral(Expression expr) {
    if (expr is IntegerLiteral) return (expr.value ?? 0) >= 200;
    if (expr is DoubleLiteral) return expr.value >= 200.0;
    return false;
  }
}

class _RadiiBreakpointVisitor extends SimpleAstVisitor<void> {
  _RadiiBreakpointVisitor(this.rule, this.context);

  final AnalysisRule rule;
  final RuleContext context;

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    if (ForbidRawRadiiAndBreakpointsRule.isRawRadiusViolation(
      node,
      node.argumentList,
    )) {
      rule.reportAtNode(node);
    }
    for (final arg in ForbidRawRadiiAndBreakpointsRule.findRawBorderRadiusArgs(
      node.argumentList,
    )) {
      rule.reportAtNode(arg);
    }
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    if (ForbidRawRadiiAndBreakpointsRule.isRawRadiusViolation(
      node,
      node.argumentList,
    )) {
      rule.reportAtNode(node);
    }
    for (final arg in ForbidRawRadiiAndBreakpointsRule.findRawBorderRadiusArgs(
      node.argumentList,
    )) {
      rule.reportAtNode(arg);
    }
  }

  @override
  void visitBinaryExpression(BinaryExpression node) {
    if (ForbidRawRadiiAndBreakpointsRule.isRawBreakpointViolation(node)) {
      rule.reportAtNode(node);
    }
  }
}
