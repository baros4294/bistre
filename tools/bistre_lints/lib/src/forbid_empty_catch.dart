import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/error/error.dart';
import 'package:bistre_lints/src/target_path.dart';

/// Mechanically enforces `AGENTS.md` §3: never silence Dart errors with empty
/// `catch` / `on Type {}` clauses or empty `.catchError((...) {})` handlers.
class ForbidEmptyCatchRule extends AnalysisRule {
  static const LintCode code = LintCode(
    'bistre_forbid_empty_catch',
    'Empty error handler silently discards failures.',
    correctionMessage:
        'Propagate the error or log it through a named error handler.',
    severity: DiagnosticSeverity.ERROR,
  );

  ForbidEmptyCatchRule()
    : super(
        name: 'bistre_forbid_empty_catch',
        description:
            'Forbids empty catch / on clauses and empty catchError callbacks.',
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

  /// Pure helper for unit tests and visitor:
  /// - Any empty untyped `catch` or broad `on Object/Exception/Error/dynamic` is always forbidden.
  /// - An empty narrow `on SpecificType {}` is forbidden unless it carries an explicit reason comment.
  static bool isEmptyCatch(CatchClause node) {
    if (node.body.statements.isNotEmpty) return false;
    final onType = node.exceptionType;
    if (onType == null) return true;
    final typeName = onType.toSource().replaceAll('?', '').trim();
    if (_broadCatchTypes.contains(typeName)) return true;
    return node.body.rightBracket.precedingComments == null;
  }

  /// Pure helper for unit tests and visitor: true when `.catchError(...)` passes an empty block.
  static bool isEmptyCatchErrorCall(MethodInvocation node) {
    if (node.methodName.name != 'catchError') return false;
    if (node.argumentList.arguments.isEmpty) return false;
    final first = node.argumentList.arguments.first;
    if (first is! FunctionExpression) return false;
    final body = first.body;
    return body is BlockFunctionBody && body.block.statements.isEmpty;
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
