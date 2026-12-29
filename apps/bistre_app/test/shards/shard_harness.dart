import 'dart:convert';
import 'dart:io';

import 'package:bistre_app/design/controls/bistre_segmented_control.dart';
import 'package:bistre_app/design/overlays/hover_hint.dart';
import 'package:bistre_app/design/theme/lazy_font_gate.dart';
import 'package:bistre_app/features/chat/markdown/code_syntax_highlighter.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/platform/desktop_host.dart';
import 'package:bistre_app/platform/file_transfer_host.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

/// One logical Flutter test suite registered inside a parallel shard isolate.
///
/// Generated shard entrypoints (`shard_1_test.dart`..`shard_N_test.dart`,
/// produced by `bistre-tool generate-flutter-shards`) alias each suite import
/// deterministically from its path relative to `test/` (without `.dart`, path
/// separators and punctuation normalized to `_`, e.g. `../chat/foo_test.dart`
/// as `chat_foo_test`).
class ShardSuite {
  const ShardSuite(this.name, this.run, {this.tags = const <String>[]});

  final String name;
  final void Function() run;
  final List<String> tags;
}

const MethodChannel _desktopHostChannel = MethodChannel('bistre/desktop_host');
const MethodChannel _phoneUseChannel = MethodChannel('bistre/phone_use');

Future<void> _warmSharedTestAssets() async {
  final fontDir = Directory('assets/fonts').existsSync()
      ? 'assets/fonts'
      : 'apps/bistre_app/assets/fonts';
  Future<void> warmFace(LazyFontFace face, List<String> files) async {
    final sources = <Future<ByteData>>[];
    for (final name in files) {
      final file = File('$fontDir/$name');
      if (!file.existsSync()) return;
      sources.add(
        Future<ByteData>.value(ByteData.sublistView(file.readAsBytesSync())),
      );
    }
    await face.ensureLoaded(sources: sources);
  }

  await warmFace(LazyFontGate.math, const ['noto-sans-math-regular.ttf']);
  await warmFace(LazyFontGate.mono, const [
    'jetbrains-mono-regular.ttf',
    'jetbrains-mono-medium.ttf',
  ]);
  await warmFace(LazyFontGate.arabic, const ['noto-sans-arabic-regular.ttf']);
  loadShellCatalogs();
}

void _resetIsolatedState() {
  BistreSegmentedControl.debugClearWidthCache();
  HoverHint.resetOverlaySuppression();
  MarkdownFolioView.debugClearParseCache();
  clearSyntaxHighlightCaches();
  clearTimelineMemoCaches();
  BistreDesktopHost.debugOnCopyPictureBuffer = null;
  BistreDesktopHost.debugLinuxHostCallOverride = null;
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
