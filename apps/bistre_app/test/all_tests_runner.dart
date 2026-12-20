import 'dart:io';

import 'package:bistre_app/design/overlays/hover_hint.dart';
import 'package:bistre_app/design/theme/math_font_gate.dart';
import 'package:bistre_app/features/chat/markdown/code_syntax_highlighter.dart';
import 'package:bistre_app/features/chat/markdown/markdown_cards.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/platform/desktop_host.dart';
import 'package:bistre_app/platform/file_transfer_host.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat/chat_actions_and_compaction_test.dart' as s01;
import 'chat/chat_compaction_and_directives_test.dart' as s02;
import 'chat/chat_composer_inputs_test.dart' as s03;
import 'chat/chat_composer_options_test.dart' as s04;
import 'chat/chat_metrics_and_grounding_test.dart' as s05;
import 'chat/chat_runs_and_approvals_test.dart' as s06;
import 'chat/chat_streaming_and_perf_test.dart' as s07;
import 'chat/chat_timeline_test.dart' as s08;
import 'chat/chat_voice_and_media_test.dart' as s09;
import 'design/design_inputs_and_access_test.dart' as s10;
import 'design/design_invariants_test.dart' as s11;
import 'design/design_theme_and_motion_test.dart' as s12;
import 'feed_paging_test.dart' as s13;
import 'gateway/recording_stub_gateway_test.dart' as s14;
import 'markdown/diagram_and_svg_scaling_test.dart' as s15;
import 'markdown/markdown_edge_cases_test.dart' as s16;
import 'markdown/markdown_math_and_rich_test.dart' as s17;
import 'markdown/markdown_parser_scaling_test.dart' as s18;
import 'markdown/markdown_selection_and_copy_test.dart' as s19;
import 'markdown/markdown_streaming_test.dart' as s20;
import 'search/search_and_fuzzy_test.dart' as s21;
import 'settings/settings_agent_and_ota_test.dart' as s22;
import 'settings/settings_display_and_prefs_test.dart' as s23;
import 'settings/settings_ota_updates_test.dart' as s24;
import 'settings/settings_projects_and_library_test.dart' as s25;
import 'settings/settings_providers_test.dart' as s26;
import 'shell/pasted_attachment_and_privacy_test.dart' as s27;
import 'shell/shell_lifecycle_and_threads_test.dart' as s28;
import 'shell/shell_mobile_and_nav_test.dart' as s29;
import 'shell/shell_sidebar_and_tabs_test.dart' as s30;
import 'shell/shell_threads_and_titles_test.dart' as s31;
import 'support/shell_harness.dart';

/// Single-isolate entrypoint running all pure-Dart Flutter domain suites
/// without spawning 31 separate Dart VM isolates. Each `*_test.dart` suite
/// stays independently runnable via `flutter test test/<suite>_test.dart`.
///
/// Specialized suites excluded here run via their dedicated entrypoints:
/// - `gallery_test.dart` (`just test-goldens` / `just ui-gallery`)
/// - `ffi_roundtrip_test.dart` (CI `rust-and-ffi` / `pre-push` when crates change)
/// - `perf/streaming_frame_probe_test.dart` (`just perf`)
typedef _SuiteEntry = (String name, void Function() run);

const MethodChannel _desktopHostChannel = MethodChannel('bistre/desktop_host');
const MethodChannel _phoneUseChannel = MethodChannel('bistre/phone_use');

const List<_SuiteEntry> _suites = <_SuiteEntry>[
  ('chat/chat_actions_and_compaction_test.dart', s01.main),
  ('chat/chat_compaction_and_directives_test.dart', s02.main),
  ('chat/chat_composer_inputs_test.dart', s03.main),
  ('chat/chat_composer_options_test.dart', s04.main),
  ('chat/chat_metrics_and_grounding_test.dart', s05.main),
  ('chat/chat_runs_and_approvals_test.dart', s06.main),
  ('chat/chat_streaming_and_perf_test.dart', s07.main),
  ('chat/chat_timeline_test.dart', s08.main),
  ('chat/chat_voice_and_media_test.dart', s09.main),
  ('design/design_inputs_and_access_test.dart', s10.main),
  ('design/design_invariants_test.dart', s11.main),
  ('design/design_theme_and_motion_test.dart', s12.main),
  ('feed_paging_test.dart', s13.main),
  ('gateway/recording_stub_gateway_test.dart', s14.main),
  ('markdown/diagram_and_svg_scaling_test.dart', s15.main),
  ('markdown/markdown_edge_cases_test.dart', s16.main),
  ('markdown/markdown_math_and_rich_test.dart', s17.main),
  ('markdown/markdown_parser_scaling_test.dart', s18.main),
  ('markdown/markdown_selection_and_copy_test.dart', s19.main),
  ('markdown/markdown_streaming_test.dart', s20.main),
  ('search/search_and_fuzzy_test.dart', s21.main),
  ('settings/settings_agent_and_ota_test.dart', s22.main),
  ('settings/settings_display_and_prefs_test.dart', s23.main),
  ('settings/settings_ota_updates_test.dart', s24.main),
  ('settings/settings_projects_and_library_test.dart', s25.main),
  ('settings/settings_providers_test.dart', s26.main),
  ('shell/pasted_attachment_and_privacy_test.dart', s27.main),
  ('shell/shell_lifecycle_and_threads_test.dart', s28.main),
  ('shell/shell_mobile_and_nav_test.dart', s29.main),
  ('shell/shell_sidebar_and_tabs_test.dart', s30.main),
  ('shell/shell_threads_and_titles_test.dart', s31.main),
];

Future<void> _warmSharedTestAssets() async {
  final mathFont = File('assets/fonts/noto-sans-math-regular.ttf').existsSync()
      ? File('assets/fonts/noto-sans-math-regular.ttf')
      : File('apps/bistre_app/assets/fonts/noto-sans-math-regular.ttf');
  if (mathFont.existsSync()) {
    await MathFontGate.ensureLoaded(
      source: Future<ByteData>.value(
        ByteData.sublistView(mathFont.readAsBytesSync()),
      ),
    );
  }
  loadShellCatalogs();
}

void _resetIsolatedState() {
  HoverHint.resetOverlaySuppression();
  MarkdownFolioView.debugClearParseCache();
  InlineRichTextState.debugResetCacheStats();
  clearSyntaxHighlightCaches();
  BistreDesktopHost.debugOnCopyPictureBuffer = null;
  BistreDesktopHost.quickEntryRefused.value = false;
  BistreFileTransferHost.requireSafCommitOverride = null;
  debugDefaultTargetPlatformOverride = null;
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger
    ..setMockMethodCallHandler(_desktopHostChannel, null)
    ..setMockMethodCallHandler(_phoneUseChannel, null)
    ..setMockMethodCallHandler(SystemChannels.platform, null)
    ..setMockMethodCallHandler(SystemChannels.skia, null);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(_warmSharedTestAssets);

  for (final (suiteName, suiteMain) in _suites) {
    group(suiteName, () {
      setUp(_resetIsolatedState);
      tearDown(_resetIsolatedState);
      suiteMain();
    });
  }
}
