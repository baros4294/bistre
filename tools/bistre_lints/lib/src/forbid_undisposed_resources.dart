import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/error/error.dart';
import 'package:bistre_lints/src/ast_helpers.dart';
import 'package:bistre_lints/src/target_path.dart';

/// Bans direct `ui.instantiateImageCodecWithSize` calls and undisposed `ui.ImmutableBuffer`,
/// `ui.ImageDescriptor`, `ui.Picture`, or `TextPainter` allocations outside `try / finally`.
class ForbidUndisposedResourcesRule extends AnalysisRule {
  static const LintCode code = LintCode(
    'bistre_forbid_undisposed_resources',
    'Native handle (ImmutableBuffer, ImageDescriptor, Picture, TextPainter) must be disposed in try/finally; direct instantiateImageCodecWithSize is forbidden.',
    correctionMessage: 'Use ImmutableBuffer + ImageDescriptor + instantiateCodec and dispose every native handle inside a try/finally block or State.dispose().',
    severity: DiagnosticSeverity.ERROR,
  );

  static const Set<String> _immutableBufferCtors = <String>{
    'fromUint8List',
    'fromAsset',
    'fromFilePath',
  };

  static const Set<String> _imageDescriptorCtors = <String>{'encoded', 'raw'};

  /// Temporary shrinking pre-2B baseline for legacy undisposed allocations.
  static const Set<String> _pre2bUndisposedAllowlist = <String>{
    'apps/bistre_app/lib/design/controls/bistre_dropdown.dart',
    'apps/bistre_app/lib/design/controls/bistre_controls.dart',
    'apps/bistre_app/lib/features/chat/markdown/mermaid_canvas_view.dart',
    'apps/bistre_app/lib/features/settings/agent/agent_tools_settings_view.dart',
    'apps/bistre_app/lib/features/settings/appearance/shortcuts_settings_view.dart',
  };

  ForbidUndisposedResourcesRule()
    : super(
        name: 'bistre_forbid_undisposed_resources',
        description: 'Forbids direct ui.instantiateImageCodecWithSize calls and requires try/finally disposal for ui.ImmutableBuffer, ui.ImageDescriptor, ui.Picture, and TextPainter.',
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

  /// Identifies unconditionally banned `ui.instantiateImageCodecWithSize` calls.
  static bool isBannedDirectCodecCall(AstNode node) =>
      node is MethodInvocation &&
      node.methodName.name == 'instantiateImageCodecWithSize';

  /// Pure helper identifying `ui.ImmutableBuffer.from*`, `ui.ImageDescriptor.encoded|raw`,
  /// `PictureRecorder.endRecording()`, or `TextPainter(...)` allocations.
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
    if (target.typeName == 'ImageDescriptor' &&
        target.ctorName != null &&
        _imageDescriptorCtors.contains(target.ctorName)) {
      return true;
    }
    return false;
  }

  /// Pure helper checking whether a direct codec call or tracked native allocation violates disposal safety.
  static bool isViolation(
    AstNode node, {
    Set<String>? importPrefixes,
    String? repoRelPath,
  }) {
    if (isBannedDirectCodecCall(node)) {
      return true;
    }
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

    // Assigned to a local variable: require `<varName>.dispose()` inside a `try / finally` block.
    if (cur is VariableDeclaration) {
      final varName = cur.name.lexeme;
      final body = _enclosingFunctionBody(cur);
      if (body != null) {
        return !_containsFinallyDisposeCall(body, targetName: varName);
      }
      final cls = _enclosingClass(cur);
      return cls == null || !_containsDisposeCall(cls, targetName: varName);
    }

    // Assigned to a field or existing local variable: fields may dispose in class `dispose()`;
    // local variables must dispose inside a `try / finally` block.
    if (cur is AssignmentExpression) {
      final lhs = cur.leftHandSide.toSource().replaceFirst('this.', '').trim();
      final body = _enclosingFunctionBody(cur);
      final cls = _enclosingClass(cur);
      final isField = cls != null && _classDeclaresField(cls, lhs);
      if (isField) {
        return !_containsDisposeCall(cls, targetName: lhs);
      }
      if (body != null) {
        return !_containsFinallyDisposeCall(body, targetName: lhs);
      }
      return cls == null || !_containsDisposeCall(cls, targetName: lhs);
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

  static bool _classDeclaresField(ClassDeclaration cls, String name) {
    for (final member in cls.body.members) {
      if (member is FieldDeclaration) {
        for (final v in member.fields.variables) {
          if (v.name.lexeme == name) return true;
        }
      }
    }
    return false;
  }

  static bool _containsDisposeCall(
    AstNode root, {
    required String? targetName,
  }) {
    final finder = _DisposeFinder(targetName);
    root.accept(finder);
    return finder.found;
  }

  static bool _containsFinallyDisposeCall(
    AstNode root, {
    required String targetName,
  }) {
    final finder = _FinallyDisposeFinder(targetName);
    root.accept(finder);
    return finder.found;
  }
}

class _FinallyDisposeFinder extends RecursiveAstVisitor<void> {
  _FinallyDisposeFinder(this.targetName);

  final String targetName;
  bool found = false;

  @override
  void visitTryStatement(TryStatement node) {
    final fin = node.finallyBlock;
    if (fin != null &&
        ForbidUndisposedResourcesRule._containsDisposeCall(
          fin,
          targetName: targetName,
        )) {
      found = true;
      return;
    }
    super.visitTryStatement(node);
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
