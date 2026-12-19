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

  /// Monotonically shrinking pre-2E allowlist for untouched legacy `IntrinsicWidth` recursion.
  static const Set<String> _pre2eIntrinsicAllowlist = <String>{
    'apps/bistre_app/lib/features/chat/markdown/math_folio_view.dart',
  };

  /// Monotonically shrinking pre-2E allowlist for untouched small popover/picker `shrinkWrap: true`.
  /// ZERO exemption for `message_nav_rail.dart` or unbounded message lists.
  static const Set<String> _pre2eShrinkWrapAllowlist = <String>{
    'apps/bistre_app/lib/design/layout/vertical_fuzzy_picker.dart',
    'apps/bistre_app/lib/features/chat/composer/composer_trigger_menu.dart',
    'apps/bistre_app/lib/features/chat/overlays/chat_overlays.dart',
    'apps/bistre_app/lib/features/settings/appearance/appearance_settings_view.dart',
    'apps/bistre_app/lib/features/settings/providers/model_picker_field.dart',
    'apps/bistre_app/lib/features/settings/providers/provider_share_import.dart',
    'apps/bistre_app/lib/features/settings/shell/updates_storage_settings_view.dart',
    'apps/bistre_app/lib/features/shell/chrome/command_palette.dart',
    'apps/bistre_app/lib/features/shell/chrome/model_picker_popover.dart',
    'apps/bistre_app/lib/features/shell/chrome/tab_switcher_modal.dart',
  };

  /// Monotonically shrinking pre-2E allowlist for untouched legacy Markdown inline closures.
  static const Set<String> _pre2eMarkdownClosureAllowlist = <String>{
    'apps/bistre_app/lib/features/chat/composer/composer_asides.dart',
    'apps/bistre_app/lib/features/chat/feed/folio_passage_item.dart',
    'apps/bistre_app/lib/features/chat/markdown/markdown_folio_view.dart',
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
    final visitor = _PerfSlopVisitor(this, context);
    registry.addInstanceCreationExpression(this, visitor);
    registry.addMethodInvocation(this, visitor);
  }

  /// Pure helper for unit tests and plugin visitor.
  static bool isViolation(
    AstNode node,
    ArgumentList args, {
    Set<String>? importPrefixes,
    String? repoRelPath,
  }) {
    final prefixes = importPrefixes ?? collectImportPrefixes(node);
    final target = extractCallTarget(node, prefixes);
    if (target == null) return false;

    if (target.typeName == 'IntrinsicWidth' && target.ctorName == null) {
      if (repoRelPath != null &&
          _pre2eIntrinsicAllowlist.contains(repoRelPath)) {
        return false;
      }
      if (_hasAncestorCall(node, 'IntrinsicWidth', prefixes) ||
          _isRecursiveWidgetIntrinsic(node, args, prefixes)) {
        return true;
      }
    }

    if (_scrollableListWidgets.contains(target.typeName) &&
        _hasBoolNamedArg(args, 'shrinkWrap', true)) {
      if (repoRelPath != null &&
          _pre2eShrinkWrapAllowlist.contains(repoRelPath)) {
        return false;
      }
      return true;
    }

    if (_cachedMarkdownWidgets.contains(target.typeName) &&
        _hasInlineCallbackClosure(args)) {
      if (repoRelPath != null &&
          _pre2eMarkdownClosureAllowlist.contains(repoRelPath)) {
        return false;
      }
      return true;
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
  _PerfSlopVisitor(this.rule, this.context);

  final AnalysisRule rule;
  final RuleContext context;

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    final rel = repoRelativePath(normalizedRulePath(context));
    if (ForbidPerfSlopWidgetsRule.isViolation(
      node,
      node.argumentList,
      repoRelPath: rel,
    )) {
      rule.reportAtNode(node);
    }
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    final rel = repoRelativePath(normalizedRulePath(context));
    if (ForbidPerfSlopWidgetsRule.isViolation(
      node,
      node.argumentList,
      repoRelPath: rel,
    )) {
      rule.reportAtNode(node);
    }
  }
}
