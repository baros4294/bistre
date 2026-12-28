import '../bridge/history_bin_test.dart' as s19;
import '../bridge/render_projection_bin_test.dart' as s26;
import '../bridge/snapshot_bin_test.dart' as s20;
import '../chat/chat_actions_compaction_test.dart' as s02;
import '../chat/chat_composer_options_test.dart' as s05;
import '../chat/chat_inline_edit_menu_test.dart' as s10;
import '../chat/composer_popover_anchor_test.dart' as s24;
import '../chat/ime_bidi_l10n_test.dart' as s09;
import '../chat/turn_rewind_test.dart' as s15;
import '../design/design_inputs_access_test.dart' as s06;
import '../design/design_theme_motion_test.dart' as s01;
import '../design/design_tokens_docs_suite.dart' as s13;
import '../design/ink_primitives_sloc_test.dart' as s23;
import '../design/overlay_focus_trap_test.dart' as s11;
import '../design/wave32_iconography_craft_test.dart' as s28;
import '../design/wave74_shortcuts_focus_split_pane_test.dart' as s29;
import '../markdown/markdown_math_rich_test.dart' as s08;
import '../markdown/markdown_streaming_test.dart' as s07;
import '../settings/settings_agent_ota_test.dart' as s03;
import '../settings/settings_editorial_surfaces_test.dart' as s27;
import '../settings/settings_ui_parity_test.dart' as s16;
import '../shell/binary_thin_shell_test.dart' as s18;
import '../shell/catalog_controller_sloc_test.dart' as s22;
import '../shell/engine_event_controller_test.dart' as s30;
import '../shell/folio_controller_sloc_test.dart' as s25;
import '../shell/shell_resize_and_table_layout_test.dart' as s17;
import '../shell/shell_threads_titles_test.dart' as s04;
import '../shell/thread_controller_sloc_test.dart' as s21;
import 'shard_harness.dart';

/// Balanced Flutter test shard 1 (20 suites, lightweight warmup first).
const List<ShardSuite> shard1Suites = <ShardSuite>[
  ShardSuite('bridge/history_bin_test.dart', s19.main),
  ShardSuite('bridge/render_projection_bin_test.dart', s26.main),
  ShardSuite('bridge/snapshot_bin_test.dart', s20.main),
  ShardSuite('design/design_theme_motion_test.dart', s01.main),
  ShardSuite('chat/chat_actions_compaction_test.dart', s02.main),
  ShardSuite('settings/settings_agent_ota_test.dart', s03.main),
  ShardSuite('shell/shell_threads_titles_test.dart', s04.main),
  ShardSuite('chat/chat_composer_options_test.dart', s05.main),
  ShardSuite('design/design_inputs_access_test.dart', s06.main),
  ShardSuite('markdown/markdown_streaming_test.dart', s07.main),
  ShardSuite('markdown/markdown_math_rich_test.dart', s08.main),
  ShardSuite('chat/ime_bidi_l10n_test.dart', s09.main),
  ShardSuite('chat/chat_inline_edit_menu_test.dart', s10.main),
  ShardSuite('design/overlay_focus_trap_test.dart', s11.main),
  ShardSuite('design/design_tokens_docs_suite.dart', s13.main),
  ShardSuite('chat/turn_rewind_test.dart', s15.main),
  ShardSuite('settings/settings_ui_parity_test.dart', s16.main),
  ShardSuite('settings/settings_editorial_surfaces_test.dart', s27.main),
  ShardSuite('shell/shell_resize_and_table_layout_test.dart', s17.main),
  ShardSuite('shell/binary_thin_shell_test.dart', s18.main),
  ShardSuite('shell/thread_controller_sloc_test.dart', s21.main),
  ShardSuite('shell/catalog_controller_sloc_test.dart', s22.main),
  ShardSuite('design/ink_primitives_sloc_test.dart', s23.main),
  ShardSuite('chat/composer_popover_anchor_test.dart', s24.main),
  ShardSuite('shell/folio_controller_sloc_test.dart', s25.main),
  ShardSuite('design/wave32_iconography_craft_test.dart', s28.main),
  ShardSuite('design/wave74_shortcuts_focus_split_pane_test.dart', s29.main),
  ShardSuite('shell/engine_event_controller_test.dart', s30.main),
];

void main() => runShard(shard1Suites);
