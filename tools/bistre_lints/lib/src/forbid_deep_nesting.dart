import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/error/error.dart';
import 'package:bistre_lints/src/target_path.dart';

/// Enforces shallow control-flow nesting in `apps/bistre_app/lib/**` (see
/// `SOUL.md`, `AGENTS.md` invariant 3, and `docs/ARCHITECTURE.md`).
///
/// Tracks nested control-flow statements (`if`, `for`, `while`, `do`, `switch`,
/// `try`) per function/closure body, treating `else if` chains as flat (same
/// depth as the parent `if`) and resetting depth inside nested function
/// expressions or local function declarations.
class ForbidDeepNestingRule extends AnalysisRule {
  static const int maxDepth = 6;

  static const LintCode code = LintCode(
    'bistre_forbid_deep_nesting',
    'Control-flow nesting exceeds the maximum allowed depth of 6.',
    correctionMessage: 'Flatten control flow with early returns, guard clauses, or extract a focused helper (see SOUL.md and docs/ARCHITECTURE.md).',
    severity: DiagnosticSeverity.ERROR,
  );

  ForbidDeepNestingRule()
    : super(
        name: 'bistre_forbid_deep_nesting',
        description:
            'Forbids control-flow nesting deeper than $maxDepth levels in apps/bistre_app/lib/**.',
      );

  @override
  LintCode get diagnosticCode => code;

  @override
  void registerNodeProcessors(
    RuleVisitorRegistry registry,
    RuleContext context,
  ) {
    if (!isBistreAppLib(context)) return;
    registry.addBlockFunctionBody(this, _DeepNestingRuleVisitor(this));
  }

  /// Finds all control-flow statements nested deeper than [maxDepth] inside
  /// [body] (resetting depth at nested function/closure boundaries).
  static List<AstNode> findViolations(BlockFunctionBody body) {
    final collector = _DepthTracker();
    body.block.accept(collector);
    return collector.violations;
  }
}

class _DeepNestingRuleVisitor extends SimpleAstVisitor<void> {
  _DeepNestingRuleVisitor(this.rule);

  final AnalysisRule rule;

  @override
  void visitBlockFunctionBody(BlockFunctionBody node) {
    for (final violation in ForbidDeepNestingRule.findViolations(node)) {
      rule.reportAtNode(violation);
    }
  }
}

class _DepthTracker extends RecursiveAstVisitor<void> {
  int _depth = 0;
  final List<AstNode> violations = <AstNode>[];

  void _enter(AstNode node, void Function() visitChildren) {
    _depth++;
    if (_depth > ForbidDeepNestingRule.maxDepth) {
      violations.add(node);
    } else {
      visitChildren();
    }
    _depth--;
  }

  @override
  void visitFunctionExpression(FunctionExpression node) {
    // Nested closures/callbacks are inspected by their own BlockFunctionBody.
  }

  @override
  void visitFunctionDeclarationStatement(FunctionDeclarationStatement node) {
    // Local function declarations are inspected by their own BlockFunctionBody.
  }

  @override
  void visitIfStatement(IfStatement node) {
    // Treat `else if` chains as flat (same nesting depth as the leading `if`).
    final parent = node.parent;
    final isElseIf =
        parent is IfStatement && identical(parent.elseStatement, node);
    if (isElseIf) {
      node.expression.accept(this);
      node.thenStatement.accept(this);
      node.elseStatement?.accept(this);
      return;
    }
    _enter(node, () => node.visitChildren(this));
  }

  @override
  void visitForStatement(ForStatement node) {
    _enter(node, () => node.visitChildren(this));
  }

  @override
  void visitWhileStatement(WhileStatement node) {
    _enter(node, () => node.visitChildren(this));
  }

  @override
  void visitDoStatement(DoStatement node) {
    _enter(node, () => node.visitChildren(this));
  }

  @override
  void visitSwitchStatement(SwitchStatement node) {
    _enter(node, () => node.visitChildren(this));
  }

  @override
  void visitTryStatement(TryStatement node) {
    _enter(node, () => node.visitChildren(this));
  }
}
