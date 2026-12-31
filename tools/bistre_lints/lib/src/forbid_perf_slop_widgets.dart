import 'package:analyzer/dart/ast/ast.dart';
import 'package:bistre_lints/src/ast_helpers.dart';
import 'package:bistre_lints/src/lint_rule.dart';

/// Static layout and rebuild performance AST rule for `apps/bistre_app/lib/**`:
/// 1. `IntrinsicWidth`/`IntrinsicHeight` inside `ListView`/`SliverList`, or
///    nested/recursive `IntrinsicWidth` (O(2^n) layout explosion).
/// 2. `shrinkWrap: true` on `ListView`/`GridView`/`CustomScrollView`.
/// 3. Inline closure allocations passed to cached Markdown/diagram widgets or
///    Markdown-specific callback parameters (`onCopyCode`, `onCopyLatex`,
///    `onCopySource`, `onSaveCode`).
abstract final class ForbidPerfSlopWidgetsRule {
  static const BistreLintCode code = BistreLintCode(
    'bistre_forbid_perf_slop_widgets',
    'Layout or rebuild performance anti-pattern: nested/list IntrinsicWidth, shrinkWrap: true scroll view, or inline closure on cached Markdown/diagram widgets causes layout thrashing or cache invalidation.',
    correctionMessage: 'Use bounded Sliver/CustomMultiChildLayout sizing instead of nested IntrinsicWidth or shrinkWrap: true, and pass stable tear-offs instead of inline closures to Markdown/diagram widgets (see docs/UI_DESIGN.md).',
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
    'CodeBlockSurface',
    'MarkdownTableCard',
    'MarkdownStreamingBody',
    'MathFolioView',
    'MermaidCanvasView',
    'DiagramViewerStage',
    'DiagramLightboxOverlay',
  };

  static const Set<String> _markdownOnlyCallbackParams = <String>{
    'onCopyCode',
    'onCopyLatex',
    'onCopySource',
    'onSaveCode',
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

  /// Pure helper for unit tests and CLI visitor.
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
          (_hasAnyAncestorCall(node, const <String>{
                'IntrinsicWidth',
              }, prefixes) ||
              _isRecursiveWidgetIntrinsic(node, args, prefixes))) {
        return true;
      }
    }

    if (_scrollableListWidgets.contains(target.typeName) &&
        _hasBoolNamedArg(args, 'shrinkWrap', true)) {
      return true;
    }

    if (_cachedMarkdownWidgets.contains(target.typeName) &&
        _hasInlineCallbackClosure(args, _markdownCallbackParams)) {
      return true;
    }
    if (_hasInlineCallbackClosure(args, _markdownOnlyCallbackParams)) {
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
    return containsCallTarget(args, <String>{className}, prefixes);
  }

  static bool _hasBoolNamedArg(ArgumentList args, String name, bool expected) {
    final expr = findNamedArg(args, name);
    return expr is BooleanLiteral && expr.value == expected;
  }

  static bool _hasInlineCallbackClosure(
    ArgumentList args,
    Set<String> paramNames,
  ) {
    for (final arg in args.arguments) {
      if (arg is NamedArgument &&
          paramNames.contains(arg.name.lexeme) &&
          arg.argumentExpression is FunctionExpression) {
        return true;
      }
    }
    return false;
  }
}
