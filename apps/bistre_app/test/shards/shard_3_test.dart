import '../bridge/engine_event_bin_test.dart' as bridge_engine_event_bin_test;
import '../chat/branch_compare_canvas_test.dart'
    as chat_branch_compare_canvas_test;
import '../chat/chat_composer_options_test.dart'
    as chat_chat_composer_options_test;
import '../chat/chat_streaming_perf_test.dart' as chat_chat_streaming_perf_test;
import '../chat/context_breakdown_skills_suite.dart'
    as chat_context_breakdown_skills_suite;
import '../chat/passage_overflow_popover_test.dart'
    as chat_passage_overflow_popover_test;
import '../chat/wave10_banners_popover_composer_test.dart'
    as chat_wave10_banners_popover_composer_test;
import '../chat/wave22_diff_review_workbench_test.dart'
    as chat_wave22_diff_review_workbench_test;
import '../chat/wave41_code_diff_syntax_redesign_test.dart'
    as chat_wave41_code_diff_syntax_redesign_test;
import '../chat/wave4b_rich_content_cards_test.dart'
    as chat_wave4b_rich_content_cards_test;
import '../chat/wave64_attachments_lightbox_context_ring_test.dart'
    as chat_wave64_attachments_lightbox_context_ring_test;
import '../chat/wave81_branch_tree_diff_compare_craft_test.dart'
    as chat_wave81_branch_tree_diff_compare_craft_test;
import '../conversation_surface_alignment_test.dart'
    as conversation_surface_alignment_test;
import '../design/color_studio_selectors_alignment_test.dart'
    as design_color_studio_selectors_alignment_test;
import '../design/design_invariants_test.dart' as design_design_invariants_test;
import '../design/ink_primitives_sloc_test.dart'
    as design_ink_primitives_sloc_test;
import '../design/onboarding_empty_error_toast_layout_test.dart'
    as design_onboarding_empty_error_toast_layout_test;
import '../design/rtl_primitives_telemetry_formatters_test.dart'
    as design_rtl_primitives_telemetry_formatters_test;
import '../design/typography_text_scale_rtl_l10n_test.dart'
    as design_typography_text_scale_rtl_l10n_test;
import '../design/wave25_shortcuts_focus_test.dart'
    as design_wave25_shortcuts_focus_test;
import '../design/wave37_toasts_dialogs_feedback_test.dart'
    as design_wave37_toasts_dialogs_feedback_test;
import '../design/wave52_focus_shortcuts_reduced_motion_audit_test.dart'
    as design_wave52_focus_shortcuts_reduced_motion_audit_test;
import '../design/wave65_command_palette_slash_nav_test.dart'
    as design_wave65_command_palette_slash_nav_test;
import '../design/wave77_color_studio_model_selector_export_test.dart'
    as design_wave77_color_studio_model_selector_export_test;
import '../design/wave83_mcp_permissions_sandbox_ledger_test.dart'
    as design_wave83_mcp_permissions_sandbox_ledger_test;
import '../design/workspace_control_alignment_test.dart'
    as design_workspace_control_alignment_test;
import '../gateway/engine_records_test.dart' as gateway_engine_records_test;
import '../markdown/diagram_svg_scaling_test.dart'
    as markdown_diagram_svg_scaling_test;
import '../markdown/markdown_parser_scaling_test.dart'
    as markdown_markdown_parser_scaling_test;
import '../markdown/wave24_editorial_markdown_test.dart'
    as markdown_wave24_editorial_markdown_test;
import '../perf/single_pass_streaming_test.dart'
    as perf_single_pass_streaming_test;
import '../platform/host_action_l10n_suite.dart'
    as platform_host_action_l10n_suite;
import '../search/wave29_editorial_search_test.dart'
    as search_wave29_editorial_search_test;
import '../settings/settings_agent_ota_test.dart'
    as settings_settings_agent_ota_test;
import '../settings/settings_mcp_dirty_test.dart'
    as settings_settings_mcp_dirty_test;
import '../settings/settings_search_focus_test.dart'
    as settings_settings_search_focus_test;
import '../settings/wave17_settings_studio_vsync_test.dart'
    as settings_wave17_settings_studio_vsync_test;
import '../settings/wave72_settings_appearance_safety_data_test.dart'
    as settings_wave72_settings_appearance_safety_data_test;
import '../shell/engine_event_controller_test.dart'
    as shell_engine_event_controller_test;
import '../shell/sheets_drawers_responsive_alignment_test.dart'
    as shell_sheets_drawers_responsive_alignment_test;
import '../shell/shell_settings_chat_nav_test.dart'
    as shell_shell_settings_chat_nav_test;
import '../shell/shell_threads_titles_test.dart'
    as shell_shell_threads_titles_test;
import '../shell/wave21_onboarding_redesign_test.dart'
    as shell_wave21_onboarding_redesign_test;
import '../shell/wave45_onboarding_welcome_redesign_test.dart'
    as shell_wave45_onboarding_welcome_redesign_test;
import '../shell/wave60_window_chrome_split_pane_resize_test.dart'
    as shell_wave60_window_chrome_split_pane_resize_test;
import '../studio/wave58_studio_comparison_telemetry_test.dart'
    as studio_wave58_studio_comparison_telemetry_test;
import 'shard_harness.dart';

/// Balanced Flutter test shard 3 (46 suites).
const List<ShardSuite> shard3Suites = <ShardSuite>[
  // Run before suites calling loadBundledFonts() so Ahem font metrics stay deterministic.
  ShardSuite(
    'settings/settings_agent_ota_test.dart',
    settings_settings_agent_ota_test.main,
  ),
  ShardSuite(
    'bridge/engine_event_bin_test.dart',
    bridge_engine_event_bin_test.main,
  ),
  ShardSuite(
    'chat/branch_compare_canvas_test.dart',
    chat_branch_compare_canvas_test.main,
  ),
  ShardSuite(
    'chat/chat_composer_options_test.dart',
    chat_chat_composer_options_test.main,
  ),
  ShardSuite(
    'chat/chat_streaming_perf_test.dart',
    chat_chat_streaming_perf_test.main,
  ),
  ShardSuite(
    'chat/context_breakdown_skills_suite.dart',
    chat_context_breakdown_skills_suite.main,
  ),
  ShardSuite(
    'chat/passage_overflow_popover_test.dart',
    chat_passage_overflow_popover_test.main,
  ),
  ShardSuite(
    'chat/wave10_banners_popover_composer_test.dart',
    chat_wave10_banners_popover_composer_test.main,
  ),
  ShardSuite(
    'chat/wave22_diff_review_workbench_test.dart',
    chat_wave22_diff_review_workbench_test.main,
  ),
  ShardSuite(
    'chat/wave41_code_diff_syntax_redesign_test.dart',
    chat_wave41_code_diff_syntax_redesign_test.main,
  ),
  ShardSuite(
    'chat/wave4b_rich_content_cards_test.dart',
    chat_wave4b_rich_content_cards_test.main,
  ),
  ShardSuite(
    'chat/wave64_attachments_lightbox_context_ring_test.dart',
    chat_wave64_attachments_lightbox_context_ring_test.main,
  ),
  ShardSuite(
    'chat/wave81_branch_tree_diff_compare_craft_test.dart',
    chat_wave81_branch_tree_diff_compare_craft_test.main,
  ),
  ShardSuite(
    'design/color_studio_selectors_alignment_test.dart',
    design_color_studio_selectors_alignment_test.main,
  ),
  ShardSuite(
    'design/design_invariants_test.dart',
    design_design_invariants_test.main,
  ),
  ShardSuite(
    'design/ink_primitives_sloc_test.dart',
    design_ink_primitives_sloc_test.main,
  ),
  ShardSuite(
    'design/onboarding_empty_error_toast_layout_test.dart',
    design_onboarding_empty_error_toast_layout_test.main,
  ),
  ShardSuite(
    'design/rtl_primitives_telemetry_formatters_test.dart',
    design_rtl_primitives_telemetry_formatters_test.main,
  ),
  ShardSuite(
    'design/typography_text_scale_rtl_l10n_test.dart',
    design_typography_text_scale_rtl_l10n_test.main,
  ),
  ShardSuite(
    'design/wave25_shortcuts_focus_test.dart',
    design_wave25_shortcuts_focus_test.main,
  ),
  ShardSuite(
    'design/wave37_toasts_dialogs_feedback_test.dart',
    design_wave37_toasts_dialogs_feedback_test.main,
  ),
  ShardSuite(
    'design/wave52_focus_shortcuts_reduced_motion_audit_test.dart',
    design_wave52_focus_shortcuts_reduced_motion_audit_test.main,
  ),
  ShardSuite(
    'design/wave65_command_palette_slash_nav_test.dart',
    design_wave65_command_palette_slash_nav_test.main,
  ),
  ShardSuite(
    'design/wave77_color_studio_model_selector_export_test.dart',
    design_wave77_color_studio_model_selector_export_test.main,
  ),
  ShardSuite(
    'design/wave83_mcp_permissions_sandbox_ledger_test.dart',
    design_wave83_mcp_permissions_sandbox_ledger_test.main,
  ),
  ShardSuite(
    'design/workspace_control_alignment_test.dart',
    design_workspace_control_alignment_test.main,
  ),
  ShardSuite(
    'gateway/engine_records_test.dart',
    gateway_engine_records_test.main,
  ),
  ShardSuite(
    'markdown/diagram_svg_scaling_test.dart',
    markdown_diagram_svg_scaling_test.main,
  ),
  ShardSuite(
    'markdown/markdown_parser_scaling_test.dart',
    markdown_markdown_parser_scaling_test.main,
  ),
  ShardSuite(
    'markdown/wave24_editorial_markdown_test.dart',
    markdown_wave24_editorial_markdown_test.main,
  ),
  ShardSuite(
    'perf/single_pass_streaming_test.dart',
    perf_single_pass_streaming_test.main,
  ),
  ShardSuite(
    'platform/host_action_l10n_suite.dart',
    platform_host_action_l10n_suite.main,
  ),
  ShardSuite(
    'search/wave29_editorial_search_test.dart',
    search_wave29_editorial_search_test.main,
  ),
  ShardSuite(
    'settings/settings_mcp_dirty_test.dart',
    settings_settings_mcp_dirty_test.main,
  ),
  ShardSuite(
    'settings/settings_search_focus_test.dart',
    settings_settings_search_focus_test.main,
  ),
  ShardSuite(
    'settings/wave17_settings_studio_vsync_test.dart',
    settings_wave17_settings_studio_vsync_test.main,
  ),
  ShardSuite(
    'settings/wave72_settings_appearance_safety_data_test.dart',
    settings_wave72_settings_appearance_safety_data_test.main,
  ),
  ShardSuite(
    'shell/engine_event_controller_test.dart',
    shell_engine_event_controller_test.main,
  ),
  ShardSuite(
    'shell/sheets_drawers_responsive_alignment_test.dart',
    shell_sheets_drawers_responsive_alignment_test.main,
  ),
  ShardSuite(
    'shell/shell_settings_chat_nav_test.dart',
    shell_shell_settings_chat_nav_test.main,
  ),
  ShardSuite(
    'shell/shell_threads_titles_test.dart',
    shell_shell_threads_titles_test.main,
  ),
  ShardSuite(
    'shell/wave21_onboarding_redesign_test.dart',
    shell_wave21_onboarding_redesign_test.main,
  ),
  ShardSuite(
    'shell/wave45_onboarding_welcome_redesign_test.dart',
    shell_wave45_onboarding_welcome_redesign_test.main,
  ),
  ShardSuite(
    'shell/wave60_window_chrome_split_pane_resize_test.dart',
    shell_wave60_window_chrome_split_pane_resize_test.main,
  ),
  ShardSuite(
    'studio/wave58_studio_comparison_telemetry_test.dart',
    studio_wave58_studio_comparison_telemetry_test.main,
  ),
  ShardSuite(
    'conversation_surface_alignment_test.dart',
    conversation_surface_alignment_test.main,
  ),
];

void main() => runShard(shard3Suites);
