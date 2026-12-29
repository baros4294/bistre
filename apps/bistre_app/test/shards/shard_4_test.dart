import '../bridge/history_bin_test.dart' as bridge_history_bin_test;
import '../chat/chat_actions_compaction_test.dart'
    as chat_chat_actions_compaction_test;
import '../chat/chat_inline_edit_menu_test.dart'
    as chat_chat_inline_edit_menu_test;
import '../chat/chat_timeline_test.dart' as chat_chat_timeline_test;
import '../chat/home_composer_redesign_motion_test.dart'
    as chat_home_composer_redesign_motion_test;
import '../chat/turn_rewind_test.dart' as chat_turn_rewind_test;
import '../chat/wave13_reading_stream_test.dart'
    as chat_wave13_reading_stream_test;
import '../chat/wave28_context_ring_inspector_test.dart'
    as chat_wave28_context_ring_inspector_test;
import '../chat/wave42_tool_approval_queue_subagent_test.dart'
    as chat_wave42_tool_approval_queue_subagent_test;
import '../chat/wave4c_composer_chrome_polish_test.dart'
    as chat_wave4c_composer_chrome_polish_test;
import '../chat/wave66_branch_compare_export_test.dart'
    as chat_wave66_branch_compare_export_test;
import '../design/alignment_primitives_vertical_rows_test.dart'
    as design_alignment_primitives_vertical_rows_test;
import '../design/contrast_copy_avatar_regression_test.dart'
    as design_contrast_copy_avatar_regression_test;
import '../design/design_theme_motion_test.dart'
    as design_design_theme_motion_test;
import '../design/keyboard_focus_semantics_audit_test.dart'
    as design_keyboard_focus_semantics_audit_test;
import '../design/motion_conformance_test.dart'
    as design_motion_conformance_test;
import '../design/overlay_focus_trap_test.dart'
    as design_overlay_focus_trap_test;
import '../design/sibling_action_row_semantics_test.dart'
    as design_sibling_action_row_semantics_test;
import '../design/wave26_empty_loading_craft_test.dart'
    as design_wave26_empty_loading_craft_test;
import '../design/wave39_model_provider_selector_test.dart'
    as design_wave39_model_provider_selector_test;
import '../design/wave55_presets_hc_bidi_audit_test.dart'
    as design_wave55_presets_hc_bidi_audit_test;
import '../design/wave68_onboarding_empty_error_states_test.dart'
    as design_wave68_onboarding_empty_error_states_test;
import '../design/wave78_prompt_slash_attachments_tool_trace_test.dart'
    as design_wave78_prompt_slash_attachments_tool_trace_test;
import '../design/wave85_perceptual_color_system_test.dart'
    as design_wave85_perceptual_color_system_test;
import '../feed_paging_test.dart' as feed_paging_test;
import '../ffi_roundtrip_test.dart' as ffi_roundtrip_test;
import '../gateway/recording_stub_gateway_test.dart'
    as gateway_recording_stub_gateway_test;
import '../markdown/markdown_code_attachment_alignment_test.dart'
    as markdown_markdown_code_attachment_alignment_test;
import '../markdown/markdown_preprocessing_semantics_test.dart'
    as markdown_markdown_preprocessing_semantics_test;
import '../markdown/wave61_diagram_citation_craft_test.dart'
    as markdown_wave61_diagram_citation_craft_test;
import '../perf/ui_frame_jank_trace_test.dart' as perf_ui_frame_jank_trace_test;
import '../platform/desktop_self_test_test.dart'
    as platform_desktop_self_test_test;
import '../platform/windows_audio_contract_test.dart'
    as platform_windows_audio_contract_test;
import '../search/wave49_search_typography_test.dart'
    as search_wave49_search_typography_test;
import '../settings/settings_display_prefs_test.dart'
    as settings_settings_display_prefs_test;
import '../settings/settings_ota_updates_test.dart'
    as settings_settings_ota_updates_test;
import '../settings/settings_shortcuts_models_test.dart'
    as settings_settings_shortcuts_models_test;
import '../settings/wave43_editorial_settings_craft_test.dart'
    as settings_wave43_editorial_settings_craft_test;
import '../settings/wave84_settings_shortcuts_diagnostics_about_test.dart'
    as settings_wave84_settings_shortcuts_diagnostics_about_test;
import '../shell/folio_controller_sloc_test.dart'
    as shell_folio_controller_sloc_test;
import '../shell/shell_lifecycle_threads_test.dart'
    as shell_shell_lifecycle_threads_test;
import '../shell/shell_sidebar_tabs_test.dart' as shell_shell_sidebar_tabs_test;
import '../shell/thread_controller_sloc_test.dart'
    as shell_thread_controller_sloc_test;
import '../shell/wave27_mobile_nav_sheets_test.dart'
    as shell_wave27_mobile_nav_sheets_test;
import '../shell/wave46_export_bookmarks_schedules_test.dart'
    as shell_wave46_export_bookmarks_schedules_test;
import '../shell/wave70_assistant_memory_schedules_bookmarks_test.dart'
    as shell_wave70_assistant_memory_schedules_bookmarks_test;
import '../ui_guards/ui_design_spec_guards_test.dart'
    as ui_guards_ui_design_spec_guards_test;
import 'shard_harness.dart';

/// Balanced Flutter test shard 4 (47 suites (including tagged `ffi` round-trip)).
const List<ShardSuite> shard4Suites = <ShardSuite>[
  ShardSuite('bridge/history_bin_test.dart', bridge_history_bin_test.main),
  ShardSuite(
    'chat/chat_actions_compaction_test.dart',
    chat_chat_actions_compaction_test.main,
  ),
  ShardSuite(
    'chat/chat_inline_edit_menu_test.dart',
    chat_chat_inline_edit_menu_test.main,
  ),
  ShardSuite('chat/chat_timeline_test.dart', chat_chat_timeline_test.main),
  ShardSuite(
    'chat/home_composer_redesign_motion_test.dart',
    chat_home_composer_redesign_motion_test.main,
  ),
  ShardSuite('chat/turn_rewind_test.dart', chat_turn_rewind_test.main),
  ShardSuite(
    'chat/wave13_reading_stream_test.dart',
    chat_wave13_reading_stream_test.main,
  ),
  ShardSuite(
    'chat/wave28_context_ring_inspector_test.dart',
    chat_wave28_context_ring_inspector_test.main,
  ),
  ShardSuite(
    'chat/wave42_tool_approval_queue_subagent_test.dart',
    chat_wave42_tool_approval_queue_subagent_test.main,
  ),
  ShardSuite(
    'chat/wave4c_composer_chrome_polish_test.dart',
    chat_wave4c_composer_chrome_polish_test.main,
  ),
  ShardSuite(
    'chat/wave66_branch_compare_export_test.dart',
    chat_wave66_branch_compare_export_test.main,
  ),
  ShardSuite(
    'design/alignment_primitives_vertical_rows_test.dart',
    design_alignment_primitives_vertical_rows_test.main,
  ),
  ShardSuite(
    'design/contrast_copy_avatar_regression_test.dart',
    design_contrast_copy_avatar_regression_test.main,
  ),
  ShardSuite(
    'design/design_theme_motion_test.dart',
    design_design_theme_motion_test.main,
  ),
  ShardSuite(
    'design/keyboard_focus_semantics_audit_test.dart',
    design_keyboard_focus_semantics_audit_test.main,
  ),
  ShardSuite(
    'design/overlay_focus_trap_test.dart',
    design_overlay_focus_trap_test.main,
  ),
  ShardSuite(
    'design/sibling_action_row_semantics_test.dart',
    design_sibling_action_row_semantics_test.main,
  ),
  ShardSuite(
    'design/motion_conformance_test.dart',
    design_motion_conformance_test.main,
  ),
  ShardSuite(
    'design/wave26_empty_loading_craft_test.dart',
    design_wave26_empty_loading_craft_test.main,
  ),
  ShardSuite(
    'design/wave39_model_provider_selector_test.dart',
    design_wave39_model_provider_selector_test.main,
  ),
  ShardSuite(
    'design/wave55_presets_hc_bidi_audit_test.dart',
    design_wave55_presets_hc_bidi_audit_test.main,
  ),
  ShardSuite(
    'design/wave68_onboarding_empty_error_states_test.dart',
    design_wave68_onboarding_empty_error_states_test.main,
  ),
  ShardSuite(
    'design/wave78_prompt_slash_attachments_tool_trace_test.dart',
    design_wave78_prompt_slash_attachments_tool_trace_test.main,
  ),
  ShardSuite(
    'design/wave85_perceptual_color_system_test.dart',
    design_wave85_perceptual_color_system_test.main,
  ),
  ShardSuite('feed_paging_test.dart', feed_paging_test.main),
  ShardSuite(
    'ffi_roundtrip_test.dart',
    ffi_roundtrip_test.main,
    tags: <String>['ffi'],
  ),
  ShardSuite(
    'gateway/recording_stub_gateway_test.dart',
    gateway_recording_stub_gateway_test.main,
  ),
  ShardSuite(
    'markdown/markdown_code_attachment_alignment_test.dart',
    markdown_markdown_code_attachment_alignment_test.main,
  ),
  ShardSuite(
    'markdown/markdown_preprocessing_semantics_test.dart',
    markdown_markdown_preprocessing_semantics_test.main,
  ),
  ShardSuite(
    'markdown/wave61_diagram_citation_craft_test.dart',
    markdown_wave61_diagram_citation_craft_test.main,
  ),
  ShardSuite(
    'perf/ui_frame_jank_trace_test.dart',
    perf_ui_frame_jank_trace_test.main,
  ),
  ShardSuite(
    'platform/desktop_self_test_test.dart',
    platform_desktop_self_test_test.main,
  ),
  ShardSuite(
    'platform/windows_audio_contract_test.dart',
    platform_windows_audio_contract_test.main,
  ),
  ShardSuite(
    'search/wave49_search_typography_test.dart',
    search_wave49_search_typography_test.main,
  ),
  ShardSuite(
    'settings/settings_display_prefs_test.dart',
    settings_settings_display_prefs_test.main,
  ),
  ShardSuite(
    'settings/settings_ota_updates_test.dart',
    settings_settings_ota_updates_test.main,
  ),
  ShardSuite(
    'settings/settings_shortcuts_models_test.dart',
    settings_settings_shortcuts_models_test.main,
  ),
  ShardSuite(
    'settings/wave43_editorial_settings_craft_test.dart',
    settings_wave43_editorial_settings_craft_test.main,
  ),
  ShardSuite(
    'settings/wave84_settings_shortcuts_diagnostics_about_test.dart',
    settings_wave84_settings_shortcuts_diagnostics_about_test.main,
  ),
  ShardSuite(
    'shell/folio_controller_sloc_test.dart',
    shell_folio_controller_sloc_test.main,
  ),
  ShardSuite(
    'shell/shell_lifecycle_threads_test.dart',
    shell_shell_lifecycle_threads_test.main,
  ),
  ShardSuite(
    'shell/shell_sidebar_tabs_test.dart',
    shell_shell_sidebar_tabs_test.main,
  ),
  ShardSuite(
    'shell/thread_controller_sloc_test.dart',
    shell_thread_controller_sloc_test.main,
  ),
  ShardSuite(
    'shell/wave27_mobile_nav_sheets_test.dart',
    shell_wave27_mobile_nav_sheets_test.main,
  ),
  ShardSuite(
    'shell/wave46_export_bookmarks_schedules_test.dart',
    shell_wave46_export_bookmarks_schedules_test.main,
  ),
  ShardSuite(
    'shell/wave70_assistant_memory_schedules_bookmarks_test.dart',
    shell_wave70_assistant_memory_schedules_bookmarks_test.main,
  ),
  ShardSuite(
    'ui_guards/ui_design_spec_guards_test.dart',
    ui_guards_ui_design_spec_guards_test.main,
  ),
];

void main() => runShard(shard4Suites);
