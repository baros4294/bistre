import '../assistants/wave48_assistant_editor_redesign_test.dart' as s01;
import '../bridge/render_projection_bin_test.dart' as s02;
import '../chat/chat_compaction_directives_test.dart' as s03;
import '../chat/chat_metrics_grounding_test.dart' as s04;
import '../chat/chat_voice_media_test.dart' as s05;
import '../chat/ime_bidi_l10n_test.dart' as s06;
import '../chat/ui_rework_part2_test.dart' as s07;
import '../chat/wave15_voice_attachments_toasts_motion_test.dart' as s08;
import '../chat/wave35_attachment_lightbox_vsync_test.dart' as s09;
import '../chat/wave44_chat_reading_stream_vsync_test.dart' as s10;
import '../chat/wave50_context_memory_editorial_test.dart' as s11;
import '../chat/wave73_composer_voice_draft_kinetics_test.dart' as s12;
import '../chrome_keyboard_navigation_test.dart' as s48;
import '../design/anti_slop_ui_guard_test.dart' as s13;
import '../design/demo_pointer_overlay_test.dart' as s14;
import '../design/design_tokens_docs_suite.dart' as s15;
import '../design/live_status_announcer_suite.dart' as s16;
import '../design/perceptual_color_audit_regression_test.dart' as s17;
import '../design/sidebar_assistant_search_alignment_test.dart' as s18;
import '../design/vsync_transitions_reduced_motion_test.dart' as s19;
import '../design/wave32_iconography_craft_test.dart' as s20;
import '../design/wave40_shortcuts_palette_focus_test.dart' as s21;
import '../design/wave56_micro_interaction_physics_test.dart' as s22;
import '../design/wave74_shortcuts_focus_split_pane_test.dart' as s23;
import '../design/wave80_onboarding_empty_canvas_recovery_test.dart' as s24;
import '../design/wave86_assistant_studio_automations_ledger_test.dart' as s25;
import '../feed_reveal_nav_rail_test.dart' as s26;
import '../l10n/clock_format_test.dart' as s27;
import '../markdown/markdown_edge_cases_test.dart' as s28;
import '../markdown/markdown_selection_copy_test.dart' as s29;
import '../markdown/wave69_code_blocks_tables_terminal_test.dart' as s30;
import '../markdown_surface_alignment_test.dart' as s49;
import '../overlays_lightbox_timeline_alignment_test.dart' as s51;
import '../perf/widget_perf_defects_test.dart' as s31;
import '../search/inline_find_global_test.dart' as s32;
import '../search/wave71_editorial_search_pins_taxonomy_test.dart' as s33;
import '../settings/model_catalog_fill_test.dart' as s47;
import '../settings/settings_editorial_surfaces_test.dart' as s34;
import '../settings/settings_providers_status_test.dart' as s35;
import '../settings/settings_ui_parity_test.dart' as s36;
import '../settings/wave53_diagnostics_storage_ledger_test.dart' as s37;
import '../shell/binary_thin_shell_test.dart' as s38;
import '../shell/lazy_boot_idle_eviction_test.dart' as s39;
import '../shell/shell_mobile_nav_test.dart' as s40;
import '../shell/shell_state_reducer_test.dart' as s41;
import '../shell/sidebar_chat_layout_sync_test.dart' as s46;
import '../shell/thread_snapshot_and_cache_test.dart' as s42;
import '../shell/wave30_assistant_mcp_redesign_test.dart' as s43;
import '../shell/wave54_mobile_tablet_ergonomics_test.dart' as s44;
import '../shell_layout_alignment_test.dart' as s50;
import '../studio/studio_subagents_editorial_test.dart' as s45;
import 'shard_harness.dart';

/// Balanced Flutter test shard 1 (51 suites).
const List<ShardSuite> shard1Suites = <ShardSuite>[
  ShardSuite('chrome_keyboard_navigation_test.dart', s48.main),
  ShardSuite('assistants/wave48_assistant_editor_redesign_test.dart', s01.main),
  ShardSuite('bridge/render_projection_bin_test.dart', s02.main),
  ShardSuite('chat/chat_compaction_directives_test.dart', s03.main),
  ShardSuite('chat/chat_metrics_grounding_test.dart', s04.main),
  ShardSuite('chat/chat_voice_media_test.dart', s05.main),
  ShardSuite('chat/ime_bidi_l10n_test.dart', s06.main),
  ShardSuite('chat/ui_rework_part2_test.dart', s07.main),
  ShardSuite('chat/wave15_voice_attachments_toasts_motion_test.dart', s08.main),
  ShardSuite('chat/wave35_attachment_lightbox_vsync_test.dart', s09.main),
  ShardSuite('chat/wave44_chat_reading_stream_vsync_test.dart', s10.main),
  ShardSuite('chat/wave50_context_memory_editorial_test.dart', s11.main),
  ShardSuite('chat/wave73_composer_voice_draft_kinetics_test.dart', s12.main),
  ShardSuite('design/anti_slop_ui_guard_test.dart', s13.main),
  ShardSuite('design/demo_pointer_overlay_test.dart', s14.main),
  ShardSuite('design/design_tokens_docs_suite.dart', s15.main),
  ShardSuite('design/live_status_announcer_suite.dart', s16.main),
  ShardSuite('design/perceptual_color_audit_regression_test.dart', s17.main),
  ShardSuite('design/sidebar_assistant_search_alignment_test.dart', s18.main),
  ShardSuite('design/vsync_transitions_reduced_motion_test.dart', s19.main),
  ShardSuite('design/wave32_iconography_craft_test.dart', s20.main),
  ShardSuite('design/wave40_shortcuts_palette_focus_test.dart', s21.main),
  ShardSuite('design/wave56_micro_interaction_physics_test.dart', s22.main),
  ShardSuite('design/wave74_shortcuts_focus_split_pane_test.dart', s23.main),
  ShardSuite(
    'design/wave80_onboarding_empty_canvas_recovery_test.dart',
    s24.main,
  ),
  ShardSuite(
    'design/wave86_assistant_studio_automations_ledger_test.dart',
    s25.main,
  ),
  ShardSuite('feed_reveal_nav_rail_test.dart', s26.main),
  ShardSuite('l10n/clock_format_test.dart', s27.main),
  ShardSuite('markdown/markdown_edge_cases_test.dart', s28.main),
  ShardSuite('markdown/markdown_selection_copy_test.dart', s29.main),
  ShardSuite('markdown/wave69_code_blocks_tables_terminal_test.dart', s30.main),
  ShardSuite('markdown_surface_alignment_test.dart', s49.main),
  ShardSuite('overlays_lightbox_timeline_alignment_test.dart', s51.main),
  ShardSuite('perf/widget_perf_defects_test.dart', s31.main),
  ShardSuite('search/inline_find_global_test.dart', s32.main),
  ShardSuite(
    'search/wave71_editorial_search_pins_taxonomy_test.dart',
    s33.main,
  ),
  ShardSuite('settings/model_catalog_fill_test.dart', s47.main),
  ShardSuite('settings/settings_editorial_surfaces_test.dart', s34.main),
  ShardSuite('settings/settings_providers_status_test.dart', s35.main),
  ShardSuite('settings/settings_ui_parity_test.dart', s36.main),
  ShardSuite('settings/wave53_diagnostics_storage_ledger_test.dart', s37.main),
  ShardSuite('shell/binary_thin_shell_test.dart', s38.main),
  ShardSuite('shell/lazy_boot_idle_eviction_test.dart', s39.main),
  ShardSuite('shell/shell_mobile_nav_test.dart', s40.main),
  ShardSuite('shell/shell_state_reducer_test.dart', s41.main),
  ShardSuite('shell/sidebar_chat_layout_sync_test.dart', s46.main),
  ShardSuite('shell/thread_snapshot_and_cache_test.dart', s42.main),
  ShardSuite('shell/wave30_assistant_mcp_redesign_test.dart', s43.main),
  ShardSuite('shell/wave54_mobile_tablet_ergonomics_test.dart', s44.main),
  ShardSuite('shell_layout_alignment_test.dart', s50.main),
  ShardSuite('studio/studio_subagents_editorial_test.dart', s45.main),
];

void main() => runShard(shard1Suites);
