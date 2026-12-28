import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/error/error.dart';
import 'package:bistre_lints/src/ast_helpers.dart';
import 'package:bistre_lints/src/target_path.dart';

/// Static anti-perf-slop AST rule for `apps/bistre_app/lib/**`:
/// 1. Nested or recursive `IntrinsicWidth` (O(2^n) layout explosion).
/// 2. `shrinkWrap: true` on `ListView`/`GridView`/`CustomScrollView` (zero exemption for MessageNavRail).
/// 3. Inline closure allocations passed to cached Markdown/display widgets.
class ForbidPerfSlopWidgetsRule extends AnalysisRule {
  static const LintCode code = LintCode(
    'bistre_forbid_perf_slop_widgets',
    'Flutter layout/rebuild performance anti-pattern (nested IntrinsicWidth, shrinkWrap: true list, or inline closure on cached Markdown widget).',
    correctionMessage: 'Use bounded Sliver/CustomMultiChildLayout sizing instead of nested IntrinsicWidth or shrinkWrap: true, and pass stable method tear-offs or structured fields instead of inline closures to Markdown/display widgets.',
    severity: DiagnosticSeverity.ERROR,
  );

  static const Set<String> _intrinsicWidgets = <String>{
    'IntrinsicWidth',
    'IntrinsicHeight',
  };

  static const Set<String> _lazyListAncestors = <String>{
    'ListView',
    'SliverList',
  };

  static const Set<String> _scrollableListWidgets = <String>{
    'ListView',
    'GridView',
    'CustomScrollView',
  };

  static const Set<String> _cachedMarkdownWidgets = <String>{
    'MarkdownFolioView',
    'FencedCodeCard',
    'GfmTableCard',
    'MathFolioView',
    'MermaidCanvasView',
    'MdDisplay',
    'InlineRichText',
  };

  static const Set<String> _markdownCallbackParams = <String>{
    'onCopy',
    'onCopyCode',
    'onCopyLatex',
    'onCopySource',
    'onSave',
    'onSaveCode',
    'onOpenLink',
  };

  ForbidPerfSlopWidgetsRule()
    : super(
        name: 'bistre_forbid_perf_slop_widgets',
        description: 'Forbids nested IntrinsicWidth, shrinkWrap: true lists, and inline closures on cached Markdown widgets.',
      );

  @override
  LintCode get diagnosticCode => code;

  @override
  void registerNodeProcessors(
    RuleVisitorRegistry registry,
    RuleContext context,
  ) {
    if (!isBistreAppLib(context)) return;
    final visitor = _PerfSlopVisitor(this);
    registry.addInstanceCreationExpression(this, visitor);
    registry.addMethodInvocation(this, visitor);
  }

  /// Pure helper for unit tests and plugin visitor.
  static bool isViolation(
    AstNode node,
    ArgumentList args, {
    Set<String>? importPrefixes,
  }) {
    final prefixes = importPrefixes ?? collectImportPrefixes(node);
    final target = extractCallTarget(node, prefixes);
    if (target == null) return false;

    if (_intrinsicWidgets.contains(target.typeName) &&
        target.ctorName == null) {
      if (_hasAnyAncestorCall(node, _lazyListAncestors, prefixes)) {
        return true;
      }
      if (target.typeName == 'IntrinsicWidth' &&
          (_hasAncestorCall(node, 'IntrinsicWidth', prefixes) ||
              _isRecursiveWidgetIntrinsic(node, args, prefixes))) {
        return true;
      }
    }

    if (_scrollableListWidgets.contains(target.typeName) &&
        _hasBoolNamedArg(args, 'shrinkWrap', true)) {
      return true;
    }

    if (_cachedMarkdownWidgets.contains(target.typeName) &&
        _hasInlineCallbackClosure(args)) {
      return true;
    }

    return false;
  }

  static bool _hasAnyAncestorCall(
    AstNode node,
    Set<String> typeNames,
    Set<String> prefixes,
  ) {
    AstNode? cur = node.parent;
    while (cur != null) {
      if (cur is InstanceCreationExpression || cur is MethodInvocation) {
        final t = extractCallTarget(cur, prefixes);
        if (t != null && typeNames.contains(t.typeName)) return true;
      }
      cur = cur.parent;
    }
    return false;
  }

  static bool _hasAncestorCall(
    AstNode node,
    String typeName,
    Set<String> prefixes,
  ) {
    AstNode? cur = node.parent;
    while (cur != null) {
      if (cur is InstanceCreationExpression || cur is MethodInvocation) {
        final t = extractCallTarget(cur, prefixes);
        if (t != null && t.typeName == typeName) return true;
      }
      cur = cur.parent;
    }
    return false;
  }

  static bool _isRecursiveWidgetIntrinsic(
    AstNode node,
    ArgumentList args,
    Set<String> prefixes,
  ) {
    AstNode? cur = node.parent;
    ClassDeclaration? enclosing;
    while (cur != null) {
      if (cur is ClassDeclaration) {
        enclosing = cur;
        break;
      }
      cur = cur.parent;
    }
    if (enclosing == null) return false;
    final className = enclosing.namePart.typeName.lexeme;
    final finder = _ClassCallFinder(className, prefixes);
    args.accept(finder);
    return finder.found;
  }

  static bool _hasBoolNamedArg(ArgumentList args, String name, bool expected) {
    for (final arg in args.arguments) {
      if (arg is NamedArgument && arg.name.lexeme == name) {
        final expr = arg.argumentExpression;
        if (expr is BooleanLiteral && expr.value == expected) return true;
      }
    }
    return false;
  }

  static bool _hasInlineCallbackClosure(ArgumentList args) {
    for (final arg in args.arguments) {
      if (arg is NamedArgument &&
          _markdownCallbackParams.contains(arg.name.lexeme) &&
          arg.argumentExpression is FunctionExpression) {
        return true;
      }
    }
    return false;
  }
}

class _ClassCallFinder extends RecursiveAstVisitor<void> {
  _ClassCallFinder(this.className, this.prefixes);

  final String className;
  final Set<String> prefixes;
  bool found = false;

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    final t = extractCallTarget(node, prefixes);
    if (t != null && t.typeName == className) found = true;
    super.visitInstanceCreationExpression(node);
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    final t = extractCallTarget(node, prefixes);
    if (t != null && t.typeName == className) found = true;
    super.visitMethodInvocation(node);
  }
}

class _PerfSlopVisitor extends SimpleAstVisitor<void> {
  _PerfSlopVisitor(this.rule);

  final AnalysisRule rule;

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    if (ForbidPerfSlopWidgetsRule.isViolation(node, node.argumentList)) {
      rule.reportAtNode(node);
    }
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    if (ForbidPerfSlopWidgetsRule.isViolation(node, node.argumentList)) {
      rule.reportAtNode(node);
    }
  }
}
