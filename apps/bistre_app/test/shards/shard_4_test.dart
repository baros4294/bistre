import '../chat/chat_runs_and_approvals_test.dart' as s05;
import '../chat/voice_playback_and_dictation_test.dart' as s13;
import '../ffi_roundtrip_test.dart' as s03;
import '../gateway/engine_events_test.dart' as s14;
import '../gateway/engine_records_test.dart' as s15;
import '../gateway/recording_stub_gateway_test.dart' as s02;
import '../l10n/localized_surfaces_suite.dart' as s17;
import '../markdown/diagram_and_svg_scaling_test.dart' as s01;
import '../perf/streaming_frame_probe_test.dart' as s08;
import '../perf/widget_perf_and_defects_test.dart' as s09;
import '../platform/host_action_l10n_suite.dart' as s16;
import '../settings/settings_display_and_prefs_test.dart' as s04;
import '../settings/settings_projects_and_library_test.dart' as s06;
import '../settings/settings_shortcuts_and_models_test.dart' as s10;
import '../shell/shell_sidebar_and_tabs_test.dart' as s07;
import '../shell/shell_store_and_mutations_test.dart' as s12;
import '../shell/split_secondary_pane_test.dart' as s11;
import '../subagents/subagent_labels_suite.dart' as s18;
import 'shard_harness.dart';

/// Balanced Flutter test shard 4 (10 suites, including tagged `ffi` round-trip).
const List<ShardSuite> shard4Suites = <ShardSuite>[
  ShardSuite('markdown/diagram_and_svg_scaling_test.dart', s01.main),
  ShardSuite('gateway/recording_stub_gateway_test.dart', s02.main),
  ShardSuite('ffi_roundtrip_test.dart', s03.main, tags: <String>['ffi']),
  ShardSuite('settings/settings_display_and_prefs_test.dart', s04.main),
  ShardSuite('chat/chat_runs_and_approvals_test.dart', s05.main),
  ShardSuite('settings/settings_projects_and_library_test.dart', s06.main),
  ShardSuite('shell/shell_sidebar_and_tabs_test.dart', s07.main),
  ShardSuite('perf/streaming_frame_probe_test.dart', s08.main),
  ShardSuite('perf/widget_perf_and_defects_test.dart', s09.main),
  ShardSuite('settings/settings_shortcuts_and_models_test.dart', s10.main),
  ShardSuite('shell/split_secondary_pane_test.dart', s11.main),
  ShardSuite('shell/shell_store_and_mutations_test.dart', s12.main),
  ShardSuite('chat/voice_playback_and_dictation_test.dart', s13.main),
  ShardSuite('gateway/engine_events_test.dart', s14.main),
  ShardSuite('gateway/engine_records_test.dart', s15.main),
  ShardSuite('platform/host_action_l10n_suite.dart', s16.main),
  ShardSuite('l10n/localized_surfaces_suite.dart', s17.main),
  ShardSuite('subagents/subagent_labels_suite.dart', s18.main),
];

void main() => runShard(shard4Suites);
