/// Deterministic 60 fps showcase capture for `docs/assets/bistre-demo-60fps.webp`.
///
/// Run from `apps/bistre_app/`:
///   BISTRE_CAPTURE_DEMO=1 flutter test --no-pub test/demo_capture.dart
/// Then assemble with:
///   python3 tools/assemble_demo_webp.py
library;

import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/main.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'gallery_sheets.dart' show seedMultiKeyProvider;
import 'support/gallery_harness.dart';
import 'support/gallery_scenes.dart';
import 'support/shell_harness.dart' show configureTestView;

const Size _kDemoSize = Size(1280, 800);
const Duration _kFrameStep = Duration(milliseconds: 16);

void main() {
  testWidgets('demo: deterministic 60 fps multi-surface showcase', (
    tester,
  ) async {
    await loadBundledFonts();
    resetGalleryView(tester);
    configureTestView(tester, _kDemoSize, registerTearDown: false);

    final (ctrl, gw, l10n) = await bootGalleryController(
      clock: galleryClock,
      fixtures: _seedDemoFixtures,
    );
    l10n.setLocale('en');

    final recorder = _DemoRecorder(
      tester: tester,
      boundaryKey: GlobalKey(),
      outDir: Directory('build/demo_frames'),
      writeDisk: Platform.environment['BISTRE_CAPTURE_DEMO'] == '1',
    );
    recorder.prepareOutputDir();

    await tester.pumpWidget(
      RepaintBoundary(
        key: recorder.boundaryKey,
        child: BistreApp(l10nController: l10n, folioController: ctrl),
      ),
    );
    await tester.pumpAndSettle();

    await _recordShowcase(tester, ctrl, recorder);

    expect(tester.takeException(), isNull);
    expect(recorder.frameCount, greaterThan(100));

    ctrl.dispose();
    await gw.shutdown();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
  });
}

void _seedDemoFixtures(GalleryGateway gw) {
  gw.settings = gw.settings.copyWith(otaAutoCheck: false);
  seedContextAndSkills(gw);
  seedMultiKeyProvider(gw);
  gw.on<List<EngineTodoItemRecord>>(
    'listTodosForBranch',
    (_) => const <EngineTodoItemRecord>[
      EngineTodoItemRecord(
        id: 'todo-1',
        threadId: 't-1',
        title: 'Isolate SQLite WAL writer onto dedicated actor thread',
        details: 'Keep read transactions lock-free during checkpoints.',
        status: 'completed',
        proofLinks: <EngineTodoProofLink>[
          EngineTodoProofLink(
            kind: 'file',
            target: 'crates/bistre-storage/src/wal.rs',
          ),
        ],
      ),
      EngineTodoItemRecord(
        id: 'todo-2',
        threadId: 't-1',
        title: 'Wire @file and @diff context mentions to Rust resolver',
        status: 'in_progress',
      ),
      EngineTodoItemRecord(
        id: 'todo-3',
        threadId: 't-1',
        title: 'Verify Linux gallery goldens with visual inspection',
      ),
    ],
  );
  gw.on<List<EngineBackgroundTask>>(
    'listBackgroundTasks',
    (_) => const <EngineBackgroundTask>[
      EngineBackgroundTask(
        id: 'bg-1',
        threadId: 't-1',
        command: 'cargo test -p bistre-storage',
        label: 'Storage WAL suite',
        status: 'running',
        isDaemon: true,
        outputTail: '42 passed; 0 failed',
        startedAtMs: 1000,
      ),
    ],
  );
}

Future<void> _recordShowcase(
  WidgetTester tester,
  FolioController ctrl,
  _DemoRecorder rec,
) async {
  // Beat 1: Editorial Welcome centerpiece in Warm Sepia.
  await ctrl.threadController.createNewFolio();
  await tester.pumpAndSettle();
  await rec.hold(54);

  // Beat 2: Live chat reading stream + Shared Todo Ledger + @ context mentions.
  await ctrl.selectThread('t-1');
  await ctrl.refreshTodos();
  await ctrl.libraryController.ensureLibraryLoaded();
  await rec.animate(18);
  await rec.hold(36);

  await tester.tap(find.byKey(const Key('shared_todo_ledger_toggle')));
  await rec.animate(18);
  await rec.hold(42);

  await tester.tap(find.byKey(const Key('shared_todo_ledger_toggle')));
  await rec.animate(12);

  final composerField = find.descendant(
    of: find.byType(FolioComposer),
    matching: find.byType(EditableText),
  );
  await tester.tap(composerField);
  await tester.enterText(composerField, '@');
  await rec.animate(18);
  await rec.hold(48);

  await tester.enterText(composerField, '');
  await rec.animate(12);

  // Beat 3: Rich technical rendering (LaTeX math, GFM table, Mermaid diagram).
  await ctrl.selectThread('t-rich');
  await rec.animate(18);
  await _scrollFeedSmoothly(tester, rec, targetFraction: 0.0, steps: 2);
  await rec.hold(24);
  await _scrollFeedSmoothly(tester, rec, targetFraction: 1.0, steps: 36);
  await rec.hold(48);

  // Beat 4: Command Palette + Inline Branch Compare + Studio Workbench.
  await ctrl.selectThread('t-1');
  await rec.animate(12);
  ctrl.toggleCommandPalette();
  await rec.animate(16);
  await rec.hold(40);
  ctrl.toggleCommandPalette();
  await rec.animate(12);

  ctrl.toggleLatestForkCompare();
  ctrl.openStudioPane();
  await rec.animate(26);
  await _scrollFeedSmoothly(tester, rec, targetFraction: 1.0, steps: 18);
  await rec.hold(52);
  ctrl.toggleStudioPane();
  ctrl.toggleLatestForkCompare();
  await rec.animate(16);

  // Beat 5: Editorial Settings + Warm Sepia to Warm Dark theme transition.
  ctrl.openSettings(SettingsTab.appearance);
  await rec.animate(18);
  await rec.hold(36);

  await ctrl.applySettingMutation(
    const EngineSettingMutation.textValue('theme', 'night'),
    quiet: true,
  );
  await rec.animate(22);
  await rec.hold(40);

  // Return to live chat in Warm Dark.
  ctrl.closeSettings();
  await rec.animate(18);
  await rec.hold(46);

  // Beat 6: Seamless loop back to Warm Sepia Editorial Welcome.
  await ctrl.applySettingMutation(
    const EngineSettingMutation.textValue('theme', 'day'),
    quiet: true,
  );
  await ctrl.threadController.createNewFolio();
  await rec.animate(20);
}

Future<void> _scrollFeedSmoothly(
  WidgetTester tester,
  _DemoRecorder rec, {
  required double targetFraction,
  required int steps,
}) async {
  final feed = find.bySubtype<CustomScrollView>();
  if (feed.evaluate().isEmpty) return;
  final scrollable = find.descendant(
    of: feed.first,
    matching: find.byType(Scrollable),
  );
  if (scrollable.evaluate().isEmpty) return;
  final pos = tester.state<ScrollableState>(scrollable.first).position;
  final start = pos.pixels;
  final end = pos.maxScrollExtent * targetFraction;
  for (var i = 1; i <= steps; i++) {
    final t = i / steps;
    final eased = t * t * (3 - 2 * t);
    pos.jumpTo(start + (end - start) * eased);
    await rec.captureFrame();
  }
}

class _DemoRecorder {
  _DemoRecorder({
    required this.tester,
    required this.boundaryKey,
    required this.outDir,
    required this.writeDisk,
  });

  final WidgetTester tester;
  final GlobalKey boundaryKey;
  final Directory outDir;
  final bool writeDisk;

  int frameCount = 0;

  void prepareOutputDir() {
    if (!writeDisk) return;
    if (outDir.existsSync()) {
      for (final f in outDir.listSync().whereType<File>()) {
        if (f.path.endsWith('.png')) f.deleteSync();
      }
    } else {
      outDir.createSync(recursive: true);
    }
  }

  Future<void> animate(int frames) async {
    for (var i = 0; i < frames; i++) {
      await captureFrame();
    }
  }

  Future<void> hold(int frames) async {
    if (frames <= 0) return;
    final firstBytes = await captureFrame();
    if (!writeDisk || firstBytes == null) {
      for (var i = 1; i < frames; i++) {
        await tester.pump(_kFrameStep);
        frameCount++;
      }
      return;
    }
    for (var i = 1; i < frames; i++) {
      await tester.pump(_kFrameStep);
      final idx = frameCount++;
      final name = 'frame_${idx.toString().padLeft(4, '0')}.png';
      File('${outDir.path}/$name').writeAsBytesSync(firstBytes);
    }
  }

  Future<Uint8List?> captureFrame() async {
    await tester.pump(_kFrameStep);
    final idx = frameCount++;
    if (!writeDisk) return null;
    Uint8List? bytes;
    await tester.runAsync(() async {
      final ro =
          boundaryKey.currentContext!.findRenderObject()!
              as RenderRepaintBoundary;
      final img = await ro.toImage();
      final data = await img.toByteData(format: ui.ImageByteFormat.png);
      img.dispose();
      if (data != null) {
        bytes = data.buffer.asUint8List();
        final name = 'frame_${idx.toString().padLeft(4, '0')}.png';
        File('${outDir.path}/$name').writeAsBytesSync(bytes!);
      }
    });
    return bytes;
  }
}
