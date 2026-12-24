import 'dart:convert';
import 'dart:io';

import 'package:bistre_app/design/controls/bistre_segmented_control.dart';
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

import '../support/shell_harness.dart';

/// One logical Flutter test suite registered inside a parallel shard isolate.
class ShardSuite {
  const ShardSuite(this.name, this.run, {this.tags = const <String>[]});

  final String name;
  final void Function() run;
  final List<String> tags;
}

const MethodChannel _desktopHostChannel = MethodChannel('bistre/desktop_host');
const MethodChannel _phoneUseChannel = MethodChannel('bistre/phone_use');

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
  BistreSegmentedControl.debugClearWidthCache();
  HoverHint.resetOverlaySuppression();
  MarkdownFolioView.debugClearParseCache();
  InlineRichTextState.debugResetCacheStats();
  clearSyntaxHighlightCaches();
  BistreDesktopHost.debugOnCopyPictureBuffer = null;
  BistreDesktopHost.debugLinuxHostCallOverride = null;
  BistreDesktopHost.quickEntryRefused.value = false;
  BistreQuickAskHost.quickEntryUnsupported.value = false;
  BistreQuickAskHost.debugInvokeOverride = null;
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

bool _isNativeFfiExcluded() {
  if (Platform.environment['BISTRE_EXCLUDE_FFI'] == '1' ||
      Platform.environment['BISTRE_SKIP_NATIVE_HOOK'] == '1') {
    return true;
  }
  final modeFile = File('.dart_tool/bistre_hook_mode.json').existsSync()
      ? File('.dart_tool/bistre_hook_mode.json')
      : File('apps/bistre_app/.dart_tool/bistre_hook_mode.json');
  if (!modeFile.existsSync()) return false;
  try {
    final decoded = jsonDecode(modeFile.readAsStringSync());
    return decoded is Map<String, Object?> && decoded['skip_native'] == true;
  } on FormatException {
    return false;
  } on FileSystemException {
    return false;
  }
}

/// Runs a balanced shard of Flutter suites inside one isolate with shared asset
/// warmup and strict per-test state reset.
void runShard(List<ShardSuite> suites) {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(_warmSharedTestAssets);

  final excludeFfi = _isNativeFfiExcluded();
  for (final suite in suites) {
    if (excludeFfi && suite.tags.contains('ffi')) continue;
    group(suite.name, () {
      setUp(_resetIsolatedState);
      tearDown(_resetIsolatedState);
      suite.run();
    });
  }
}
