/// Deterministic 60 fps end-to-end showcase capture for `docs/assets/bistre-demo-60fps.webp`.
///
/// Regenerate cleanly from the repository root with:
///   just demo-webp
/// Or manually:
///   cd apps/bistre_app && BISTRE_CAPTURE_DEMO=1 flutter test --no-pub test/demo_capture.dart
///   python3 tools/assemble_demo_webp.py
library;

import 'dart:convert';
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
// Exact 60.0 fps VSYNC tick (16.667 ms).
const Duration _kFrameStep = Duration(microseconds: 16667);

void main() {
  testWidgets('demo: deterministic 60 fps end-to-end Bistre showcase', (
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

    await _recordShowcase(tester, ctrl, gw, recorder);
    recorder.writeManifest();

    expect(tester.takeException(), isNull);
    expect(recorder.frameCount, greaterThan(1500));

    ctrl.dispose();
    await gw.shutdown();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
  });
}

void _seedDemoFixtures(GalleryGateway gw) {
  final now = galleryClock().millisecondsSinceEpoch;
  gw.settings = gw.settings.copyWith(otaAutoCheck: false);
  seedContextAndSkills(gw);
  seedMultiKeyProvider(gw);

  // Scope todos to t-1 so the Editorial Welcome screen stays spotless.
  gw.on<List<EngineTodoItemRecord>>('listTodosForBranch', (call) {
    final threadId = call.arg(0) as String?;
    if (threadId != 't-1') return const <EngineTodoItemRecord>[];
    return const <EngineTodoItemRecord>[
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
    ];
  });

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

  gw.on<List<EngineChatFile>>(
    'listChatFiles',
    (_) => <EngineChatFile>[
      EngineChatFile(
        nodeId: 'n-1',
        fromUser: true,
        name: 'wal-bench.csv',
        mimeType: 'text/csv',
        sizeBytes: 24576,
        blobRelPath: 'blobs/wal-bench.csv',
        createdAtMs: now - 480000,
      ),
      EngineChatFile(
        nodeId: 'n-2b',
        fromUser: false,
        name: 'wal_checkpoint.rs',
        mimeType: 'text/x-rust',
        sizeBytes: 6144,
        blobRelPath: 'blobs/wal_checkpoint.rs',
        createdAtMs: now - 120000,
      ),
      EngineChatFile(
        nodeId: 'n-2b',
        fromUser: false,
        name: 'sqlite-wal-report.md',
        mimeType: 'text/markdown',
        sizeBytes: 9420,
        blobRelPath: 'blobs/sqlite-wal-report.md',
        createdAtMs: now - 90000,
      ),
    ],
  );
}

Future<void> _recordShowcase(
  WidgetTester tester,
  FolioController ctrl,
  GalleryGateway gw,
  _DemoRecorder rec,
) async {
  // Beat 1: Clean Home / Editorial Welcome centerpiece in Warm Sepia.
  await rec.beat('Beat 1: Editorial Welcome', () async {
    await ctrl.threadController.createNewFolio();
    await tester.pumpAndSettle();
    await rec.hold(96);
  });

  // Beat 2: Quiet borderless composer interaction on Welcome.
  final composerField = find.descendant(
    of: find.byType(FolioComposer),
    matching: find.byType(EditableText),
  );
  await rec.beat('Beat 2: Composer Typing', () async {
    await tester.tap(composerField);
    await rec.animate(8);
    await _typeGradually(
      tester,
      rec,
      composerField,
      'Compare SQLite WAL checkpoints',
      framesPerChar: 2,
    );
    await rec.hold(46);
    await tester.enterText(composerField, '');
    FocusManager.instance.primaryFocus?.unfocus();
    await rec.animate(8);
  });

  // Beat 3: Sidebar thread switching + Thought VSYNC disclosure + Shared Todo Ledger + @ mentions.
  await rec.beat('Beat 3: Thread, Thought, Todos & @', () async {
    await tester.tap(find.text('Refactor SQLite WAL actor').first);
    await rec.animate(14);
    await ctrl.refreshTodos();
    await ctrl.libraryController.ensureLibraryLoaded();
    await rec.animate(8);
    await rec.hold(64);

    // Expand and collapse the VSYNC Thought 2s disclosure row.
    final thoughtToggle = find.textContaining('Thought');
    if (thoughtToggle.evaluate().isNotEmpty) {
      await tester.tap(thoughtToggle.first);
      await rec.animate(14);
      await rec.hold(72);
      await tester.tap(thoughtToggle.first);
      await rec.animate(12);
      await rec.hold(8);
    }

    // Expand and collapse the Shared Todo Ledger.
    final todoToggle = find.byKey(const Key('shared_todo_ledger_toggle'));
    if (todoToggle.evaluate().isNotEmpty) {
      await tester.tap(todoToggle);
      await rec.animate(14);
      await rec.hold(72);
      await tester.tap(todoToggle);
      await rec.animate(12);
      await rec.hold(8);
    }

    // Live @ context mention popup above the docked composer.
    await tester.tap(composerField);
    await tester.enterText(composerField, '@');
    await rec.animate(12);
    await rec.hold(80);
    await tester.enterText(composerField, '');
    FocusManager.instance.primaryFocus?.unfocus();
    await rec.animate(10);
  });

  // Beat 4: Live streaming reply (Thinking + Tool timeline + 60 fps token stream).
  await rec.beat('Beat 4: Live Streaming Reply', () async {
    await _recordLiveStreamingBeat(tester, gw, rec);
  });

  // Beat 5: Sidebar switch to Rich Technical Artifacts (LaTeX, GFM Table, Mermaid).
  await rec.beat('Beat 5: Rich Technical Artifacts', () async {
    await tester.tap(find.text('Architecture & Benchmark Report').first);
    await rec.animate(14);
    await _scrollFeedSmoothly(tester, rec, targetFraction: 0.0, steps: 4);
    await rec.hold(74);
    await _scrollFeedSmoothly(tester, rec, targetFraction: 1.0, steps: 92);
    await rec.hold(86);
  });

  // Beat 6: Studio Workbench (Work + Files tabs) & full-width Diff Review.
  await rec.beat('Beat 6: Studio Workbench & Diff Review', () async {
    await tester.tap(find.text('Refactor SQLite WAL actor').first);
    await rec.animate(14);

    ctrl.openStudioPane();
    await rec.animate(16);
    await rec.hold(74);

    ctrl.setWorkbenchTab(WorkbenchTab.files);
    await rec.animate(12);
    await rec.hold(74);

    // Close Studio completely so Diff Review spans the full reading column.
    ctrl.toggleWorkbench();
    await rec.animate(12);
    await rec.hold(8);

    // Full-width Diff Review: Diff-Highlight -> Side-by-Side transition.
    ctrl.toggleLatestForkCompare();
    await rec.animate(14);
    await _scrollFeedSmoothly(tester, rec, targetFraction: 1.0, steps: 36);
    await rec.hold(80);

    final sideBySide = find.text('Side-by-Side');
    if (sideBySide.evaluate().isNotEmpty) {
      await tester.tap(sideBySide.first);
      await rec.animate(14);
      await rec.hold(86);
    }
    ctrl.toggleLatestForkCompare();
    await rec.animate(10);
  });

  // Beat 7: Editorial Settings + smooth Warm Sepia to Warm Dark theme shift.
  await rec.beat('Beat 7: Settings & Warm Dark Theme', () async {
    ctrl.openSettings(SettingsTab.appearance);
    // Advance past FolioFadeSlide's initial opacity-0 frame to avoid a blank flash.
    await tester.pump(_kFrameStep);
    await rec.animate(14);
    await rec.hold(74);

    // Smooth 60 fps crossfade into settled Warm Dark Settings (zero mixed-theme lag).
    await rec.crossfadeAfterSettle(() async {
      await ctrl.applySettingMutation(
        const EngineSettingMutation.textValue('theme', 'night'),
        quiet: true,
      );
      await tester.pumpAndSettle();
    }, frames: 18);
    await rec.hold(80);

    // Smooth 60 fps crossfade back to live chat in Warm Dark.
    await rec.crossfadeAfterSettle(() async {
      ctrl.closeSettings();
      await tester.pumpAndSettle();
    }, frames: 16);
    await rec.hold(90);
  });

  // Beat 8: Seamless pixel-identical 60 fps loop back to Warm Sepia Editorial Welcome.
  await rec.beat('Beat 8: Seamless Loop Wrap', () async {
    await rec.crossfadeAfterSettle(() async {
      await ctrl.applySettingMutation(
        const EngineSettingMutation.textValue('theme', 'day'),
        quiet: true,
      );
      await tester.tap(find.text('New chat').first);
      await tester.pumpAndSettle();
    }, frames: 20);
    await rec.hold(14);
  });
}

Future<void> _recordLiveStreamingBeat(
  WidgetTester tester,
  GalleryGateway gw,
  _DemoRecorder rec,
) async {
  gw.emit(const RunStartedEvent(threadId: 't-1', nodeId: 'live-demo'));
  await rec.animate(8);

  gw.emit(
    const ThinkingDeltaEvent(
      threadId: 't-1',
      nodeId: 'live-demo',
      delta: 'Checking WAL frame count and concurrent reader latency.',
    ),
  );
  await rec.animate(18);

  gw.emit(
    const ToolExecutionUpdatedEvent(
      threadId: 't-1',
      runId: 'run-demo',
      callId: 'c-read',
      toolName: 'read',
      riskTier: 'tier0_read_only',
      status: 'completed',
      summary: 'read crates/bistre-storage/src/wal.rs',
      outputText: '212 lines',
    ),
  );
  await rec.animate(16);

  gw.emit(
    const ToolExecutionUpdatedEvent(
      threadId: 't-1',
      runId: 'run-demo',
      callId: 'c-bench',
      toolName: 'shell',
      riskTier: 'tier2_side_effect',
      status: 'running',
      summary: 'cargo bench -p bistre-storage wal_checkpoint',
      outputText: '',
    ),
  );
  await _scrollFeedSmoothly(tester, rec, targetFraction: 1.0, steps: 20);
  await rec.animate(16);

  gw.emit(
    const ToolExecutionUpdatedEvent(
      threadId: 't-1',
      runId: 'run-demo',
      callId: 'c-bench',
      toolName: 'shell',
      riskTier: 'tier2_side_effect',
      status: 'completed',
      summary: 'cargo bench -p bistre-storage wal_checkpoint',
      outputText: 'p95 1.4 ms across 8 readers',
    ),
  );
  await rec.animate(14);

  // Small chunks stay below LiveTurnNotifier.elasticThreshold (28 chars) so the
  // 60 fps streaming renderer reveals tokens at its calm natural reading pace.
  const chunks = <String>[
    '**PASSIVE** ',
    'checkpoints ',
    'keep p95 ',
    'read latency ',
    'at `1.4 ms` ',
    'with 8 ',
    'concurrent ',
    'readers. ',
    'Schedule ',
    '`TRUNCATE` ',
    'only when ',
    'the WAL exceeds 32 MB.',
  ];
  for (final chunk in chunks) {
    gw.emit(
      DeltaBatchEvent(threadId: 't-1', nodeId: 'live-demo', textDelta: chunk),
    );
    await rec.animate(5);
  }
  // Allow the 60 fps streaming typewriter to finish draining the full sentence.
  await rec.animate(22);
  await _scrollFeedSmoothly(tester, rec, targetFraction: 1.0, steps: 14);
  await rec.hold(90);

  gw.emit(
    const RunFinishedEvent(
      threadId: 't-1',
      nodeId: 'live-demo',
      cancelled: false,
    ),
  );
  await rec.animate(12);
}

Future<void> _typeGradually(
  WidgetTester tester,
  _DemoRecorder rec,
  Finder field,
  String text, {
  required int framesPerChar,
}) async {
  final start = rec.frameCount;
  for (var end = 1; end <= text.length; end++) {
    await tester.enterText(field, text.substring(0, end));
    await rec.animateRaw(framesPerChar);
  }
  rec.recordSegment('typing', start, rec.frameCount);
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
  final startPx = pos.pixels;
  final endPx = pos.maxScrollExtent * targetFraction;
  final startFrame = rec.frameCount;
  for (var i = 1; i <= steps; i++) {
    final t = i / steps;
    final eased = t * t * (3 - 2 * t);
    pos.jumpTo(startPx + (endPx - startPx) * eased);
    await rec.captureFrame();
  }
  rec.recordSegment('motion', startFrame, rec.frameCount);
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
  final List<Map<String, Object>> _beats = <Map<String, Object>>[];
  List<Map<String, Object>>? _activeSegments;

  void prepareOutputDir() {
    if (!writeDisk) return;
    if (outDir.existsSync()) {
      for (final f in outDir.listSync().whereType<File>()) {
        if (f.path.endsWith('.png') || f.path.endsWith('.json')) {
          f.deleteSync();
        }
      }
    } else {
      outDir.createSync(recursive: true);
    }
  }

  Future<void> beat(String name, Future<void> Function() body) async {
    final startFrame = frameCount;
    final segments = <Map<String, Object>>[];
    _activeSegments = segments;
    await body();
    _activeSegments = null;
    _beats.add(<String, Object>{
      'name': name,
      'start_frame': startFrame,
      'end_frame': frameCount,
      'segments': segments,
    });
  }

  void recordSegment(String kind, int startFrame, int endFrame) {
    if (endFrame <= startFrame) return;
    _activeSegments?.add(<String, Object>{
      'kind': kind,
      'start_frame': startFrame,
      'end_frame': endFrame,
    });
  }

  void writeManifest() {
    if (!writeDisk) return;
    final manifest = <String, Object>{
      'fps': 60.0,
      'total_frames': frameCount,
      'beats': _beats,
    };
    File('${outDir.path}/demo_beats.json')
        .writeAsStringSync('${jsonEncode(manifest)}\n');
  }

  Future<void> animateRaw(int frames) async {
    for (var i = 0; i < frames; i++) {
      await captureFrame();
    }
  }

  Future<void> animate(int frames) async {
    final start = frameCount;
    Uint8List? prevBytes;
    var lastMovingEnd = start;
    for (var i = 0; i < frames; i++) {
      final bytes = await captureFrame();
      if (!writeDisk || bytes == null) {
        lastMovingEnd = frameCount;
        continue;
      }
      if (prevBytes == null || !_bytesEqual(prevBytes, bytes)) {
        lastMovingEnd = frameCount;
      }
      prevBytes = bytes;
    }
    if (lastMovingEnd > start) {
      recordSegment('motion', start, lastMovingEnd);
    }
    if (lastMovingEnd < frameCount) {
      recordSegment('hold', lastMovingEnd, frameCount);
    }
  }

  static bool _bytesEqual(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  Future<void> hold(int frames) async {
    if (frames <= 0) return;
    final start = frameCount;
    final firstBytes = await captureFrame();
    if (!writeDisk || firstBytes == null) {
      for (var i = 1; i < frames; i++) {
        await tester.pump(_kFrameStep);
        frameCount++;
      }
      recordSegment('hold', start, frameCount);
      return;
    }
    for (var i = 1; i < frames; i++) {
      await tester.pump(_kFrameStep);
      final idx = frameCount++;
      final name = 'frame_${idx.toString().padLeft(4, '0')}.png';
      File('${outDir.path}/$name').writeAsBytesSync(firstBytes);
    }
    recordSegment('hold', start, frameCount);
  }

  /// Smooth 60 fps cubic-eased crossfade across an instantaneous theme/surface switch
  /// settled with `pumpAndSettle()`, eliminating both hard cuts and mixed-theme lag.
  Future<void> crossfadeAfterSettle(
    Future<void> Function() settleTransition, {
    required int frames,
  }) async {
    final start = frameCount;
    if (!writeDisk) {
      await settleTransition();
      frameCount += frames;
      recordSegment('motion', start, frameCount);
      return;
    }

    ui.Image? fromImg;
    ui.Image? toImg;
    await tester.runAsync(() async {
      final ro =
          boundaryKey.currentContext!.findRenderObject()!
              as RenderRepaintBoundary;
      fromImg = await ro.toImage();
    });

    await settleTransition();

    await tester.runAsync(() async {
      final ro =
          boundaryKey.currentContext!.findRenderObject()!
              as RenderRepaintBoundary;
      toImg = await ro.toImage();
    });

    final from = fromImg;
    final to = toImg;
    if (from == null || to == null) {
      from?.dispose();
      to?.dispose();
      return;
    }

    final width = to.width;
    final height = to.height;
    await tester.runAsync(() async {
      try {
        for (var i = 1; i <= frames; i++) {
          // Keep crossfade alpha in [0.05, 0.95] so the immediately following
          // settled `hold()` frame (alpha=1.0) is never coalesced into the
          // penultimate blend frame by lossy WebP delta encoding.
          final t = i / (frames + 1);
          final eased = 0.05 + 0.90 * (t * t * (3 - 2 * t));
          final recorder = ui.PictureRecorder();
          final canvas = Canvas(recorder);
          canvas.drawImage(from, Offset.zero, Paint());
          canvas.drawImage(
            to,
            Offset.zero,
            Paint()..color = const Color(0xFFFFFFFF).withValues(alpha: eased),
          );
          final picture = recorder.endRecording();
          final blended = await picture.toImage(width, height);
          picture.dispose();
          final data = await blended.toByteData(format: ui.ImageByteFormat.png);
          blended.dispose();
          final idx = frameCount++;
          if (data != null) {
            final name = 'frame_${idx.toString().padLeft(4, '0')}.png';
            File('${outDir.path}/$name')
                .writeAsBytesSync(data.buffer.asUint8List());
          }
        }
      } finally {
        from.dispose();
        to.dispose();
      }
    });
    recordSegment('motion', start, frameCount);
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
