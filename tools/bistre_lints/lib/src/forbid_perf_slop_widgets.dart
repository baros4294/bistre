import 'package:analyzer/dart/ast/ast.dart';
import 'package:bistre_lints/src/ast_helpers.dart';
import 'package:bistre_lints/src/lint_rule.dart';
import 'package:bistre_lints/src/target_path.dart';

/// Static layout and rebuild performance AST rule for `apps/bistre_app/lib/**`:
/// 1. `IntrinsicWidth`/`IntrinsicHeight` inside `ListView`/`SliverList`, or
///    nested/recursive `IntrinsicWidth` (O(2^n) layout explosion).
/// 2. Unbounded or large `shrinkWrap:` on `ListView`/`GridView`/`CustomScrollView`
///    (permits only `false` or strictly bounded `<expr>.length <= N` with `N <= 10`).
/// 3. Inline closure allocations passed to cached Markdown/diagram widgets or
///    Markdown-specific callback parameters (`onCopyCode`, `onCopyLatex`,
///    `onCopySource`, `onSaveCode`).
abstract final class ForbidPerfSlopWidgetsRule {
  static const BistreLintCode code = BistreLintCode(
    'bistre_forbid_perf_slop_widgets',
    'Layout or rebuild performance anti-pattern: nested/list IntrinsicWidth, unbounded shrinkWrap scroll view, or inline closure on cached Markdown/diagram widgets causes layout thrashing or cache invalidation.',
    correctionMessage: 'Use bounded Sliver/CustomMultiChildLayout sizing (or shrinkWrap: false / items.length <= 10 for short popovers) instead of nested IntrinsicWidth or unbounded shrinkWrap, and pass stable tear-offs instead of inline closures to Markdown/diagram widgets (see docs/UI_DESIGN.md).',
  );

  static const int _maxBoundedShrinkWrapItems = 10;

  /// Audited popover whose `metrics.visibleRows` is clamped to `2..=6` in `composer_trigger_model.dart`.
  static const Set<String> _allowedVisibleRowsShrinkWrapFiles = <String>{
    'apps/bistre_app/lib/features/chat/composer/composer_trigger_menu.dart',
  };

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
    String? filePath,
  }) {
    final prefixes = importPrefixes ?? collectImportPrefixes(node);
    final target = extractCallTarget(node, prefixes);
    if (target == null) return false;
    final relPath = filePath == null ? null : repoRelativePath(filePath);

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
        _hasForbiddenShrinkWrap(args, relPath)) {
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

  static bool _hasForbiddenShrinkWrap(ArgumentList args, String? relPath) {
    final raw = findNamedArg(args, 'shrinkWrap');
    if (raw == null) return false;
    final expr = _unwrapParens(raw);
    if (expr is BooleanLiteral && !expr.value) return false;
    return !_isBoundedSmallShrinkWrap(expr, relPath);
  }

  static Expression _unwrapParens(Expression expr) {
    var cur = expr;
    while (cur is ParenthesizedExpression) {
      cur = cur.expression;
    }
    return cur;
  }

  static bool _isBoundedSmallShrinkWrap(Expression expr, String? relPath) {
    final unwrapped = _unwrapParens(expr);
    if (unwrapped is! BinaryExpression) return false;
    final op = unwrapped.operator.lexeme;
    if (op == '&&') {
      return _isBoundedSmallShrinkWrap(unwrapped.leftOperand, relPath) ||
          _isBoundedSmallShrinkWrap(unwrapped.rightOperand, relPath);
    }
    if (op != '<=' && op != '<') return false;
    if (!_isLengthProperty(unwrapped.leftOperand)) return false;

    final rhs = _unwrapParens(unwrapped.rightOperand);
    if (rhs is IntegerLiteral) {
      final limit = rhs.value;
      if (limit == null || limit < 0) return false;
      final maxInclusive = op == '<='
          ? _maxBoundedShrinkWrapItems
          : _maxBoundedShrinkWrapItems + 1;
      return limit <= maxInclusive;
    }
    return op == '<=' &&
        _allowedVisibleRowsShrinkWrapFiles.contains(relPath) &&
        _isNamedProperty(rhs, 'visibleRows');
  }

  static bool _isLengthProperty(Expression expr) =>
      _isNamedProperty(_unwrapParens(expr), 'length');

  static bool _isNamedProperty(Expression expr, String propName) {
    if (expr is PrefixedIdentifier) return expr.identifier.name == propName;
    if (expr is PropertyAccess) return expr.propertyName.name == propName;
    return false;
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
