import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/error/error.dart';
import 'package:bistre_lints/src/target_path.dart';

/// Requires a `_disposed` or `mounted` guard after `await` before assigning
/// `<notifier>.value = ...` on a `ValueNotifier`, preventing post-dispose throws.
class RequireMountedBeforeNotifierWriteRule extends AnalysisRule {
  static const LintCode code = LintCode(
    'bistre_require_mounted_before_notifier_write',
    'ValueNotifier.value assignment after await requires a `_disposed` or `mounted` guard.',
    correctionMessage: 'Check `if (_disposed) return;` or `if (!mounted) return;` after `await` before writing `.value =`.',
    severity: DiagnosticSeverity.ERROR,
  );

  /// Temporary shrinking pre-2B baseline for legacy unguarded ValueNotifier writes in FolioController parts.
  static const Set<String> _pre2bNotifierWriteAllowlist = <String>{
    'apps/bistre_app/lib/features/shell/controller/folio_controller_boot.dart',
    'apps/bistre_app/lib/features/shell/controller/folio_controller_catalog.dart',
    'apps/bistre_app/lib/features/shell/controller/folio_controller_media.dart',
    'apps/bistre_app/lib/features/shell/controller/folio_controller_threads.dart',
  };

  RequireMountedBeforeNotifierWriteRule()
    : super(
        name: 'bistre_require_mounted_before_notifier_write',
        description: 'Requires a _disposed or mounted guard after await before assigning ValueNotifier.value =.',
      );

  @override
  LintCode get diagnosticCode => code;

  @override
  void registerNodeProcessors(
    RuleVisitorRegistry registry,
    RuleContext context,
  ) {
    if (!isBistreAppLib(context)) return;
    registry.addBlockFunctionBody(
      this,
      _AsyncNotifierWriteVisitor(this, context),
    );
  }

  /// Pure helper returning all unguarded `.value =` assignments after `await` in an async block.
  static List<AssignmentExpression> findViolations(BlockFunctionBody body) {
    if (!body.isAsynchronous) return const <AssignmentExpression>[];
    final parent = body.parent;
    // Static methods write to process-lifetime static ValueNotifiers with no dispose lifecycle.
    if (parent is MethodDeclaration && parent.isStatic) {
      return const <AssignmentExpression>[];
    }
    final tracker = _AsyncBlockTracker();
    tracker.scanStatements(body.block.statements, afterAwait: false);
    return tracker.violations;
  }

  static bool _isNotifierValueWrite(AssignmentExpression node) {
    final lhs = node.leftHandSide;
    String? targetName;
    String? propName;
    if (lhs is PrefixedIdentifier) {
      targetName = lhs.prefix.name;
      propName = lhs.identifier.name;
    } else if (lhs is PropertyAccess) {
      propName = lhs.propertyName.name;
      final t = lhs.target;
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
    // Check resolved static type when available.
    if (lhs is PrefixedIdentifier) {
      final staticType = lhs.prefix.staticType?.getDisplayString();
      if (staticType != null && staticType.startsWith('ValueNotifier')) {
        return true;
      }
    } else if (lhs is PropertyAccess) {
      final staticType = lhs.target?.staticType?.getDisplayString();
      if (staticType != null && staticType.startsWith('ValueNotifier')) {
        return true;
      }
    }
    return false;
  }

  static bool _containsAwait(AstNode node) {
    final finder = _AwaitFinder();
    node.accept(finder);
    return finder.found;
  }

  static bool _isDisposeOrMountedCondition(Expression cond) {
    final src = cond.toSource();
    return RegExp(r'\b(_disposed|disposed|mounted)\b').hasMatch(src);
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

class _AsyncBlockTracker {
  final List<AssignmentExpression> violations = <AssignmentExpression>[];

  bool scanStatements(List<Statement> stmts, {required bool afterAwait}) {
    var seenAwait = afterAwait;
    for (final stmt in stmts) {
      if (stmt is IfStatement) {
        final guardsLifecycle =
            RequireMountedBeforeNotifierWriteRule._isDisposeOrMountedCondition(
              stmt.expression,
            );
        if (guardsLifecycle &&
            RequireMountedBeforeNotifierWriteRule._alwaysExits(
              stmt.thenStatement,
            )) {
          // `if (_disposed) return;` or `if (!mounted) return;` clears the await hazard!
          seenAwait = false;
          continue;
        }
        if (guardsLifecycle) {
          // `if (mounted) { notifier.value = ...; }` — safe inside thenStatement until another await.
          _scanNested(stmt.thenStatement, afterAwait: false);
          if (stmt.elseStatement != null) {
            _scanNested(stmt.elseStatement!, afterAwait: seenAwait);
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

      // Check assignments in this statement (only flag if seenAwait is already true, OR an await
      // precedes the assignment inside the same statement).
      final assignFinder = _AssignmentFinder();
      stmt.accept(assignFinder);
      if (seenAwait) {
        for (final assign in assignFinder.assignments) {
          if (RequireMountedBeforeNotifierWriteRule._isNotifierValueWrite(
            assign,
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

class _AsyncNotifierWriteVisitor extends SimpleAstVisitor<void> {
  _AsyncNotifierWriteVisitor(this.rule, this.context);

  final AnalysisRule rule;
  final RuleContext context;

  @override
  void visitBlockFunctionBody(BlockFunctionBody node) {
    final rel = repoRelativePath(normalizedRulePath(context));
    if (RequireMountedBeforeNotifierWriteRule._pre2bNotifierWriteAllowlist
        .contains(rel)) {
      return;
    }
    for (final v in RequireMountedBeforeNotifierWriteRule.findViolations(
      node,
    )) {
      rule.reportAtNode(v);
    }
  }
}
