import '../assistants/wave48_assistant_editor_redesign_test.dart' as s32;
import '../bridge/engine_event_bin_test.dart' as s21;
import '../chat/chat_runs_approvals_test.dart' as s05;
import '../chat/voice_playback_dictation_test.dart' as s13;
import '../design/studio_and_overlays_alignment_test.dart' as s39;
import '../design/vsync_transitions_reduced_motion_test.dart' as s41;
import '../design/wave14_overlay_motion_test.dart' as s24;
import '../design/wave25_shortcuts_focus_test.dart' as s25;
import '../design/wave40_shortcuts_palette_focus_test.dart' as s30;
import '../design/wave56_micro_interaction_physics_test.dart' as s34;
import '../ffi_roundtrip_test.dart' as s03;
import '../gateway/engine_events_test.dart' as s14;
import '../gateway/engine_records_test.dart' as s15;
import '../gateway/recording_stub_gateway_test.dart' as s02;
import '../l10n/clock_format_test.dart' as s37;
import '../l10n/localized_surfaces_suite.dart' as s17;
import '../markdown/diagram_svg_scaling_test.dart' as s01;
import '../perf/single_pass_streaming_test.dart' as s23;
import '../perf/ui_frame_jank_trace_test.dart' as s08;
import '../perf/widget_perf_defects_test.dart' as s09;
import '../platform/calm_chime_test.dart' as s26;
import '../platform/host_action_l10n_suite.dart' as s16;
import '../platform/windows_audio_contract_test.dart' as s18;
import '../settings/settings_display_prefs_test.dart' as s04;
import '../settings/settings_shortcuts_models_test.dart' as s10;
import '../shell/lazy_boot_idle_eviction_test.dart' as s22;
import '../shell/sheets_drawers_responsive_alignment_test.dart' as s40;
import '../shell/shell_sidebar_tabs_test.dart' as s07;
import '../shell/shell_state_reducer_test.dart' as s20;
import '../shell/shell_store_mutations_test.dart' as s12;
import '../shell/thread_snapshot_and_cache_test.dart' as s19;
import '../shell/wave27_mobile_nav_sheets_test.dart' as s28;
import '../shell/wave30_assistant_mcp_redesign_test.dart' as s27;
import '../shell/wave31_sidebar_redesign_test.dart' as s29;
import '../shell/wave46_export_bookmarks_schedules_test.dart' as s31;
import '../shell/wave54_mobile_tablet_ergonomics_test.dart' as s33;
import '../shell/wave57_sidebar_bulk_search_test.dart' as s35;
import '../shell/wave60_window_chrome_split_pane_resize_test.dart' as s36;
import '../shell/wave70_assistant_memory_schedules_bookmarks_test.dart' as s38;
import 'shard_harness.dart';

/// Balanced Flutter test shard 4 (including tagged `ffi` round-trip).
const List<ShardSuite> shard4Suites = <ShardSuite>[
  ShardSuite('markdown/diagram_svg_scaling_test.dart', s01.main),
  ShardSuite('gateway/recording_stub_gateway_test.dart', s02.main),
  ShardSuite('ffi_roundtrip_test.dart', s03.main, tags: <String>['ffi']),
  ShardSuite('settings/settings_display_prefs_test.dart', s04.main),
  ShardSuite('chat/chat_runs_approvals_test.dart', s05.main),
  ShardSuite('shell/shell_sidebar_tabs_test.dart', s07.main),
  ShardSuite('perf/ui_frame_jank_trace_test.dart', s08.main),
  ShardSuite('perf/widget_perf_defects_test.dart', s09.main),
  ShardSuite('settings/settings_shortcuts_models_test.dart', s10.main),
  ShardSuite('shell/shell_store_mutations_test.dart', s12.main),
  ShardSuite('chat/voice_playback_dictation_test.dart', s13.main),
  ShardSuite('gateway/engine_events_test.dart', s14.main),
  ShardSuite('gateway/engine_records_test.dart', s15.main),
  ShardSuite('platform/host_action_l10n_suite.dart', s16.main),
  ShardSuite('l10n/localized_surfaces_suite.dart', s17.main),
  ShardSuite('platform/windows_audio_contract_test.dart', s18.main),
  ShardSuite('shell/thread_snapshot_and_cache_test.dart', s19.main),
  ShardSuite('shell/shell_state_reducer_test.dart', s20.main),
  ShardSuite('bridge/engine_event_bin_test.dart', s21.main),
  ShardSuite('shell/lazy_boot_idle_eviction_test.dart', s22.main),
  ShardSuite('perf/single_pass_streaming_test.dart', s23.main),
  ShardSuite('design/wave14_overlay_motion_test.dart', s24.main),
  ShardSuite('design/wave25_shortcuts_focus_test.dart', s25.main),
  ShardSuite('platform/calm_chime_test.dart', s26.main),
  ShardSuite('shell/wave30_assistant_mcp_redesign_test.dart', s27.main),
  ShardSuite('shell/wave27_mobile_nav_sheets_test.dart', s28.main),
  ShardSuite('shell/wave31_sidebar_redesign_test.dart', s29.main),
  ShardSuite('design/wave40_shortcuts_palette_focus_test.dart', s30.main),
  ShardSuite('shell/wave46_export_bookmarks_schedules_test.dart', s31.main),
  ShardSuite('assistants/wave48_assistant_editor_redesign_test.dart', s32.main),
  ShardSuite('shell/wave54_mobile_tablet_ergonomics_test.dart', s33.main),
  ShardSuite('design/wave56_micro_interaction_physics_test.dart', s34.main),
  ShardSuite('shell/wave57_sidebar_bulk_search_test.dart', s35.main),
  ShardSuite(
    'shell/wave60_window_chrome_split_pane_resize_test.dart',
    s36.main,
  ),
  ShardSuite('l10n/clock_format_test.dart', s37.main),
  ShardSuite(
    'shell/wave70_assistant_memory_schedules_bookmarks_test.dart',
    s38.main,
  ),
  ShardSuite('design/studio_and_overlays_alignment_test.dart', s39.main),
  ShardSuite('shell/sheets_drawers_responsive_alignment_test.dart', s40.main),
  ShardSuite('design/vsync_transitions_reduced_motion_test.dart', s41.main),
];

void main() => runShard(shard4Suites);
