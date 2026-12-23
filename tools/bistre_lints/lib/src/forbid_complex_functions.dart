import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/token.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/error/error.dart';
import 'package:bistre_lints/src/target_path.dart';

/// Enforces function-level decomposition ceilings matching `clippy.toml` and `AGENTS.md` #3:
/// - `<= 80` executable lines per production function/method body
/// - `<= 20` cognitive complexity per production function/method
/// - `<= 6` positional parameters per production function/method
class ForbidComplexFunctionsRule extends AnalysisRule {
  static const int maxFunctionLines = 80;
  static const int maxCognitiveComplexity = 20;
  static const int maxPositionalParams = 6;

  static const LintCode code = LintCode(
    'bistre_forbid_complex_functions',
    'Production function exceeds decomposition ceiling (> 80 executable lines, cognitive complexity > 20, or > 6 positional parameters).',
    correctionMessage: 'Extract cohesive domain helpers or group parameters into a typed config object; do not pack lines, golf identifiers, strip comments, or create <30-SLOC pass-through splinters.',
    severity: DiagnosticSeverity.ERROR,
  );

  /// Monotonically shrinking pre-2E baseline for untouched production Dart files.
  static const Set<String> _pre2eComplexFilesAllowlist = <String>{
    'apps/bistre_app/lib/bridge/engine_events.dart',
    'apps/bistre_app/lib/design/controls/bistre_color_picker.dart',
    'apps/bistre_app/lib/design/controls/bistre_controls.dart',
    'apps/bistre_app/lib/design/controls/bistre_dropdown.dart',
    'apps/bistre_app/lib/design/layout/fuzzy_search.dart',
    'apps/bistre_app/lib/design/layout/vertical_fuzzy_picker.dart',
    'apps/bistre_app/lib/design/motion/sidebar_drawer_host.dart',
    'apps/bistre_app/lib/design/primitives/bistre_icons.dart',
    'apps/bistre_app/lib/design/primitives/ink_primitives.dart',
    'apps/bistre_app/lib/design/theme/bistre_theme.dart',
    'apps/bistre_app/lib/features/chat/composer/composer_notice.dart',
    'apps/bistre_app/lib/features/chat/composer/composer_phone_controls.dart',
    'apps/bistre_app/lib/features/chat/composer/composer_toolbar_layout.dart',
    'apps/bistre_app/lib/features/chat/composer/composer_tools_control.dart',
    'apps/bistre_app/lib/features/chat/composer/composer_trigger_menu.dart',
    'apps/bistre_app/lib/features/chat/composer/context_breakdown_popover.dart',
    'apps/bistre_app/lib/features/chat/composer/context_gauge_ring.dart',
    'apps/bistre_app/lib/features/chat/composer/folio_composer.dart',
    'apps/bistre_app/lib/features/chat/composer/folio_composer_parts.dart',
    'apps/bistre_app/lib/features/chat/composer/media_options_popover.dart',
    'apps/bistre_app/lib/features/chat/composer/thinking_control.dart',
    'apps/bistre_app/lib/features/chat/feed/earlier_messages_button.dart',
    'apps/bistre_app/lib/features/chat/feed/folio_message_cards.dart',
    'apps/bistre_app/lib/features/chat/feed/folio_message_feed.dart',
    'apps/bistre_app/lib/features/chat/feed/folio_passage_item.dart',
    'apps/bistre_app/lib/features/chat/feed/usage_details_pill.dart',
    'apps/bistre_app/lib/features/chat/markdown/code_syntax_highlighter.dart',
    'apps/bistre_app/lib/features/chat/markdown/markdown_block_parser.dart',
    'apps/bistre_app/lib/features/chat/markdown/markdown_cards.dart',
    'apps/bistre_app/lib/features/chat/markdown/markdown_code_card.dart',
    'apps/bistre_app/lib/features/chat/markdown/markdown_folio_view.dart',
    'apps/bistre_app/lib/features/chat/markdown/markdown_inline_helpers.dart',
    'apps/bistre_app/lib/features/chat/markdown/markdown_inline_parser.dart',
    'apps/bistre_app/lib/features/chat/markdown/markdown_streaming.dart',
    'apps/bistre_app/lib/features/chat/markdown/math_folio_view.dart',
    'apps/bistre_app/lib/features/chat/markdown/mermaid_canvas_view.dart',
    'apps/bistre_app/lib/features/chat/markdown/svg_preview_painter.dart',
    'apps/bistre_app/lib/features/chat/overlays/chat_overlays.dart',
    'apps/bistre_app/lib/features/chat/overlays/floating_voice_pill.dart',
    'apps/bistre_app/lib/features/chat/overlays/message_nav_rail.dart',
    'apps/bistre_app/lib/features/chat/overlays/session_tree_overlay.dart',
    'apps/bistre_app/lib/features/chat/timeline/activity_timeline_helpers.dart',
    'apps/bistre_app/lib/features/chat/timeline/activity_timeline_rows.dart',
    'apps/bistre_app/lib/features/chat/timeline/committed_tool_steps.dart',
    'apps/bistre_app/lib/features/chat/timeline/live_run_status_bar.dart',
    'apps/bistre_app/lib/features/chat/timeline/tool_timeline_view.dart',
    'apps/bistre_app/lib/features/chat/timeline/turn_timeline.dart',
    'apps/bistre_app/lib/features/chat/timeline/unified_thinking_tool_drawer.dart',
    'apps/bistre_app/lib/features/settings/agent/agent_tools_settings_view.dart',
    'apps/bistre_app/lib/features/settings/agent/app_skills_section.dart',
    'apps/bistre_app/lib/features/settings/agent/mcp_token_row.dart',
    'apps/bistre_app/lib/features/settings/agent/memory_skills_settings_view.dart',
    'apps/bistre_app/lib/features/settings/agent/schedule_words.dart',
    'apps/bistre_app/lib/features/settings/agent/web_search_settings_card.dart',
    'apps/bistre_app/lib/features/settings/appearance/appearance_settings_rows.dart',
    'apps/bistre_app/lib/features/settings/appearance/appearance_settings_view.dart',
    'apps/bistre_app/lib/features/settings/appearance/appearance_theme_customizer.dart',
    'apps/bistre_app/lib/features/settings/appearance/shortcuts_settings_view.dart',
    'apps/bistre_app/lib/features/settings/library/assistant_tools_section.dart',
    'apps/bistre_app/lib/features/settings/library/assistants_settings_view.dart',
    'apps/bistre_app/lib/features/settings/library/projects_settings_view.dart',
    'apps/bistre_app/lib/features/settings/providers/budget_safety_settings_view.dart',
    'apps/bistre_app/lib/features/settings/providers/default_models_settings_view.dart',
    'apps/bistre_app/lib/features/settings/providers/model_picker_field.dart',
    'apps/bistre_app/lib/features/settings/providers/provider_share_import.dart',
    'apps/bistre_app/lib/features/settings/providers/provider_subpages.dart',
    'apps/bistre_app/lib/features/settings/providers/providers_settings_rows.dart',
    'apps/bistre_app/lib/features/settings/providers/providers_settings_view.dart',
    'apps/bistre_app/lib/features/settings/shell/android_setup_modals.dart',
    'apps/bistre_app/lib/features/settings/shell/diagnostic_log_card.dart',
    'apps/bistre_app/lib/features/settings/shell/settings_mobile.dart',
    'apps/bistre_app/lib/features/settings/shell/settings_workspace.dart',
    'apps/bistre_app/lib/features/settings/shell/updates_storage_settings_view.dart',
    'apps/bistre_app/lib/features/shell/chrome/chat_tab_strip.dart',
    'apps/bistre_app/lib/features/shell/chrome/command_palette.dart',
    'apps/bistre_app/lib/features/shell/chrome/model_picker_popover.dart',
    'apps/bistre_app/lib/features/shell/chrome/tab_switcher_modal.dart',
    'apps/bistre_app/lib/features/shell/controller/folio_controller_boot.dart',
    'apps/bistre_app/lib/features/shell/controller/folio_controller_extras.dart',
    'apps/bistre_app/lib/features/shell/controller/folio_controller_session.dart',
    'apps/bistre_app/lib/features/shell/controller/folio_controller_threads.dart',
    'apps/bistre_app/lib/features/shell/screen/folio_shell_parts.dart',
    'apps/bistre_app/lib/features/shell/screen/folio_shell_screen.dart',
    'apps/bistre_app/lib/features/shell/screen/split_secondary_pane.dart',
    'apps/bistre_app/lib/features/sidebar/folio_sidebar.dart',
    'apps/bistre_app/lib/features/sidebar/folio_sidebar_projects.dart',
    'apps/bistre_app/lib/features/sidebar/folio_sidebar_rows.dart',
    'apps/bistre_app/lib/features/studio/chat_files_tab.dart',
    'apps/bistre_app/lib/features/studio/chat_inspector_drawer.dart',
    'apps/bistre_app/lib/features/studio/runs_dock_panel.dart',
    'apps/bistre_app/lib/features/studio/studio_overview_sections.dart',
    'apps/bistre_app/lib/l10n/bistre_localizations.dart',
    'apps/bistre_app/lib/main.dart',
    'apps/bistre_app/lib/platform/desktop_host.dart',
    'apps/bistre_app/lib/platform/font_manager.dart',
  };

  ForbidComplexFunctionsRule()
    : super(
        name: 'bistre_forbid_complex_functions',
        description: 'Caps production Dart functions at <= 80 executable lines, cognitive complexity <= 20, and <= 6 positional parameters.',
      );

  @override
  LintCode get diagnosticCode => code;

  @override
  void registerNodeProcessors(
    RuleVisitorRegistry registry,
    RuleContext context,
  ) {
    if (!isBistreAppLib(context)) return;
    final visitor = _ComplexFnVisitor(this, context);
    registry.addFunctionDeclaration(this, visitor);
    registry.addMethodDeclaration(this, visitor);
  }

  /// Pure helper for unit tests and plugin visitor.
  static bool isViolation(
    FunctionBody body,
    FormalParameterList? params, {
    String? repoRelPath,
    Set<String>? allowlistOverride,
  }) {
    final allow = allowlistOverride ?? _pre2eComplexFilesAllowlist;
    if (repoRelPath != null && allow.contains(repoRelPath)) return false;

    final positionalCount = params == null
        ? 0
        : params.parameters.where((p) => !p.isNamed).length;
    if (positionalCount > maxPositionalParams) return true;

    if (body is BlockFunctionBody) {
      final execLines = _countBodyLines(body.block);
      if (execLines > maxFunctionLines) return true;
    }

    final complexity = computeCognitiveComplexity(body);
    return complexity > maxCognitiveComplexity;
  }

  /// Computes cognitive complexity of a Dart [FunctionBody].
  static int computeCognitiveComplexity(AstNode root) {
    final visitor = _CognitiveComplexityVisitor();
    root.accept(visitor);
    return visitor.score;
  }

  static int _countBodyLines(Block block) {
    final root = block.root;
    if (root is CompilationUnit) {
      final execLines = <int>{};
      Token? token = block.leftBracket.next;
      while (token != null &&
          !token.isEof &&
          token.offset < block.rightBracket.offset) {
        final startLine = root.lineInfo.getLocation(token.offset).lineNumber;
        final endOffset = token.end > token.offset
            ? token.end - 1
            : token.offset;
        final endLine = root.lineInfo.getLocation(endOffset).lineNumber;
        for (var line = startLine; line <= endLine; line++) {
          execLines.add(line);
        }
        token = token.next;
      }
      return execLines.length;
    }
    return block.statements.length;
  }
}

class _CognitiveComplexityVisitor extends RecursiveAstVisitor<void> {
  int score = 0;
  int _nesting = 0;

  void _enterNested(void Function() visit) {
    score += 1 + _nesting;
    _nesting++;
    visit();
    _nesting--;
  }

  @override
  void visitIfStatement(IfStatement node) {
    _enterNested(() => super.visitIfStatement(node));
  }

  @override
  void visitForStatement(ForStatement node) {
    _enterNested(() => super.visitForStatement(node));
  }

  @override
  void visitWhileStatement(WhileStatement node) {
    _enterNested(() => super.visitWhileStatement(node));
  }

  @override
  void visitDoStatement(DoStatement node) {
    _enterNested(() => super.visitDoStatement(node));
  }

  @override
  void visitSwitchStatement(SwitchStatement node) {
    _enterNested(() => super.visitSwitchStatement(node));
  }

  @override
  void visitSwitchExpression(SwitchExpression node) {
    _enterNested(() => super.visitSwitchExpression(node));
  }

  @override
  void visitCatchClause(CatchClause node) {
    _enterNested(() => super.visitCatchClause(node));
  }

  @override
  void visitConditionalExpression(ConditionalExpression node) {
    _enterNested(() => super.visitConditionalExpression(node));
  }

  @override
  void visitBinaryExpression(BinaryExpression node) {
    final op = node.operator.type;
    if (op == TokenType.AMPERSAND_AMPERSAND || op == TokenType.BAR_BAR) {
      final parent = node.parent;
      final sameParent =
          parent is BinaryExpression && parent.operator.type == op;
      if (!sameParent) score += 1;
    }
    super.visitBinaryExpression(node);
  }
}

class _ComplexFnVisitor extends SimpleAstVisitor<void> {
  _ComplexFnVisitor(this.rule, this.context);

  final AnalysisRule rule;
  final RuleContext context;

  @override
  void visitFunctionDeclaration(FunctionDeclaration node) {
    final rel = repoRelativePath(normalizedRulePath(context));
    if (ForbidComplexFunctionsRule.isViolation(
      node.functionExpression.body,
      node.functionExpression.parameters,
      repoRelPath: rel,
    )) {
      rule.reportAtToken(node.name);
    }
  }

  @override
  void visitMethodDeclaration(MethodDeclaration node) {
    final rel = repoRelativePath(normalizedRulePath(context));
    if (ForbidComplexFunctionsRule.isViolation(
      node.body,
      node.parameters,
      repoRelPath: rel,
    )) {
      rule.reportAtToken(node.name);
    }
  }
}
