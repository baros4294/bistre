import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/error/error.dart';
import 'package:bistre_lints/src/ast_helpers.dart';
import 'package:bistre_lints/src/target_path.dart';

/// Bans undisposed `ui.ImmutableBuffer`, `ui.Picture`, and `TextPainter` native-backed allocations.
class ForbidUndisposedResourcesRule extends AnalysisRule {
  static const LintCode code = LintCode(
    'bistre_forbid_undisposed_resources',
    'ui.ImmutableBuffer, ui.Picture, or TextPainter is allocated without calling .dispose().',
    correctionMessage: 'Dispose the ImmutableBuffer, Picture, or TextPainter in a try/finally block or State.dispose(); never leak native painting handles.',
    severity: DiagnosticSeverity.ERROR,
  );

  static const Set<String> _immutableBufferCtors = <String>{
    'fromUint8List',
    'fromAsset',
    'fromFilePath',
  };

  /// Temporary shrinking pre-2B baseline for legacy undisposed allocations.
  static const Set<String> _pre2bUndisposedAllowlist = <String>{
    'apps/bistre_app/lib/platform/desktop_host.dart',
    'apps/bistre_app/lib/design/controls/bistre_dropdown.dart',
    'apps/bistre_app/lib/design/controls/bistre_controls.dart',
    'apps/bistre_app/lib/features/chat/markdown/mermaid_canvas_view.dart',
    'apps/bistre_app/lib/features/settings/agent/agent_tools_settings_view.dart',
    'apps/bistre_app/lib/features/settings/appearance/shortcuts_settings_view.dart',
  };

  ForbidUndisposedResourcesRule()
    : super(
        name: 'bistre_forbid_undisposed_resources',
        description: 'Forbids creating ui.ImmutableBuffer or TextPainter without a matching .dispose() call.',
      );

  @override
  LintCode get diagnosticCode => code;

  @override
  void registerNodeProcessors(
    RuleVisitorRegistry registry,
    RuleContext context,
  ) {
    if (!isBistreAppLib(context)) return;
    final visitor = _UndisposedResourceVisitor(this, context);
    registry.addInstanceCreationExpression(this, visitor);
    registry.addMethodInvocation(this, visitor);
  }

  /// Pure helper identifying `ui.ImmutableBuffer.from*`, `PictureRecorder.endRecording()`,
  /// or `TextPainter(...)` allocations.
  static bool isTrackedAllocation(AstNode node, {Set<String>? importPrefixes}) {
    if (node is MethodInvocation && node.methodName.name == 'endRecording') {
      return true;
    }
    final prefixes = importPrefixes ?? collectImportPrefixes(node);
    final target = extractCallTarget(node, prefixes);
    if (target == null) return false;
    if (target.typeName == 'TextPainter' && target.ctorName == null) {
      return true;
    }
    if (target.typeName == 'ImmutableBuffer' &&
        target.ctorName != null &&
        _immutableBufferCtors.contains(target.ctorName)) {
      return true;
    }
    return false;
  }

  /// Pure helper checking whether a tracked allocation is properly disposed.
  static bool isViolation(
    AstNode node, {
    Set<String>? importPrefixes,
    String? repoRelPath,
  }) {
    if (repoRelPath != null &&
        _pre2bUndisposedAllowlist.contains(repoRelPath)) {
      return false;
    }
    if (!isTrackedAllocation(node, importPrefixes: importPrefixes)) {
      return false;
    }

    // Inline cascade `TextPainter(...)..layout()..dispose()` is immediately disposed.
    AstNode? cur = node.parent;
    while (cur is ParenthesizedExpression ||
        cur is AwaitExpression ||
        cur is CascadeExpression) {
      if (cur is CascadeExpression &&
          _containsDisposeCall(cur, targetName: null)) {
        return false;
      }
      cur = cur?.parent;
    }

    // Assigned to a local variable: require `<varName>.dispose()` in enclosing FunctionBody.
    if (cur is VariableDeclaration) {
      final varName = cur.name.lexeme;
      final scope = _enclosingFunctionBody(cur) ?? _enclosingClass(cur);
      if (scope != null && _containsDisposeCall(scope, targetName: varName)) {
        return false;
      }
      return true;
    }

    // Assigned to a field or existing variable: require `<lhs>.dispose()` in enclosing function or class.
    if (cur is AssignmentExpression) {
      final lhs = cur.leftHandSide.toSource().replaceFirst('this.', '').trim();
      final scope = _enclosingClass(cur) ?? _enclosingFunctionBody(cur);
      if (scope != null && _containsDisposeCall(scope, targetName: lhs)) {
        return false;
      }
      return true;
    }

    // Returned directly to a caller who owns disposal.
    if (cur is ReturnStatement || cur is ExpressionFunctionBody) {
      return false;
    }

    // Anonymous untracked allocation without `..dispose()` leaks immediately.
    return true;
  }

  static FunctionBody? _enclosingFunctionBody(AstNode node) {
    AstNode? cur = node.parent;
    while (cur != null) {
      if (cur is FunctionBody) return cur;
      cur = cur.parent;
    }
    return null;
  }

  static ClassDeclaration? _enclosingClass(AstNode node) {
    AstNode? cur = node.parent;
    while (cur != null) {
      if (cur is ClassDeclaration) return cur;
      cur = cur.parent;
    }
    return null;
  }

  static bool _containsDisposeCall(
    AstNode root, {
    required String? targetName,
  }) {
    final finder = _DisposeFinder(targetName);
    root.accept(finder);
    return finder.found;
  }
}

class _DisposeFinder extends RecursiveAstVisitor<void> {
  _DisposeFinder(this.targetName);

  final String? targetName;
  bool found = false;

  @override
  void visitMethodInvocation(MethodInvocation node) {
    if (node.methodName.name == 'dispose') {
      if (targetName == null) {
        found = true;
      } else {
        final target = node.target?.toSource().replaceFirst('this.', '').trim();
        if (target == targetName || target == '$targetName!') {
          found = true;
        }
      }
    }
    super.visitMethodInvocation(node);
  }
}

class _UndisposedResourceVisitor extends SimpleAstVisitor<void> {
  _UndisposedResourceVisitor(this.rule, this.context);

  final AnalysisRule rule;
  final RuleContext context;

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    final repoRelPath = repoRelativePath(normalizedRulePath(context));
    if (ForbidUndisposedResourcesRule.isViolation(
      node,
      repoRelPath: repoRelPath,
    )) {
      rule.reportAtNode(node);
    }
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    final repoRelPath = repoRelativePath(normalizedRulePath(context));
    if (ForbidUndisposedResourcesRule.isViolation(
      node,
      repoRelPath: repoRelPath,
    )) {
      rule.reportAtNode(node);
    }
  }
}
