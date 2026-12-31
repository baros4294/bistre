import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:bistre_lints/src/lint_rule.dart';
import 'package:bistre_lints/src/notifier_decls.dart';

/// Requires a `_disposed` or `mounted` guard after `await` before assigning
/// `<notifier>.value = ...` on a `ValueNotifier`, preventing post-dispose throws.
abstract final class RequireMountedBeforeNotifierWriteRule {
  static const BistreLintCode code = BistreLintCode(
    'bistre_require_mounted_before_notifier_write',
    'Unguarded ValueNotifier write after await: assigning .value without a mounted or !_disposed check can throw after widget or controller disposal.',
    correctionMessage: 'Check `if (_disposed) return;` or `if (!mounted) return;` after `await` before assigning `.value =` (see docs/ARCHITECTURE.md).',
  );

  /// Pure helper returning all unguarded `.value =` assignments after `await` in an async block.
  ///
  /// When [knownNotifierNames] is omitted (for example in single-file unit tests),
  /// collects syntactic `ValueNotifier` declarations from the enclosing [CompilationUnit].
  static List<AssignmentExpression> findViolations(
    BlockFunctionBody body, {
    Set<String>? knownNotifierNames,
  }) {
    if (!body.isAsynchronous) return const <AssignmentExpression>[];
    final parent = body.parent;
    // Static methods write to process-lifetime static ValueNotifiers with no dispose lifecycle.
    if (parent is MethodDeclaration && parent.isStatic) {
      return const <AssignmentExpression>[];
    }
    final notifiers = knownNotifierNames ?? _collectEnclosingNotifiers(body);
    final tracker = _AsyncBlockTracker(notifiers);
    tracker.scanStatements(body.block.statements, afterAwait: false);
    return tracker.violations;
  }

  static Set<String> _collectEnclosingNotifiers(AstNode node) {
    AstNode? cur = node;
    while (cur != null && cur is! CompilationUnit) {
      cur = cur.parent;
    }
    if (cur is! CompilationUnit) return const <String>{};
    final summary = extractNotifierDeclSummary(cur);
    final table = NotifierDeclTable.fromSummaries(<NotifierDeclSummary>[
      summary,
    ]);
    return <String>{
      ...table.publicNotifierNames,
      ...collectUnitNotifierNames(cur, notifierTypes: table.notifierTypes),
    };
  }

  static bool _isNotifierValueWrite(
    AssignmentExpression node,
    Set<String> knownNotifierNames,
  ) {
    final lhs = node.leftHandSide;
    String? targetName;
    String? propName;
    if (lhs is PrefixedIdentifier) {
      targetName = lhs.prefix.name;
      propName = lhs.identifier.name;
    } else if (lhs is PropertyAccess) {
      propName = lhs.propertyName.name;
      var t = lhs.target;
      while (t is ParenthesizedExpression || t is PostfixExpression) {
        if (t is ParenthesizedExpression) {
          t = t.expression;
        } else if (t is PostfixExpression && t.operator.lexeme == '!') {
          t = t.operand;
        } else {
          break;
        }
      }
      if (t is SimpleIdentifier) {
        targetName = t.name;
      } else if (t is PropertyAccess) {
        targetName = t.propertyName.name;
      } else if (t is PrefixedIdentifier) {
        targetName = t.identifier.name;
      }
    }
    if (propName != 'value' || targetName == null) return false;
    final lower = targetName.toLowerCase();
    if (lower.contains('notifier') || lower.contains('valuenotifier')) {
      return true;
    }
    return knownNotifierNames.contains(targetName);
  }

  static bool _containsAwait(AstNode node) {
    final finder = _AwaitFinder();
    node.accept(finder);
    return finder.found;
  }

  static _LifecycleGuardKind? _classifyLifecycleGuard(Expression cond) {
    var expr = cond;
    while (expr is ParenthesizedExpression) {
      expr = expr.expression;
    }
    if (expr is PrefixExpression && expr.operator.lexeme == '!') {
      return switch (_classifyLifecycleGuard(expr.operand)) {
        _LifecycleGuardKind.exitsWhenDead => _LifecycleGuardKind.aliveInThen,
        _LifecycleGuardKind.aliveInThen => _LifecycleGuardKind.exitsWhenDead,
        null => null,
      };
    }
    if (expr is BinaryExpression) {
      final op = expr.operator.lexeme;
      if (op == '||') {
        final left = _classifyLifecycleGuard(expr.leftOperand);
        final right = _classifyLifecycleGuard(expr.rightOperand);
        if (left == _LifecycleGuardKind.exitsWhenDead ||
            right == _LifecycleGuardKind.exitsWhenDead) {
          return _LifecycleGuardKind.exitsWhenDead;
        }
        return null;
      }
      if (op == '&&') {
        final left = _classifyLifecycleGuard(expr.leftOperand);
        final right = _classifyLifecycleGuard(expr.rightOperand);
        if (left == _LifecycleGuardKind.aliveInThen ||
            right == _LifecycleGuardKind.aliveInThen) {
          return _LifecycleGuardKind.aliveInThen;
        }
        return null;
      }
      if (op == '==' || op == '!=') {
        return _classifyBoolEquality(expr.leftOperand, expr.rightOperand, op);
      }
      return null;
    }
    return _classifyLifecycleLeaf(expr);
  }

  static _LifecycleGuardKind? _classifyBoolEquality(
    Expression left,
    Expression right,
    String op,
  ) {
    Expression? target;
    bool? expected;
    if (right is BooleanLiteral) {
      target = left;
      expected = right.value;
    } else if (left is BooleanLiteral) {
      target = right;
      expected = left.value;
    }
    if (target == null || expected == null) return null;
    final leaf = _classifyLifecycleLeaf(target);
    if (leaf == null) return null;
    final matchesTrue = op == '==' ? expected : !expected;
    if (matchesTrue) return leaf;
    return leaf == _LifecycleGuardKind.aliveInThen
        ? _LifecycleGuardKind.exitsWhenDead
        : _LifecycleGuardKind.aliveInThen;
  }

  static _LifecycleGuardKind? _classifyLifecycleLeaf(Expression expr) {
    String? ident;
    if (expr is SimpleIdentifier) {
      ident = expr.name;
    } else if (expr is PrefixedIdentifier) {
      ident = expr.identifier.name;
    } else if (expr is PropertyAccess) {
      ident = expr.propertyName.name;
    }
    if (ident == null) return null;
    if (ident == 'mounted') return _LifecycleGuardKind.aliveInThen;
    if (ident == '_disposed' || ident == 'disposed' || ident == 'isDisposed') {
      return _LifecycleGuardKind.exitsWhenDead;
    }
    return null;
  }

  static bool _alwaysExits(Statement stmt) {
    if (stmt is ReturnStatement || stmt is ThrowExpression) return true;
    if (stmt is ExpressionStatement && stmt.expression is ThrowExpression) {
      return true;
    }
    if (stmt is Block) {
      return stmt.statements.any(_alwaysExits);
    }
    return false;
  }
}

enum _LifecycleGuardKind { exitsWhenDead, aliveInThen }

class _AsyncBlockTracker {
  _AsyncBlockTracker(this.knownNotifierNames);

  final Set<String> knownNotifierNames;
  final List<AssignmentExpression> violations = <AssignmentExpression>[];

  bool scanStatements(List<Statement> stmts, {required bool afterAwait}) {
    var seenAwait = afterAwait;
    for (final stmt in stmts) {
      if (stmt is IfStatement) {
        final guardKind =
            RequireMountedBeforeNotifierWriteRule._classifyLifecycleGuard(
              stmt.expression,
            );
        if (guardKind == _LifecycleGuardKind.exitsWhenDead &&
            RequireMountedBeforeNotifierWriteRule._alwaysExits(
              stmt.thenStatement,
            )) {
          // `if (_disposed) return;` or `if (!mounted) return;` clears the await hazard.
          _scanNested(stmt.thenStatement, afterAwait: seenAwait);
          if (stmt.elseStatement != null) {
            _scanNested(stmt.elseStatement!, afterAwait: false);
          }
          seenAwait =
              stmt.elseStatement != null &&
              RequireMountedBeforeNotifierWriteRule._containsAwait(
                stmt.elseStatement!,
              );
          continue;
        }
        if (guardKind == _LifecycleGuardKind.aliveInThen) {
          // `if (mounted) { notifier.value = ...; }`: safe inside thenStatement until another await.
          _scanNested(stmt.thenStatement, afterAwait: false);
          if (stmt.elseStatement != null) {
            _scanNested(stmt.elseStatement!, afterAwait: seenAwait);
          }
          if (RequireMountedBeforeNotifierWriteRule._containsAwait(stmt)) {
            seenAwait = true;
          }
          continue;
        }
        if (guardKind == _LifecycleGuardKind.exitsWhenDead) {
          // `if (!mounted) { ... } else { notifier.value = ...; }`: alive only in elseStatement.
          _scanNested(stmt.thenStatement, afterAwait: seenAwait);
          if (stmt.elseStatement != null) {
            _scanNested(stmt.elseStatement!, afterAwait: false);
          }
          if (RequireMountedBeforeNotifierWriteRule._containsAwait(stmt)) {
            seenAwait = true;
          }
          continue;
        }
        _scanNested(stmt.thenStatement, afterAwait: seenAwait);
        if (stmt.elseStatement != null) {
          _scanNested(stmt.elseStatement!, afterAwait: seenAwait);
        }
        if (RequireMountedBeforeNotifierWriteRule._containsAwait(stmt)) {
          seenAwait = true;
        }
        continue;
      }

      if (stmt is TryStatement) {
        final afterTry = scanStatements(
          stmt.body.statements,
          afterAwait: seenAwait,
        );
        for (final clause in stmt.catchClauses) {
          scanStatements(clause.body.statements, afterAwait: afterTry);
        }
        if (stmt.finallyBlock != null) {
          scanStatements(stmt.finallyBlock!.statements, afterAwait: afterTry);
        }
        seenAwait =
            afterTry ||
            RequireMountedBeforeNotifierWriteRule._containsAwait(stmt);
        continue;
      }

      if (stmt is Block) {
        seenAwait = scanStatements(stmt.statements, afterAwait: seenAwait);
        continue;
      }

      // Check assignments in this statement (only flag if seenAwait is already true).
      final assignFinder = _AssignmentFinder();
      stmt.accept(assignFinder);
      if (seenAwait) {
        for (final assign in assignFinder.assignments) {
          if (RequireMountedBeforeNotifierWriteRule._isNotifierValueWrite(
            assign,
            knownNotifierNames,
          )) {
            violations.add(assign);
          }
        }
      }
      if (RequireMountedBeforeNotifierWriteRule._containsAwait(stmt)) {
        seenAwait = true;
      }
    }
    return seenAwait;
  }

  void _scanNested(Statement stmt, {required bool afterAwait}) {
    if (stmt is Block) {
      scanStatements(stmt.statements, afterAwait: afterAwait);
    } else {
      scanStatements(<Statement>[stmt], afterAwait: afterAwait);
    }
  }
}

class _AwaitFinder extends RecursiveAstVisitor<void> {
  bool found = false;

  @override
  void visitFunctionExpression(FunctionExpression node) {
    // Do not descend into nested closures.
  }

  @override
  void visitAwaitExpression(AwaitExpression node) {
    found = true;
  }
}

class _AssignmentFinder extends RecursiveAstVisitor<void> {
  final List<AssignmentExpression> assignments = <AssignmentExpression>[];

  @override
  void visitFunctionExpression(FunctionExpression node) {
    // Do not descend into nested closures.
  }

  @override
  void visitAssignmentExpression(AssignmentExpression node) {
    assignments.add(node);
    super.visitAssignmentExpression(node);
  }
}
