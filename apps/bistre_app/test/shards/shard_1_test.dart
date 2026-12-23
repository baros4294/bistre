import '../chat/chat_actions_and_compaction_test.dart' as s02;
import '../chat/chat_composer_options_test.dart' as s05;
import '../chat/chat_inline_edit_and_context_menu_test.dart' as s10;
import '../chat/ime_bidi_and_l10n_test.dart' as s09;
import '../chat/prompt_keyboard_nav_suite.dart' as s14;
import '../chat/turn_rewind_test.dart' as s15;
import '../design/design_inputs_and_access_test.dart' as s06;
import '../design/design_theme_and_motion_test.dart' as s01;
import '../design/design_tokens_and_docs_suite.dart' as s13;
import '../design/overlay_focus_trap_test.dart' as s11;
import '../markdown/markdown_math_and_rich_test.dart' as s08;
import '../markdown/markdown_streaming_test.dart' as s07;
import '../settings/settings_agent_and_ota_test.dart' as s03;
import '../shell/shell_batch_and_undo_test.dart' as s12;
import '../shell/shell_threads_and_titles_test.dart' as s04;
import 'shard_harness.dart';

/// Balanced Flutter test shard 1 (15 suites, lightweight warmup first).
const List<ShardSuite> shard1Suites = <ShardSuite>[
  ShardSuite('design/design_theme_and_motion_test.dart', s01.main),
  ShardSuite('chat/chat_actions_and_compaction_test.dart', s02.main),
  ShardSuite('settings/settings_agent_and_ota_test.dart', s03.main),
  ShardSuite('shell/shell_threads_and_titles_test.dart', s04.main),
  ShardSuite('chat/chat_composer_options_test.dart', s05.main),
  ShardSuite('design/design_inputs_and_access_test.dart', s06.main),
  ShardSuite('markdown/markdown_streaming_test.dart', s07.main),
  ShardSuite('markdown/markdown_math_and_rich_test.dart', s08.main),
  ShardSuite('chat/ime_bidi_and_l10n_test.dart', s09.main),
  ShardSuite('chat/chat_inline_edit_and_context_menu_test.dart', s10.main),
  ShardSuite('design/overlay_focus_trap_test.dart', s11.main),
  ShardSuite('shell/shell_batch_and_undo_test.dart', s12.main),
  ShardSuite('design/design_tokens_and_docs_suite.dart', s13.main),
  ShardSuite('chat/prompt_keyboard_nav_suite.dart', s14.main),
  ShardSuite('chat/turn_rewind_test.dart', s15.main),
];

void main() => runShard(shard1Suites);
