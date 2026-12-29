import '../bridge/history_bin_test.dart' as s01;
import '../chat/chat_actions_compaction_test.dart' as s02;
import '../chat/chat_inline_edit_menu_test.dart' as s03;
import '../chat/chat_timeline_test.dart' as s04;
import '../chat/home_composer_redesign_motion_test.dart' as s05;
import '../chat/turn_rewind_test.dart' as s06;
import '../chat/wave13_reading_stream_test.dart' as s07;
import '../chat/wave28_context_ring_inspector_test.dart' as s08;
import '../chat/wave42_tool_approval_queue_subagent_test.dart' as s09;
import '../chat/wave4c_composer_chrome_polish_test.dart' as s10;
import '../chat/wave66_branch_compare_export_test.dart' as s11;
import '../design/alignment_primitives_vertical_rows_test.dart' as s12;
import '../design/contrast_copy_avatar_regression_test.dart' as s13;
import '../design/design_theme_motion_test.dart' as s14;
import '../design/keyboard_focus_semantics_audit_test.dart' as s15;
import '../design/motion_conformance_test.dart' as s18;
import '../design/overlay_focus_trap_test.dart' as s16;
import '../design/sibling_action_row_semantics_test.dart' as s17;
import '../design/wave26_empty_loading_craft_test.dart' as s19;
import '../design/wave39_model_provider_selector_test.dart' as s20;
import '../design/wave55_presets_hc_bidi_audit_test.dart' as s21;
import '../design/wave68_onboarding_empty_error_states_test.dart' as s22;
import '../design/wave78_prompt_slash_attachments_tool_trace_test.dart' as s23;
import '../design/wave85_perceptual_color_system_test.dart' as s24;
import '../feed_paging_test.dart' as s25;
import '../ffi_roundtrip_test.dart' as s26;
import '../gateway/recording_stub_gateway_test.dart' as s27;
import '../markdown/markdown_code_attachment_alignment_test.dart' as s28;
import '../markdown/markdown_preprocessing_semantics_test.dart' as s29;
import '../markdown/wave61_diagram_citation_craft_test.dart' as s30;
import '../perf/ui_frame_jank_trace_test.dart' as s31;
import '../pickers_overlays_alignment_test.dart' as s49;
import '../platform/desktop_self_test_test.dart' as s47;
import '../platform/windows_audio_contract_test.dart' as s32;
import '../search/wave49_search_typography_test.dart' as s33;
import '../settings/settings_display_prefs_test.dart' as s34;
import '../settings/settings_ota_updates_test.dart' as s35;
import '../settings/settings_shortcuts_models_test.dart' as s36;
import '../settings/wave43_editorial_settings_craft_test.dart' as s37;
import '../settings/wave84_settings_shortcuts_diagnostics_about_test.dart'
    as s38;
import '../settings_shared_subpages_alignment_test.dart' as s48;
import '../shell/folio_controller_sloc_test.dart' as s39;
import '../shell/shell_lifecycle_threads_test.dart' as s40;
import '../shell/shell_sidebar_tabs_test.dart' as s41;
import '../shell/thread_controller_sloc_test.dart' as s42;
import '../shell/wave27_mobile_nav_sheets_test.dart' as s43;
import '../shell/wave46_export_bookmarks_schedules_test.dart' as s44;
import '../shell/wave70_assistant_memory_schedules_bookmarks_test.dart' as s45;
import '../ui_guards/ui_design_spec_guards_test.dart' as s46;
import 'shard_harness.dart';

/// Balanced Flutter test shard 4 (49 suites (including tagged `ffi` round-trip)).
const List<ShardSuite> shard4Suites = <ShardSuite>[
  ShardSuite('bridge/history_bin_test.dart', s01.main),
  ShardSuite('chat/chat_actions_compaction_test.dart', s02.main),
  ShardSuite('chat/chat_inline_edit_menu_test.dart', s03.main),
  ShardSuite('chat/chat_timeline_test.dart', s04.main),
  ShardSuite('chat/home_composer_redesign_motion_test.dart', s05.main),
  ShardSuite('chat/turn_rewind_test.dart', s06.main),
  ShardSuite('chat/wave13_reading_stream_test.dart', s07.main),
  ShardSuite('chat/wave28_context_ring_inspector_test.dart', s08.main),
  ShardSuite('chat/wave42_tool_approval_queue_subagent_test.dart', s09.main),
  ShardSuite('chat/wave4c_composer_chrome_polish_test.dart', s10.main),
  ShardSuite('chat/wave66_branch_compare_export_test.dart', s11.main),
  ShardSuite('design/alignment_primitives_vertical_rows_test.dart', s12.main),
  ShardSuite('design/contrast_copy_avatar_regression_test.dart', s13.main),
  ShardSuite('design/design_theme_motion_test.dart', s14.main),
  ShardSuite('design/keyboard_focus_semantics_audit_test.dart', s15.main),
  ShardSuite('design/overlay_focus_trap_test.dart', s16.main),
  ShardSuite('design/sibling_action_row_semantics_test.dart', s17.main),
  ShardSuite('design/motion_conformance_test.dart', s18.main),
  ShardSuite('design/wave26_empty_loading_craft_test.dart', s19.main),
  ShardSuite('design/wave39_model_provider_selector_test.dart', s20.main),
  ShardSuite('design/wave55_presets_hc_bidi_audit_test.dart', s21.main),
  ShardSuite('design/wave68_onboarding_empty_error_states_test.dart', s22.main),
  ShardSuite(
    'design/wave78_prompt_slash_attachments_tool_trace_test.dart',
    s23.main,
  ),
  ShardSuite('design/wave85_perceptual_color_system_test.dart', s24.main),
  ShardSuite('feed_paging_test.dart', s25.main),
  ShardSuite('ffi_roundtrip_test.dart', s26.main, tags: <String>['ffi']),
  ShardSuite('gateway/recording_stub_gateway_test.dart', s27.main),
  ShardSuite('markdown/markdown_code_attachment_alignment_test.dart', s28.main),
  ShardSuite('markdown/markdown_preprocessing_semantics_test.dart', s29.main),
  ShardSuite('markdown/wave61_diagram_citation_craft_test.dart', s30.main),
  ShardSuite('perf/ui_frame_jank_trace_test.dart', s31.main),
  ShardSuite('pickers_overlays_alignment_test.dart', s49.main),
  ShardSuite('platform/desktop_self_test_test.dart', s47.main),
  ShardSuite('platform/windows_audio_contract_test.dart', s32.main),
  ShardSuite('search/wave49_search_typography_test.dart', s33.main),
  ShardSuite('settings/settings_display_prefs_test.dart', s34.main),
  ShardSuite('settings/settings_ota_updates_test.dart', s35.main),
  ShardSuite('settings/settings_shortcuts_models_test.dart', s36.main),
  ShardSuite('settings/wave43_editorial_settings_craft_test.dart', s37.main),
  ShardSuite(
    'settings/wave84_settings_shortcuts_diagnostics_about_test.dart',
    s38.main,
  ),
  ShardSuite('settings_shared_subpages_alignment_test.dart', s48.main),
  ShardSuite('shell/folio_controller_sloc_test.dart', s39.main),
  ShardSuite('shell/shell_lifecycle_threads_test.dart', s40.main),
  ShardSuite('shell/shell_sidebar_tabs_test.dart', s41.main),
  ShardSuite('shell/thread_controller_sloc_test.dart', s42.main),
  ShardSuite('shell/wave27_mobile_nav_sheets_test.dart', s43.main),
  ShardSuite('shell/wave46_export_bookmarks_schedules_test.dart', s44.main),
  ShardSuite(
    'shell/wave70_assistant_memory_schedules_bookmarks_test.dart',
    s45.main,
  ),
  ShardSuite('ui_guards/ui_design_spec_guards_test.dart', s46.main),
];

void main() => runShard(shard4Suites);
