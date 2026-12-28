import '../chat/branch_compare_canvas_test.dart' as s18;
import '../chat/chat_compaction_directives_test.dart' as s08;
import '../chat/chat_streaming_perf_test.dart' as s07;
import '../chat/chat_timeline_test.dart' as s05;
import '../chat/context_breakdown_skills_suite.dart' as s12;
import '../chat/home_composer_redesign_motion_test.dart' as s19;
import '../chat/living_folio_context_todo_test.dart' as s13;
import '../chat/ui_rework_part2_test.dart' as s14;
import '../chat/wave22_diff_review_workbench_test.dart' as s21;
import '../chat/wave28_context_ring_inspector_test.dart' as s25;
import '../chat/wave41_code_diff_syntax_redesign_test.dart' as s27;
import '../chat/wave42_tool_approval_queue_subagent_test.dart' as s29;
import '../chat/wave4b_rich_content_cards_test.dart' as s16;
import '../chat/wave4c_composer_chrome_polish_test.dart' as s17;
import '../chat/wave50_context_memory_editorial_test.dart' as s30;
import '../chat/wave73_composer_voice_draft_kinetics_test.dart' as s43;
import '../chat/wave79_gallery_lightbox_audio_file_craft_test.dart' as s47;
import '../chat/wave81_branch_tree_diff_compare_craft_test.dart' as s50;
import '../design/anti_slop_ui_guard_test.dart' as s23;
import '../design/color_studio_selectors_alignment_test.dart' as s61;
import '../design/contrast_copy_avatar_regression_test.dart' as s62;
import '../design/keyboard_focus_semantics_audit_test.dart' as s58;
import '../design/perceptual_color_audit_regression_test.dart' as s57;
import '../design/rtl_primitives_telemetry_formatters_test.dart' as s64;
import '../design/typography_text_scale_rtl_l10n_test.dart' as s59;
import '../design/utilitarian_motion_conformance_test.dart' as s65;
import '../design/wave36_architectural_switch_test.dart' as s26;
import '../design/wave37_toasts_dialogs_feedback_test.dart' as s33;
import '../design/wave51_errors_offline_empty_skeleton_test.dart' as s34;
import '../design/wave52_focus_shortcuts_reduced_motion_audit_test.dart' as s32;
import '../design/wave55_presets_hc_bidi_audit_test.dart' as s35;
import '../design/wave62_day_theme_recessed_well_test.dart' as s38;
import '../design/wave65_command_palette_slash_nav_test.dart' as s39;
import '../design/wave68_onboarding_empty_error_states_test.dart' as s41;
import '../design/wave76_chrome_sheets_toast_kinetics_test.dart' as s45;
import '../design/wave77_color_studio_model_selector_export_test.dart' as s46;
import '../design/wave78_prompt_slash_attachments_tool_trace_test.dart' as s48;
import '../design/wave80_onboarding_empty_canvas_recovery_test.dart' as s49;
import '../design/wave82_memory_ledger_pinboard_craft_test.dart' as s51;
import '../design/wave83_mcp_permissions_sandbox_ledger_test.dart' as s52;
import '../design/wave85_perceptual_color_system_test.dart' as s54;
import '../design/wave86_assistant_studio_automations_ledger_test.dart' as s55;
import '../design/widget_architecture_simplification_test.dart' as s60;
import '../feed_paging_test.dart' as s04;
import '../feed_reveal_nav_rail_test.dart' as s10;
import '../markdown/markdown_code_attachment_alignment_test.dart' as s56;
import '../markdown/markdown_parser_scaling_test.dart' as s02;
import '../markdown/markdown_selection_copy_test.dart' as s01;
import '../markdown/wave61_diagram_citation_craft_test.dart' as s37;
import '../markdown/wave69_code_blocks_tables_terminal_test.dart' as s42;
import '../markdown/wave75_editorial_math_mermaid_citations_test.dart' as s44;
import '../settings/agent_dialog_rpc_ledger_hardening_test.dart' as s63;
import '../settings/settings_full_width_layout_test.dart' as s22;
import '../settings/settings_providers_test.dart' as s06;
import '../settings/settings_search_focus_test.dart' as s11;
import '../settings/unify_theme_onboarding_selectors_test.dart' as s40;
import '../settings/wave43_editorial_settings_craft_test.dart' as s28;
import '../settings/wave53_diagnostics_storage_ledger_test.dart' as s31;
import '../settings/wave84_settings_shortcuts_diagnostics_about_test.dart'
    as s53;
import '../shell/pasted_attachment_privacy_test.dart' as s03;
import '../shell/shell_mobile_nav_test.dart' as s09;
import '../shell/shell_settings_chat_nav_test.dart' as s15;
import '../studio/studio_subagents_editorial_test.dart' as s20;
import '../studio/wave33_studio_workbench_test.dart' as s24;
import '../studio/wave58_studio_comparison_telemetry_test.dart' as s36;
import '../ui_guards/ui_design_spec_guards_test.dart' as s66;
import 'shard_harness.dart';

/// Balanced Flutter test shard 3 (64 suites, lightweight warmup first).
const List<ShardSuite> shard3Suites = <ShardSuite>[
  ShardSuite('markdown/markdown_selection_copy_test.dart', s01.main),
  ShardSuite('markdown/markdown_parser_scaling_test.dart', s02.main),
  ShardSuite('shell/pasted_attachment_privacy_test.dart', s03.main),
  ShardSuite('feed_paging_test.dart', s04.main),
  ShardSuite('chat/chat_timeline_test.dart', s05.main),
  ShardSuite('settings/settings_providers_test.dart', s06.main),
  ShardSuite('chat/chat_streaming_perf_test.dart', s07.main),
  ShardSuite('chat/chat_compaction_directives_test.dart', s08.main),
  ShardSuite('shell/shell_mobile_nav_test.dart', s09.main),
  ShardSuite('feed_reveal_nav_rail_test.dart', s10.main),
  ShardSuite('settings/settings_search_focus_test.dart', s11.main),
  ShardSuite('chat/context_breakdown_skills_suite.dart', s12.main),
  ShardSuite('chat/living_folio_context_todo_test.dart', s13.main),
  ShardSuite('chat/ui_rework_part2_test.dart', s14.main),
  ShardSuite('shell/shell_settings_chat_nav_test.dart', s15.main),
  ShardSuite('chat/wave4b_rich_content_cards_test.dart', s16.main),
  ShardSuite('chat/wave4c_composer_chrome_polish_test.dart', s17.main),
  ShardSuite('chat/branch_compare_canvas_test.dart', s18.main),
  ShardSuite('chat/home_composer_redesign_motion_test.dart', s19.main),
  ShardSuite('studio/studio_subagents_editorial_test.dart', s20.main),
  ShardSuite('studio/wave33_studio_workbench_test.dart', s24.main),
  ShardSuite('chat/wave22_diff_review_workbench_test.dart', s21.main),
  ShardSuite('settings/settings_full_width_layout_test.dart', s22.main),
  ShardSuite('design/anti_slop_ui_guard_test.dart', s23.main),
  ShardSuite('chat/wave28_context_ring_inspector_test.dart', s25.main),
  ShardSuite('design/wave36_architectural_switch_test.dart', s26.main),
  ShardSuite('chat/wave41_code_diff_syntax_redesign_test.dart', s27.main),
  ShardSuite('chat/wave42_tool_approval_queue_subagent_test.dart', s29.main),
  ShardSuite('settings/wave43_editorial_settings_craft_test.dart', s28.main),
  ShardSuite('design/wave37_toasts_dialogs_feedback_test.dart', s33.main),
  ShardSuite('chat/wave50_context_memory_editorial_test.dart', s30.main),
  ShardSuite('settings/wave53_diagnostics_storage_ledger_test.dart', s31.main),
  ShardSuite(
    'design/wave52_focus_shortcuts_reduced_motion_audit_test.dart',
    s32.main,
  ),
  ShardSuite('design/wave51_errors_offline_empty_skeleton_test.dart', s34.main),
  ShardSuite('design/wave55_presets_hc_bidi_audit_test.dart', s35.main),
  ShardSuite('studio/wave58_studio_comparison_telemetry_test.dart', s36.main),
  ShardSuite('markdown/wave61_diagram_citation_craft_test.dart', s37.main),
  ShardSuite('design/wave62_day_theme_recessed_well_test.dart', s38.main),
  ShardSuite('design/wave65_command_palette_slash_nav_test.dart', s39.main),
  ShardSuite('settings/unify_theme_onboarding_selectors_test.dart', s40.main),
  ShardSuite('design/wave68_onboarding_empty_error_states_test.dart', s41.main),
  ShardSuite('markdown/wave69_code_blocks_tables_terminal_test.dart', s42.main),
  ShardSuite('chat/wave73_composer_voice_draft_kinetics_test.dart', s43.main),
  ShardSuite(
    'markdown/wave75_editorial_math_mermaid_citations_test.dart',
    s44.main,
  ),
  ShardSuite('design/wave76_chrome_sheets_toast_kinetics_test.dart', s45.main),
  ShardSuite(
    'design/wave77_color_studio_model_selector_export_test.dart',
    s46.main,
  ),
  ShardSuite(
    'design/wave78_prompt_slash_attachments_tool_trace_test.dart',
    s48.main,
  ),
  ShardSuite(
    'chat/wave79_gallery_lightbox_audio_file_craft_test.dart',
    s47.main,
  ),
  ShardSuite(
    'design/wave80_onboarding_empty_canvas_recovery_test.dart',
    s49.main,
  ),
  ShardSuite('chat/wave81_branch_tree_diff_compare_craft_test.dart', s50.main),
  ShardSuite('design/wave82_memory_ledger_pinboard_craft_test.dart', s51.main),
  ShardSuite(
    'design/wave83_mcp_permissions_sandbox_ledger_test.dart',
    s52.main,
  ),
  ShardSuite(
    'settings/wave84_settings_shortcuts_diagnostics_about_test.dart',
    s53.main,
  ),
  ShardSuite('design/wave85_perceptual_color_system_test.dart', s54.main),
  ShardSuite(
    'design/wave86_assistant_studio_automations_ledger_test.dart',
    s55.main,
  ),
  ShardSuite('markdown/markdown_code_attachment_alignment_test.dart', s56.main),
  ShardSuite('design/perceptual_color_audit_regression_test.dart', s57.main),
  ShardSuite('design/keyboard_focus_semantics_audit_test.dart', s58.main),
  ShardSuite('design/typography_text_scale_rtl_l10n_test.dart', s59.main),
  ShardSuite('design/widget_architecture_simplification_test.dart', s60.main),
  ShardSuite('design/color_studio_selectors_alignment_test.dart', s61.main),
  ShardSuite('design/contrast_copy_avatar_regression_test.dart', s62.main),
  ShardSuite('settings/agent_dialog_rpc_ledger_hardening_test.dart', s63.main),
  ShardSuite('design/rtl_primitives_telemetry_formatters_test.dart', s64.main),
  ShardSuite('design/utilitarian_motion_conformance_test.dart', s65.main),
  ShardSuite('ui_guards/ui_design_spec_guards_test.dart', s66.main),
];

void main() => runShard(shard3Suites);
