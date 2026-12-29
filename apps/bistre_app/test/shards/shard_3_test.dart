import '../bridge/engine_event_bin_test.dart' as s01;
import '../chat/branch_compare_canvas_test.dart' as s02;
import '../chat/chat_composer_options_test.dart' as s03;
import '../chat/chat_streaming_perf_test.dart' as s04;
import '../chat/context_breakdown_skills_suite.dart' as s05;
import '../chat/passage_overflow_popover_test.dart' as s06;
import '../chat/wave10_banners_popover_composer_test.dart' as s07;
import '../chat/wave22_diff_review_workbench_test.dart' as s08;
import '../chat/wave41_code_diff_syntax_redesign_test.dart' as s09;
import '../chat/wave4b_rich_content_cards_test.dart' as s10;
import '../chat/wave64_attachments_lightbox_context_ring_test.dart' as s11;
import '../chat/wave81_branch_tree_diff_compare_craft_test.dart' as s12;
import '../conversation_surface_alignment_test.dart' as s46;
import '../design/color_studio_selectors_alignment_test.dart' as s13;
import '../design/design_invariants_test.dart' as s14;
import '../design/ink_primitives_sloc_test.dart' as s15;
import '../design/onboarding_empty_error_toast_layout_test.dart' as s16;
import '../design/rtl_primitives_telemetry_formatters_test.dart' as s17;
import '../design/typography_text_scale_rtl_l10n_test.dart' as s18;
import '../design/wave25_shortcuts_focus_test.dart' as s19;
import '../design/wave37_toasts_dialogs_feedback_test.dart' as s20;
import '../design/wave52_focus_shortcuts_reduced_motion_audit_test.dart' as s21;
import '../design/wave65_command_palette_slash_nav_test.dart' as s22;
import '../design/wave77_color_studio_model_selector_export_test.dart' as s23;
import '../design/wave83_mcp_permissions_sandbox_ledger_test.dart' as s24;
import '../design/workspace_control_alignment_test.dart' as s25;
import '../gateway/engine_records_test.dart' as s26;
import '../markdown/diagram_svg_scaling_test.dart' as s27;
import '../markdown/markdown_parser_scaling_test.dart' as s28;
import '../markdown/wave24_editorial_markdown_test.dart' as s29;
import '../perf/single_pass_streaming_test.dart' as s30;
import '../platform/host_action_l10n_suite.dart' as s31;
import '../search/wave29_editorial_search_test.dart' as s32;
import '../settings/settings_agent_ota_test.dart' as s33;
import '../settings/settings_mcp_dirty_test.dart' as s34;
import '../settings/settings_search_focus_test.dart' as s35;
import '../settings/wave17_settings_studio_vsync_test.dart' as s36;
import '../settings/wave72_settings_appearance_safety_data_test.dart' as s37;
import '../settings_secondary_alignment_test.dart' as s47;
import '../shell/engine_event_controller_test.dart' as s38;
import '../shell/sheets_drawers_responsive_alignment_test.dart' as s39;
import '../shell/shell_settings_chat_nav_test.dart' as s40;
import '../shell/shell_threads_titles_test.dart' as s41;
import '../shell/wave21_onboarding_redesign_test.dart' as s42;
import '../shell/wave45_onboarding_welcome_redesign_test.dart' as s43;
import '../shell/wave60_window_chrome_split_pane_resize_test.dart' as s44;
import '../sidebar_helpers_alignment_test.dart' as s47;
import '../studio/wave58_studio_comparison_telemetry_test.dart' as s45;
import 'shard_harness.dart';

/// Balanced Flutter test shard 3 (47 suites).
const List<ShardSuite> shard3Suites = <ShardSuite>[
  // Run before suites calling loadBundledFonts() so Ahem font metrics stay deterministic.
  ShardSuite('settings/settings_agent_ota_test.dart', s33.main),
  ShardSuite('bridge/engine_event_bin_test.dart', s01.main),
  ShardSuite('chat/branch_compare_canvas_test.dart', s02.main),
  ShardSuite('chat/chat_composer_options_test.dart', s03.main),
  ShardSuite('chat/chat_streaming_perf_test.dart', s04.main),
  ShardSuite('chat/context_breakdown_skills_suite.dart', s05.main),
  ShardSuite('chat/passage_overflow_popover_test.dart', s06.main),
  ShardSuite('chat/wave10_banners_popover_composer_test.dart', s07.main),
  ShardSuite('chat/wave22_diff_review_workbench_test.dart', s08.main),
  ShardSuite('chat/wave41_code_diff_syntax_redesign_test.dart', s09.main),
  ShardSuite('chat/wave4b_rich_content_cards_test.dart', s10.main),
  ShardSuite(
    'chat/wave64_attachments_lightbox_context_ring_test.dart',
    s11.main,
  ),
  ShardSuite('chat/wave81_branch_tree_diff_compare_craft_test.dart', s12.main),
  ShardSuite('design/color_studio_selectors_alignment_test.dart', s13.main),
  ShardSuite('design/design_invariants_test.dart', s14.main),
  ShardSuite('design/ink_primitives_sloc_test.dart', s15.main),
  ShardSuite('design/onboarding_empty_error_toast_layout_test.dart', s16.main),
  ShardSuite('design/rtl_primitives_telemetry_formatters_test.dart', s17.main),
  ShardSuite('design/typography_text_scale_rtl_l10n_test.dart', s18.main),
  ShardSuite('design/wave25_shortcuts_focus_test.dart', s19.main),
  ShardSuite('design/wave37_toasts_dialogs_feedback_test.dart', s20.main),
  ShardSuite(
    'design/wave52_focus_shortcuts_reduced_motion_audit_test.dart',
    s21.main,
  ),
  ShardSuite('design/wave65_command_palette_slash_nav_test.dart', s22.main),
  ShardSuite(
    'design/wave77_color_studio_model_selector_export_test.dart',
    s23.main,
  ),
  ShardSuite(
    'design/wave83_mcp_permissions_sandbox_ledger_test.dart',
    s24.main,
  ),
  ShardSuite('design/workspace_control_alignment_test.dart', s25.main),
  ShardSuite('gateway/engine_records_test.dart', s26.main),
  ShardSuite('markdown/diagram_svg_scaling_test.dart', s27.main),
  ShardSuite('markdown/markdown_parser_scaling_test.dart', s28.main),
  ShardSuite('markdown/wave24_editorial_markdown_test.dart', s29.main),
  ShardSuite('perf/single_pass_streaming_test.dart', s30.main),
  ShardSuite('platform/host_action_l10n_suite.dart', s31.main),
  ShardSuite('search/wave29_editorial_search_test.dart', s32.main),
  ShardSuite('settings/settings_mcp_dirty_test.dart', s34.main),
  ShardSuite('settings/settings_search_focus_test.dart', s35.main),
  ShardSuite('settings/wave17_settings_studio_vsync_test.dart', s36.main),
  ShardSuite(
    'settings/wave72_settings_appearance_safety_data_test.dart',
    s37.main,
  ),
  ShardSuite('shell/engine_event_controller_test.dart', s38.main),
  ShardSuite('shell/sheets_drawers_responsive_alignment_test.dart', s39.main),
  ShardSuite('shell/shell_settings_chat_nav_test.dart', s40.main),
  ShardSuite('shell/shell_threads_titles_test.dart', s41.main),
  ShardSuite('shell/wave21_onboarding_redesign_test.dart', s42.main),
  ShardSuite('shell/wave45_onboarding_welcome_redesign_test.dart', s43.main),
  ShardSuite(
    'shell/wave60_window_chrome_split_pane_resize_test.dart',
    s44.main,
  ),
  ShardSuite('sidebar_helpers_alignment_test.dart', s47.main),
  ShardSuite('studio/wave58_studio_comparison_telemetry_test.dart', s45.main),
  ShardSuite('conversation_surface_alignment_test.dart', s46.main),
  ShardSuite('settings_secondary_alignment_test.dart', s47.main),
];

void main() => runShard(shard3Suites);
