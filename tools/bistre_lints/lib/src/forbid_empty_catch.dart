import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/error/error.dart';
import 'package:bistre_lints/src/target_path.dart';

/// Mechanically enforces `AGENTS.md` §5: never silence Dart errors with empty
/// `catch` / `on Type {}` clauses, silent-return catches (`null`, `false`, `[]`, `''`, `{}`),
/// or silent `.catchError(...)` callbacks.
class ForbidEmptyCatchRule extends AnalysisRule {
  static const LintCode code = LintCode(
    'bistre_forbid_empty_catch',
    'Error handler silently discards failures.',
    correctionMessage:
        'Propagate the error or log it through a named error handler.',
    severity: DiagnosticSeverity.ERROR,
  );

  ForbidEmptyCatchRule()
    : super(
        name: 'bistre_forbid_empty_catch',
        description: 'Forbids empty or silent-returning catch/on clauses and catchError callbacks.',
      );

  @override
  LintCode get diagnosticCode => code;

  @override
  void registerNodeProcessors(
    RuleVisitorRegistry registry,
    RuleContext context,
  ) {
    if (!isCatchEnforcedFile(context)) return;
    final visitor = _EmptyCatchVisitor(this);
    registry.addCatchClause(this, visitor);
    registry.addMethodInvocation(this, visitor);
  }

  static const Set<String> _broadCatchTypes = <String>{
    'Object',
    'Exception',
    'Error',
    'dynamic',
  };

  static bool _isBroadOrUntyped(CatchClause node) {
    final onType = node.exceptionType;
    if (onType == null) return true;
    final typeName = onType.toSource().replaceAll('?', '').trim();
    return _broadCatchTypes.contains(typeName);
  }

  static bool _isSilentReturnStatement(Statement stmt) {
    if (stmt is! ReturnStatement) return false;
    final expr = stmt.expression;
    return expr == null || _isSilentExpression(expr);
  }

  static bool _isSilentExpression(Expression expr) {
    if (expr is ParenthesizedExpression) {
      return _isSilentExpression(expr.expression);
    }
    if (expr is NullLiteral) return true;
    if (expr is BooleanLiteral && !expr.value) return true;
    if (expr is ListLiteral && expr.elements.isEmpty) return true;
    if (expr is SimpleStringLiteral && expr.value.isEmpty) return true;
    if (expr is SetOrMapLiteral && expr.elements.isEmpty) return true;
    return false;
  }

  /// Pure helper for unit tests and visitor:
  /// - Empty untyped `catch` or broad `on Object/Exception/Error/dynamic` is always forbidden.
  /// - Untyped or broad `catch (_) { return null/false/[]/''/{}; }` / `{ return; }` is always forbidden.
  /// - Empty narrow `on SpecificType {}` is forbidden unless it carries an explicit reason comment.
  static bool isEmptyCatch(CatchClause node) {
    final stmts = node.body.statements;
    final broad = _isBroadOrUntyped(node);
    if (stmts.isEmpty) {
      if (broad) return true;
      return node.body.rightBracket.precedingComments == null;
    }
    if (broad && stmts.length == 1 && _isSilentReturnStatement(stmts.first)) {
      return true;
    }
    return false;
  }

  /// Pure helper for unit tests and visitor: true when `.catchError(...)` passes an empty block,
  /// a `{ return null; }` / `{ return; }` block, or an expression-bodied `(_) => null` / `(_) => {}`.
  static bool isEmptyCatchErrorCall(MethodInvocation node) {
    if (node.methodName.name != 'catchError') return false;
    if (node.argumentList.arguments.isEmpty) return false;
    final first = node.argumentList.arguments.first;
    if (first is! FunctionExpression) return false;
    final body = first.body;
    if (body is BlockFunctionBody) {
      final stmts = body.block.statements;
      return stmts.isEmpty ||
          (stmts.length == 1 && _isSilentReturnStatement(stmts.first));
    }
    if (body is ExpressionFunctionBody) {
      return _isSilentExpression(body.expression);
    }
    return false;
  }
}

class _EmptyCatchVisitor extends SimpleAstVisitor<void> {
  _EmptyCatchVisitor(this.rule);

  final AnalysisRule rule;

  @override
  void visitCatchClause(CatchClause node) {
    if (ForbidEmptyCatchRule.isEmptyCatch(node)) {
      rule.reportAtNode(node);
    }
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    if (ForbidEmptyCatchRule.isEmptyCatchErrorCall(node)) {
      rule.reportAtNode(node);
    }
  }
}
