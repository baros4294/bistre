import '../assistants/wave48_assistant_editor_redesign_test.dart'
    as assistants_wave48_assistant_editor_redesign_test;
import '../bridge/render_projection_bin_test.dart'
    as bridge_render_projection_bin_test;
import '../chat/chat_compaction_directives_test.dart'
    as chat_chat_compaction_directives_test;
import '../chat/chat_metrics_grounding_test.dart'
    as chat_chat_metrics_grounding_test;
import '../chat/chat_voice_media_test.dart' as chat_chat_voice_media_test;
import '../chat/ime_bidi_l10n_test.dart' as chat_ime_bidi_l10n_test;
import '../chat/ui_rework_part2_test.dart' as chat_ui_rework_part2_test;
import '../chat/wave15_voice_attachments_toasts_motion_test.dart'
    as chat_wave15_voice_attachments_toasts_motion_test;
import '../chat/wave35_attachment_lightbox_vsync_test.dart'
    as chat_wave35_attachment_lightbox_vsync_test;
import '../chat/wave44_chat_reading_stream_vsync_test.dart'
    as chat_wave44_chat_reading_stream_vsync_test;
import '../chat/wave50_context_memory_editorial_test.dart'
    as chat_wave50_context_memory_editorial_test;
import '../chat/wave73_composer_voice_draft_kinetics_test.dart'
    as chat_wave73_composer_voice_draft_kinetics_test;
import '../chrome_keyboard_navigation_test.dart'
    as chrome_keyboard_navigation_test;
import '../design/anti_slop_ui_guard_test.dart'
    as design_anti_slop_ui_guard_test;
import '../design/demo_pointer_overlay_test.dart'
    as design_demo_pointer_overlay_test;
import '../design/design_tokens_docs_suite.dart'
    as design_design_tokens_docs_suite;
import '../design/live_status_announcer_suite.dart'
    as design_live_status_announcer_suite;
import '../design/perceptual_color_audit_regression_test.dart'
    as design_perceptual_color_audit_regression_test;
import '../design/sidebar_assistant_search_alignment_test.dart'
    as design_sidebar_assistant_search_alignment_test;
import '../design/vsync_transitions_reduced_motion_test.dart'
    as design_vsync_transitions_reduced_motion_test;
import '../design/wave32_iconography_craft_test.dart'
    as design_wave32_iconography_craft_test;
import '../design/wave40_shortcuts_palette_focus_test.dart'
    as design_wave40_shortcuts_palette_focus_test;
import '../design/wave56_micro_interaction_physics_test.dart'
    as design_wave56_micro_interaction_physics_test;
import '../design/wave74_shortcuts_focus_split_pane_test.dart'
    as design_wave74_shortcuts_focus_split_pane_test;
import '../design/wave80_onboarding_empty_canvas_recovery_test.dart'
    as design_wave80_onboarding_empty_canvas_recovery_test;
import '../design/wave86_assistant_studio_automations_ledger_test.dart'
    as design_wave86_assistant_studio_automations_ledger_test;
import '../feed_reveal_nav_rail_test.dart' as feed_reveal_nav_rail_test;
import '../l10n/clock_format_test.dart' as l10n_clock_format_test;
import '../markdown/markdown_edge_cases_test.dart'
    as markdown_markdown_edge_cases_test;
import '../markdown/markdown_selection_copy_test.dart'
    as markdown_markdown_selection_copy_test;
import '../markdown/wave69_code_blocks_tables_terminal_test.dart'
    as markdown_wave69_code_blocks_tables_terminal_test;
import '../markdown_surface_alignment_test.dart'
    as markdown_surface_alignment_test;
import '../perf/widget_perf_defects_test.dart' as perf_widget_perf_defects_test;
import '../search/inline_find_global_test.dart'
    as search_inline_find_global_test;
import '../search/wave71_editorial_search_pins_taxonomy_test.dart'
    as search_wave71_editorial_search_pins_taxonomy_test;
import '../settings/model_catalog_fill_test.dart'
    as settings_model_catalog_fill_test;
import '../settings/settings_editorial_surfaces_test.dart'
    as settings_settings_editorial_surfaces_test;
import '../settings/settings_providers_status_test.dart'
    as settings_settings_providers_status_test;
import '../settings/settings_ui_parity_test.dart'
    as settings_settings_ui_parity_test;
import '../settings/wave53_diagnostics_storage_ledger_test.dart'
    as settings_wave53_diagnostics_storage_ledger_test;
import '../shell/binary_thin_shell_test.dart' as shell_binary_thin_shell_test;
import '../shell/lazy_boot_idle_eviction_test.dart'
    as shell_lazy_boot_idle_eviction_test;
import '../shell/shell_mobile_nav_test.dart' as shell_shell_mobile_nav_test;
import '../shell/shell_state_reducer_test.dart'
    as shell_shell_state_reducer_test;
import '../shell/sidebar_chat_layout_sync_test.dart'
    as shell_sidebar_chat_layout_sync_test;
import '../shell/thread_snapshot_and_cache_test.dart'
    as shell_thread_snapshot_and_cache_test;
import '../shell/wave30_assistant_mcp_redesign_test.dart'
    as shell_wave30_assistant_mcp_redesign_test;
import '../shell/wave54_mobile_tablet_ergonomics_test.dart'
    as shell_wave54_mobile_tablet_ergonomics_test;
import '../shell_layout_alignment_test.dart' as shell_layout_alignment_test;
import '../studio/studio_subagents_editorial_test.dart'
    as studio_studio_subagents_editorial_test;
import 'shard_harness.dart';

/// Balanced Flutter test shard 1 (50 suites).
const List<ShardSuite> shard1Suites = <ShardSuite>[
  ShardSuite(
    'chrome_keyboard_navigation_test.dart',
    chrome_keyboard_navigation_test.main,
  ),
  ShardSuite(
    'assistants/wave48_assistant_editor_redesign_test.dart',
    assistants_wave48_assistant_editor_redesign_test.main,
  ),
  ShardSuite(
    'bridge/render_projection_bin_test.dart',
    bridge_render_projection_bin_test.main,
  ),
  ShardSuite(
    'chat/chat_compaction_directives_test.dart',
    chat_chat_compaction_directives_test.main,
  ),
  ShardSuite(
    'chat/chat_metrics_grounding_test.dart',
    chat_chat_metrics_grounding_test.main,
  ),
  ShardSuite(
    'chat/chat_voice_media_test.dart',
    chat_chat_voice_media_test.main,
  ),
  ShardSuite('chat/ime_bidi_l10n_test.dart', chat_ime_bidi_l10n_test.main),
  ShardSuite('chat/ui_rework_part2_test.dart', chat_ui_rework_part2_test.main),
  ShardSuite(
    'chat/wave15_voice_attachments_toasts_motion_test.dart',
    chat_wave15_voice_attachments_toasts_motion_test.main,
  ),
  ShardSuite(
    'chat/wave35_attachment_lightbox_vsync_test.dart',
    chat_wave35_attachment_lightbox_vsync_test.main,
  ),
  ShardSuite(
    'chat/wave44_chat_reading_stream_vsync_test.dart',
    chat_wave44_chat_reading_stream_vsync_test.main,
  ),
  ShardSuite(
    'chat/wave50_context_memory_editorial_test.dart',
    chat_wave50_context_memory_editorial_test.main,
  ),
  ShardSuite(
    'chat/wave73_composer_voice_draft_kinetics_test.dart',
    chat_wave73_composer_voice_draft_kinetics_test.main,
  ),
  ShardSuite(
    'design/anti_slop_ui_guard_test.dart',
    design_anti_slop_ui_guard_test.main,
  ),
  ShardSuite(
    'design/demo_pointer_overlay_test.dart',
    design_demo_pointer_overlay_test.main,
  ),
  ShardSuite(
    'design/design_tokens_docs_suite.dart',
    design_design_tokens_docs_suite.main,
  ),
  ShardSuite(
    'design/live_status_announcer_suite.dart',
    design_live_status_announcer_suite.main,
  ),
  ShardSuite(
    'design/perceptual_color_audit_regression_test.dart',
    design_perceptual_color_audit_regression_test.main,
  ),
  ShardSuite(
    'design/sidebar_assistant_search_alignment_test.dart',
    design_sidebar_assistant_search_alignment_test.main,
  ),
  ShardSuite(
    'design/vsync_transitions_reduced_motion_test.dart',
    design_vsync_transitions_reduced_motion_test.main,
  ),
  ShardSuite(
    'design/wave32_iconography_craft_test.dart',
    design_wave32_iconography_craft_test.main,
  ),
  ShardSuite(
    'design/wave40_shortcuts_palette_focus_test.dart',
    design_wave40_shortcuts_palette_focus_test.main,
  ),
  ShardSuite(
    'design/wave56_micro_interaction_physics_test.dart',
    design_wave56_micro_interaction_physics_test.main,
  ),
  ShardSuite(
    'design/wave74_shortcuts_focus_split_pane_test.dart',
    design_wave74_shortcuts_focus_split_pane_test.main,
  ),
  ShardSuite(
    'design/wave80_onboarding_empty_canvas_recovery_test.dart',
    design_wave80_onboarding_empty_canvas_recovery_test.main,
  ),
  ShardSuite(
    'design/wave86_assistant_studio_automations_ledger_test.dart',
    design_wave86_assistant_studio_automations_ledger_test.main,
  ),
  ShardSuite('feed_reveal_nav_rail_test.dart', feed_reveal_nav_rail_test.main),
  ShardSuite('l10n/clock_format_test.dart', l10n_clock_format_test.main),
  ShardSuite(
    'markdown/markdown_edge_cases_test.dart',
    markdown_markdown_edge_cases_test.main,
  ),
  ShardSuite(
    'markdown/markdown_selection_copy_test.dart',
    markdown_markdown_selection_copy_test.main,
  ),
  ShardSuite(
    'markdown/wave69_code_blocks_tables_terminal_test.dart',
    markdown_wave69_code_blocks_tables_terminal_test.main,
  ),
  ShardSuite(
    'markdown_surface_alignment_test.dart',
    markdown_surface_alignment_test.main,
  ),
  ShardSuite(
    'perf/widget_perf_defects_test.dart',
    perf_widget_perf_defects_test.main,
  ),
  ShardSuite(
    'search/inline_find_global_test.dart',
    search_inline_find_global_test.main,
  ),
  ShardSuite(
    'search/wave71_editorial_search_pins_taxonomy_test.dart',
    search_wave71_editorial_search_pins_taxonomy_test.main,
  ),
  ShardSuite(
    'settings/model_catalog_fill_test.dart',
    settings_model_catalog_fill_test.main,
  ),
  ShardSuite(
    'settings/settings_editorial_surfaces_test.dart',
    settings_settings_editorial_surfaces_test.main,
  ),
  ShardSuite(
    'settings/settings_providers_status_test.dart',
    settings_settings_providers_status_test.main,
  ),
  ShardSuite(
    'settings/settings_ui_parity_test.dart',
    settings_settings_ui_parity_test.main,
  ),
  ShardSuite(
    'settings/wave53_diagnostics_storage_ledger_test.dart',
    settings_wave53_diagnostics_storage_ledger_test.main,
  ),
  ShardSuite(
    'shell/binary_thin_shell_test.dart',
    shell_binary_thin_shell_test.main,
  ),
  ShardSuite(
    'shell/lazy_boot_idle_eviction_test.dart',
    shell_lazy_boot_idle_eviction_test.main,
  ),
  ShardSuite(
    'shell/shell_mobile_nav_test.dart',
    shell_shell_mobile_nav_test.main,
  ),
  ShardSuite(
    'shell/shell_state_reducer_test.dart',
    shell_shell_state_reducer_test.main,
  ),
  ShardSuite(
    'shell/sidebar_chat_layout_sync_test.dart',
    shell_sidebar_chat_layout_sync_test.main,
  ),
  ShardSuite(
    'shell/thread_snapshot_and_cache_test.dart',
    shell_thread_snapshot_and_cache_test.main,
  ),
  ShardSuite(
    'shell/wave30_assistant_mcp_redesign_test.dart',
    shell_wave30_assistant_mcp_redesign_test.main,
  ),
  ShardSuite(
    'shell/wave54_mobile_tablet_ergonomics_test.dart',
    shell_wave54_mobile_tablet_ergonomics_test.main,
  ),
  ShardSuite(
    'shell_layout_alignment_test.dart',
    shell_layout_alignment_test.main,
  ),
  ShardSuite(
    'studio/studio_subagents_editorial_test.dart',
    studio_studio_subagents_editorial_test.main,
  ),
];

void main() => runShard(shard1Suites);
