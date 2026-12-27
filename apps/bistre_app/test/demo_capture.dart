/// Deterministic 60 fps end-to-end showcase captures for:
/// - `docs/assets/bistre-demo-60fps.webp` (Desktop Full HD `1920x1080` with animated cursor)
/// - `docs/assets/bistre-demo-mobile-60fps.webp` (Mobile portrait `588x1266` with thumb tracking)
///
/// Regenerate cleanly from the repository root with:
///   just demo-webp
/// Or manually:
///   cd apps/bistre_app && BISTRE_CAPTURE_DEMO=1 flutter test --no-pub test/demo_capture.dart
///   python3 tools/assemble_demo_webp.py
///   python3 tools/assemble_demo_webp.py \
///     --frames-dir apps/bistre_app/build/demo_mobile_frames \
///     --output docs/assets/bistre-demo-mobile-60fps.webp \
///     --width 588 --height 1266
library;

import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/motion/sidebar_drawer_host.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/main.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'gallery_sheets.dart' show seedMultiKeyProvider;
import 'support/gallery_harness.dart';
import 'support/gallery_scenes.dart';
import 'support/shell_harness.dart' show configureTestView;

const Size _kDesktopPhysicalSize = Size(1920, 1080);
const double _kDesktopDevicePixelRatio = 1.5;

const Size _kMobilePhysicalSize = Size(588, 1266);
const double _kMobileDevicePixelRatio = 1.5;

const Duration _kFrameStep = Duration(milliseconds: 16);

void main() {
  setUpAll(loadBundledFonts);

  testWidgets('demo: deterministic 60 fps end-to-end Bistre desktop showcase', (
    tester,
  ) async {
    resetGalleryView(tester);
    configureTestView(tester, _kDesktopPhysicalSize, registerTearDown: false);
    tester.view.devicePixelRatio = _kDesktopDevicePixelRatio;

    final (ctrl, gw, l10n) = await bootGalleryController(
      clock: galleryClock,
      fixtures: _seedDemoFixtures,
    );
    l10n.setLocale('en');

    final pointer = _DemoPointerController(
      style: _PointerStyle.desktop,
      initialPosition: const Offset(680, 420),
    );
    final recorder = _DemoRecorder(
      tester: tester,
      boundaryKey: GlobalKey(),
      outDir: Directory('build/demo_frames'),
      pixelRatio: _kDesktopDevicePixelRatio,
      writeDisk: Platform.environment['BISTRE_CAPTURE_DEMO'] == '1',
      pointer: pointer,
    );
    recorder.prepareOutputDir();

    await tester.pumpWidget(
      RepaintBoundary(
        key: recorder.boundaryKey,
        child: Stack(
          fit: StackFit.expand,
          textDirection: TextDirection.ltr,
          children: <Widget>[
            BistreApp(l10nController: l10n, folioController: ctrl),
            _DemoPointerOverlay(controller: pointer),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();

    await _recordDesktopShowcase(tester, ctrl, gw, recorder, pointer);

    expect(tester.takeException(), isNull);
    expect(recorder.frameCount, greaterThan(400));

    pointer.dispose();
    ctrl.dispose();
    await gw.shutdown();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
  });

  testWidgets('demo: deterministic 60 fps portrait mobile Bistre showcase', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    resetGalleryView(tester);
    configureTestView(tester, _kMobilePhysicalSize, registerTearDown: false);
    tester.view.devicePixelRatio = _kMobileDevicePixelRatio;

    final (ctrl, gw, l10n) = await bootGalleryController(
      clock: galleryClock,
      fixtures: _seedDemoFixtures,
    );
    l10n.setLocale('en');

    final pointer = _DemoPointerController(
      style: _PointerStyle.touch,
      initialPosition: const Offset(270, 620),
      initialVisible: false,
    );
    final recorder = _DemoRecorder(
      tester: tester,
      boundaryKey: GlobalKey(),
      outDir: Directory('build/demo_mobile_frames'),
      pixelRatio: _kMobileDevicePixelRatio,
      writeDisk: Platform.environment['BISTRE_CAPTURE_DEMO'] == '1',
      pointer: pointer,
    );
    recorder.prepareOutputDir();

    await tester.pumpWidget(
      RepaintBoundary(
        key: recorder.boundaryKey,
        child: Stack(
          fit: StackFit.expand,
          textDirection: TextDirection.ltr,
          children: <Widget>[
            BistreApp(l10nController: l10n, folioController: ctrl),
            _DemoPointerOverlay(controller: pointer),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();

    await _recordMobileShowcase(tester, ctrl, gw, recorder, pointer);

    expect(tester.takeException(), isNull);
    expect(recorder.frameCount, greaterThan(350));

    pointer.dispose();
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

Future<void> _recordDesktopShowcase(
  WidgetTester tester,
  FolioController ctrl,
  GalleryGateway gw,
  _DemoRecorder rec,
  _DemoPointerController ptr,
) async {
  const restPos = Offset(680, 420);

  // Beat 1: Clean Home / Editorial Welcome centerpiece in Warm Sepia.
  await ctrl.threadController.createNewFolio();
  await tester.pumpAndSettle();
  await rec.hold(96);

  // Beat 2: Quiet borderless composer interaction on Welcome (1-char-at-a-time).
  final composerField = find.descendant(
    of: find.byType(FolioComposer),
    matching: find.byType(EditableText),
  );
  await _cursorTapFinder(tester, rec, ptr, composerField);
  await rec.animate(10);
  await _typeGradually(
    tester,
    rec,
    composerField,
    'Compare SQLite WAL checkpoints',
    framesPerChar: 2,
  );
  await rec.hold(44);
  await tester.enterText(composerField, '');
  FocusManager.instance.primaryFocus?.unfocus();
  await rec.animate(10);

  // Beat 3: Sidebar thread switch + Thought VSYNC disclosure + Shared Todo Ledger + @ mentions.
  await _cursorTapFinder(
    tester,
    rec,
    ptr,
    find.text('Refactor SQLite WAL actor').first,
  );
  await rec.animate(14);
  await ctrl.refreshTodos();
  await ctrl.libraryController.ensureLibraryLoaded();
  await rec.animate(10);
  await rec.hold(48);

  // Expand and collapse the VSYNC Thought 2s disclosure row.
  final thoughtToggle = find.textContaining('Thought');
  if (thoughtToggle.evaluate().isNotEmpty) {
    await _cursorTapFinder(tester, rec, ptr, thoughtToggle.first);
    await rec.animate(16);
    await rec.hold(84);
    await _cursorTapFinder(tester, rec, ptr, thoughtToggle.first);
    await rec.animate(14);
  }

  // Expand and collapse the Shared Todo Ledger.
  final todoToggle = find.byKey(const Key('shared_todo_ledger_toggle'));
  if (todoToggle.evaluate().isNotEmpty) {
    await _cursorTapFinder(tester, rec, ptr, todoToggle);
    await rec.animate(16);
    await rec.hold(84);
    await _cursorTapFinder(tester, rec, ptr, todoToggle);
    await rec.animate(14);
  }

  // Live @ context mention popup above the docked composer.
  await _cursorTapFinder(tester, rec, ptr, composerField);
  await tester.enterText(composerField, '@');
  await rec.animate(14);
  await rec.hold(84);
  await tester.enterText(composerField, '');
  FocusManager.instance.primaryFocus?.unfocus();
  await rec.animate(12);

  // Beat 4: Live streaming reply (Thinking + Tool timeline + 60 fps token stream).
  await _movePointerTo(rec, ptr, const Offset(860, 440), steps: 14);
  await _recordLiveStreamingBeat(tester, gw, rec);

  // Beat 5: Sidebar switch to Rich Technical Artifacts (LaTeX, GFM Table, Mermaid).
  await _cursorTapFinder(
    tester,
    rec,
    ptr,
    find.text('Architecture & Benchmark Report').first,
  );
  await rec.animate(16);
  await _scrollFeedSmoothly(tester, rec, targetFraction: 0.0, steps: 2);
  await _movePointerTo(rec, ptr, const Offset(760, 380), steps: 10);
  await rec.hold(72);
  await _scrollFeedSmoothly(tester, rec, targetFraction: 1.0, steps: 36);
  await rec.hold(90);

  // Beat 6: Studio Workbench (Work + Files tabs) & full-width Diff Review.
  await _cursorTapFinder(
    tester,
    rec,
    ptr,
    find.text('Refactor SQLite WAL actor').first,
  );
  await rec.animate(16);

  final studioBtn = find.byKey(const ValueKey('chat_header_studio_btn'));
  if (studioBtn.evaluate().isNotEmpty) {
    await _cursorTapFinder(tester, rec, ptr, studioBtn.first);
  } else {
    ctrl.openStudioPane();
  }
  await rec.animate(18);
  await rec.hold(84);

  final filesTab = find.text('Files');
  if (filesTab.evaluate().isNotEmpty) {
    await _cursorTapFinder(tester, rec, ptr, filesTab.first);
  } else {
    ctrl.setWorkbenchTab(WorkbenchTab.files);
  }
  await rec.animate(14);
  await rec.hold(84);

  // Close Studio completely so Diff Review spans the full reading column.
  if (studioBtn.evaluate().isNotEmpty) {
    await _cursorTapFinder(tester, rec, ptr, studioBtn.first);
  } else {
    ctrl.toggleWorkbench();
  }
  await rec.animate(16);

  // Full-width Diff Review: Diff-Highlight -> Side-by-Side transition.
  ctrl.toggleLatestForkCompare();
  await rec.animate(14);
  await _scrollFeedSmoothly(tester, rec, targetFraction: 1.0, steps: 18);
  await rec.hold(84);

  final sideBySide = find.text('Side-by-Side');
  if (sideBySide.evaluate().isNotEmpty) {
    await _cursorTapFinder(tester, rec, ptr, sideBySide.first);
    await rec.animate(18);
    await rec.hold(90);
  }
  ctrl.toggleLatestForkCompare();
  await rec.animate(14);

  // Beat 7: Editorial Settings + clean Warm Sepia -> Warm Dark theme shift.
  final settingsBtn = find.text('Settings');
  if (settingsBtn.evaluate().isNotEmpty) {
    await _movePointerTo(rec, ptr, tester.getCenter(settingsBtn.last));
    await _animateCursorClick(rec, ptr, () async {
      ctrl.openSettings(SettingsTab.appearance);
      // Skip the initial opacity=0 frame of FolioFadeSlide so zero blank frames appear.
      await tester.pump(_kFrameStep);
      await tester.pump(_kFrameStep);
    });
  } else {
    ctrl.openSettings(SettingsTab.appearance);
    await tester.pump(_kFrameStep);
    await tester.pump(_kFrameStep);
  }
  await rec.animate(14);
  await rec.hold(84);

  final warmDarkCard = find.text('Warm Dark');
  if (warmDarkCard.evaluate().isNotEmpty) {
    await _movePointerTo(rec, ptr, tester.getCenter(warmDarkCard.first));
    await _animateCursorClick(rec, ptr, () async {
      await _switchThemeCleanly(tester, ctrl, 'night');
    });
  } else {
    await _switchThemeCleanly(tester, ctrl, 'night');
  }
  await rec.animate(14);
  await rec.hold(84);

  // Return to live chat in Warm Dark.
  final backToChat = find.text('Chat');
  if (backToChat.evaluate().isNotEmpty) {
    await _cursorTapFinder(tester, rec, ptr, backToChat.first);
  } else {
    ctrl.closeSettings();
  }
  await rec.animate(16);
  await rec.hold(90);

  // Beat 8: Seamless pixel-identical loop back to Warm Sepia Editorial Welcome.
  await _switchThemeCleanly(tester, ctrl, 'day');
  final newChatRow = find.text('New chat');
  if (newChatRow.evaluate().isNotEmpty) {
    await _cursorTapFinder(tester, rec, ptr, newChatRow.first);
  }
  await _movePointerTo(rec, ptr, restPos, steps: 16);
  await rec.animate(16);
  await tester.pumpAndSettle();
  ptr.clearEffects();
  await rec.captureFrame();
}

Future<void> _recordMobileShowcase(
  WidgetTester tester,
  FolioController ctrl,
  GalleryGateway gw,
  _DemoRecorder rec,
  _DemoPointerController ptr,
) async {
  // Beat 1: Editorial Welcome on phone + streamlined mobile composer dock (Warm Sepia).
  await ctrl.threadController.createNewFolio();
  await tester.pumpAndSettle();
  ptr.setVisible(false);
  await rec.hold(84);

  final composerField = find.descendant(
    of: find.byType(FolioComposer),
    matching: find.byType(EditableText),
  );
  await _thumbTapFinder(tester, rec, ptr, composerField);
  await rec.animate(10);
  await _fadeOutThumb(rec, ptr);
  await _typeGradually(
    tester,
    rec,
    composerField,
    'Check WAL latency',
    framesPerChar: 2,
  );
  await rec.hold(42);
  await tester.enterText(composerField, '');
  FocusManager.instance.primaryFocus?.unfocus();
  await rec.animate(10);

  // Beat 2: Smooth left-edge swipe with thumb tracking to open the mobile sidebar drawer.
  await _thumbSwipe(
    tester,
    rec,
    ptr,
    from: const Offset(14, 240),
    to: const Offset(280, 240),
    steps: 10,
  );
  await rec.animate(8);
  expect(find.text('Refactor SQLite WAL actor'), findsWidgets);
  await _fadeOutThumb(rec, ptr);
  await rec.hold(54);

  // Tap thread inside the open mobile sidebar drawer.
  await _thumbTapFinder(
    tester,
    rec,
    ptr,
    find.descendant(
      of: find.byType(FolioSidebar),
      matching: find.text('Refactor SQLite WAL actor'),
    ),
  );
  await rec.animate(8);
  await ctrl.refreshTodos();
  await ctrl.libraryController.ensureLibraryLoaded();
  await _fadeOutThumb(rec, ptr);
  await rec.hold(48);

  // Beat 3: VSYNC Thought disclosure + live streaming + thumb-tracked vertical scroll over artifacts.
  final thoughtToggle = find.textContaining('Thought');
  expect(thoughtToggle, findsWidgets);
  await _thumbTapFinder(tester, rec, ptr, thoughtToggle.first);
  await rec.animate(10);
  await _fadeOutThumb(rec, ptr);
  await rec.hold(66);
  await _thumbTapFinder(tester, rec, ptr, thoughtToggle.first);
  await rec.animate(8);
  await _fadeOutThumb(rec, ptr);

  // Live streaming reply on mobile.
  await _recordLiveStreamingBeat(tester, gw, rec, holdFrames: 72);

  // Open drawer via swipe & switch to Rich Technical Artifacts for thumb-tracked scroll.
  await _thumbSwipe(
    tester,
    rec,
    ptr,
    from: const Offset(14, 240),
    to: const Offset(280, 240),
    steps: 10,
  );
  await rec.animate(6);
  await _thumbTapFinder(
    tester,
    rec,
    ptr,
    find.descendant(
      of: find.byType(FolioSidebar),
      matching: find.text('Architecture & Benchmark Report'),
    ),
  );
  await rec.animate(8);
  await _scrollFeedSmoothly(tester, rec, targetFraction: 0.0, steps: 2);
  await _fadeOutThumb(rec, ptr);
  await rec.hold(48);

  // Smooth thumb-tracked upward scroll gesture through LaTeX / GFM Table / Mermaid.
  await _thumbScrollFeed(
    tester,
    rec,
    ptr,
    targetFraction: 1.0,
    steps: 18,
    startThumb: const Offset(250, 620),
    endThumb: const Offset(250, 260),
  );
  await _fadeOutThumb(rec, ptr);
  await rec.hold(72);

  // Beat 4: Mobile Settings & Warm Sepia -> Warm Dark shift, then seamless loop back.
  await _thumbSwipe(
    tester,
    rec,
    ptr,
    from: const Offset(14, 240),
    to: const Offset(280, 240),
    steps: 10,
  );
  await rec.animate(6);

  final settingsRow = find.descendant(
    of: find.byType(FolioSidebar),
    matching: find.text('Settings'),
  );
  if (settingsRow.evaluate().isNotEmpty) {
    await _thumbTapFinder(tester, rec, ptr, settingsRow.last);
  } else {
    ctrl.openSettings();
  }
  await tester.pump(_kFrameStep);
  await tester.pump(_kFrameStep);
  await rec.animate(8);
  await _fadeOutThumb(rec, ptr);
  await rec.hold(60);

  // Tap Appearance card in Mobile Settings list.
  final appearanceCard = find.text('Appearance');
  if (appearanceCard.evaluate().isNotEmpty) {
    await _thumbTapFinder(tester, rec, ptr, appearanceCard.first);
    await rec.animate(12);
    await _fadeOutThumb(rec, ptr);
    await rec.hold(48);
  } else {
    ctrl.openSettings(SettingsTab.appearance);
    await rec.animate(10);
  }

  // Tap Warm Dark theme card and settle cleanly.
  final warmDarkCard = find.text('Warm Dark');
  if (warmDarkCard.evaluate().isNotEmpty) {
    final target = tester.getCenter(warmDarkCard.first);
    await _showThumbAt(rec, ptr, target);
    await _animateThumbTap(rec, ptr, () async {
      await _switchThemeCleanly(tester, ctrl, 'night');
    });
  } else {
    await _switchThemeCleanly(tester, ctrl, 'night');
  }
  await rec.animate(10);
  await _fadeOutThumb(rec, ptr);
  await rec.hold(72);

  // Return to live chat in Warm Dark via the header Chat button.
  final backToChat = find.text('Chat');
  if (backToChat.evaluate().isNotEmpty) {
    await _thumbTapFinder(tester, rec, ptr, backToChat.first);
    await _fadeOutThumb(rec, ptr);
  } else {
    ctrl.closeSettings();
  }
  await rec.animate(12);
  await rec.hold(72);

  // Seamless pixel-identical loop back to Warm Sepia Editorial Welcome.
  await _switchThemeCleanly(tester, ctrl, 'day');
  await ctrl.threadController.createNewFolio();
  FocusManager.instance.primaryFocus?.unfocus();
  await tester.pumpAndSettle(
    const Duration(milliseconds: 100),
    EnginePhase.sendSemanticsUpdate,
    const Duration(seconds: 3),
  );
  ptr.setVisible(false);
  ptr.clearEffects();
  await rec.captureFrame();
}

/// Applies a theme change and settles `EaseDecoration` / `AnimatedContainer` tweens
/// off-camera so the recording never captures contrast ghosting frames.
Future<void> _switchThemeCleanly(
  WidgetTester tester,
  FolioController ctrl,
  String themeId,
) async {
  await ctrl.applySettingMutation(
    EngineSettingMutation.textValue('theme', themeId),
    quiet: true,
  );
  await tester.pump(const Duration(milliseconds: 240));
  await tester.pump(_kFrameStep);
}

Future<void> _recordLiveStreamingBeat(
  WidgetTester tester,
  GalleryGateway gw,
  _DemoRecorder rec, {
  int holdFrames = 90,
}) async {
  gw.emit(const RunStartedEvent(threadId: 't-1', nodeId: 'live-demo'));
  await rec.animate(8);

  gw.emit(
    const ThinkingDeltaEvent(
      threadId: 't-1',
      nodeId: 'live-demo',
      delta: 'Checking WAL frame count and concurrent reader latency.',
    ),
  );
  await rec.animate(22);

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
  await _scrollFeedSmoothly(tester, rec, targetFraction: 1.0, steps: 14);
  await rec.animate(14);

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

  const chunks = <String>[
    '**PASSIVE** ',
    'checkpoints ',
    'keep ',
    'p95 read ',
    'latency at ',
    '`1.4 ms` ',
    'with 8 ',
    'concurrent ',
    'readers. ',
    'Schedule ',
    '`TRUNCATE` ',
    'only when ',
    'the WAL ',
    'exceeds ',
    '32 MB.',
  ];
  for (final chunk in chunks) {
    gw.emit(
      DeltaBatchEvent(threadId: 't-1', nodeId: 'live-demo', textDelta: chunk),
    );
    await rec.animate(5);
  }
  await rec.animate(32);
  await _scrollFeedSmoothly(tester, rec, targetFraction: 1.0, steps: 10);
  await rec.hold(holdFrames);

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
  for (var end = 1; end <= text.length; end++) {
    await tester.enterText(field, text.substring(0, end));
    await rec.animate(framesPerChar);
  }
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

Future<void> _thumbScrollFeed(
  WidgetTester tester,
  _DemoRecorder rec,
  _DemoPointerController ptr, {
  required double targetFraction,
  required int steps,
  required Offset startThumb,
  required Offset endThumb,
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

  await _showThumbAt(rec, ptr, startThumb);
  ptr.setPressed(true);
  ptr.triggerRipple(startThumb);
  await rec.animate(3);

  for (var i = 1; i <= steps; i++) {
    final t = i / steps;
    final eased = t * t * (3 - 2 * t);
    final thumbPos = Offset.lerp(startThumb, endThumb, eased)!;
    ptr.setPosition(thumbPos, recordTrail: true);
    pos.jumpTo(startPx + (endPx - startPx) * eased);
    await rec.captureFrame();
  }
  ptr.setPressed(false);
  await rec.animate(8);
}

Future<void> _movePointerTo(
  _DemoRecorder rec,
  _DemoPointerController ptr,
  Offset target, {
  int? steps,
  bool recordTrail = false,
}) async {
  final start = ptr.position;
  final dist = (target - start).distance;
  final count = steps ?? (10 + (dist / 70.0).round()).clamp(10, 17);
  if (dist < 1.5) {
    ptr.setPosition(target, recordTrail: recordTrail);
    return;
  }
  for (var i = 1; i <= count; i++) {
    final t = i / count;
    // Cubic ease-in-out for natural cursor acceleration and deceleration.
    final double eased = t < 0.5
        ? 4 * t * t * t
        : 1 - math.pow(-2 * t + 2, 3) / 2;
    ptr.setPosition(
      Offset.lerp(start, target, eased)!,
      recordTrail: recordTrail,
    );
    await rec.captureFrame();
  }
}

Future<void> _animateCursorClick(
  _DemoRecorder rec,
  _DemoPointerController ptr,
  Future<void> Function() action,
) async {
  await rec.animate(2);
  ptr.setPressed(true);
  ptr.triggerRipple(ptr.position);
  await rec.animate(3);
  await action();
  await rec.animate(2);
  ptr.setPressed(false);
}

Future<void> _cursorTapFinder(
  WidgetTester tester,
  _DemoRecorder rec,
  _DemoPointerController ptr,
  Finder finder,
) async {
  if (finder.evaluate().isEmpty) return;
  final resolved = finder.first;
  final target = tester.getCenter(resolved);
  await _movePointerTo(rec, ptr, target);
  await _animateCursorClick(rec, ptr, () => tester.tap(resolved));
}

Future<void> _showThumbAt(
  _DemoRecorder rec,
  _DemoPointerController ptr,
  Offset target,
) async {
  if (!ptr.visible) {
    ptr.setPosition(target);
    ptr.setVisible(true);
    for (var i = 1; i <= 4; i++) {
      ptr.setOpacity(i / 4.0);
      await rec.captureFrame();
    }
  } else {
    ptr.setOpacity(1.0);
    await _movePointerTo(rec, ptr, target, steps: 14, recordTrail: true);
  }
}

Future<void> _fadeOutThumb(
  _DemoRecorder rec,
  _DemoPointerController ptr,
) async {
  if (!ptr.visible) return;
  for (var i = 3; i >= 0; i--) {
    ptr.setOpacity(i / 4.0);
    await rec.captureFrame();
  }
  ptr.setVisible(false);
  ptr.clearEffects();
}

Future<void> _animateThumbTap(
  _DemoRecorder rec,
  _DemoPointerController ptr,
  Future<void> Function() action,
) async {
  ptr.setPressed(true);
  ptr.triggerRipple(ptr.position);
  await rec.animate(4);
  await action();
  await rec.animate(3);
  ptr.setPressed(false);
}

Future<void> _thumbTapFinder(
  WidgetTester tester,
  _DemoRecorder rec,
  _DemoPointerController ptr,
  Finder finder,
) async {
  if (finder.evaluate().isEmpty) return;
  final resolved = finder.first;
  final target = tester.getCenter(resolved);
  await _showThumbAt(rec, ptr, target);
  await _animateThumbTap(rec, ptr, () => tester.tap(resolved));
}

Future<void> _thumbSwipe(
  WidgetTester tester,
  _DemoRecorder rec,
  _DemoPointerController ptr, {
  required Offset from,
  required Offset to,
  required int steps,
}) async {
  final hostFinder = find.byType(InteractiveSidebarHost);
  final hostCtrl = hostFinder.evaluate().isNotEmpty
      ? tester.widget<InteractiveSidebarHost>(hostFinder.first).controller
      : null;
  await _showThumbAt(rec, ptr, from);
  ptr.setPressed(true);
  ptr.triggerRipple(from);
  final gesture = await tester.startGesture(from);
  await rec.animate(2);

  var openedViaController = false;
  for (var i = 1; i <= steps; i++) {
    final t = i / steps;
    final eased = t * t * (3 - 2 * t);
    final next = Offset.lerp(from, to, eased)!;
    await gesture.moveTo(next);
    if (i == 2 &&
        hostCtrl != null &&
        !hostCtrl.isOpen &&
        hostCtrl.progress < 0.05) {
      hostCtrl.open();
      openedViaController = true;
    }
    ptr.setPosition(next, recordTrail: true);
    await rec.captureFrame();
  }
  await gesture.up();
  ptr.setPressed(false);
  if (!openedViaController &&
      hostCtrl != null &&
      !hostCtrl.isOpen &&
      hostCtrl.progress < 0.1) {
    hostCtrl.open();
  }
}

enum _PointerStyle { desktop, touch }

class _ClickRipple {
  _ClickRipple(this.center);

  final Offset center;
  int age = 0;
  static const int maxAge = 15;

  double get progress => (age / maxAge).clamp(0.0, 1.0);
  bool get expired => age >= maxAge;
}

class _TrailDot {
  _TrailDot(this.position);

  final Offset position;
  int age = 0;
  static const int maxAge = 10;

  double get progress => (age / maxAge).clamp(0.0, 1.0);
  bool get expired => age >= maxAge;
}

class _DemoPointerController extends ChangeNotifier {
  _DemoPointerController({
    required this.style,
    required Offset initialPosition,
    bool initialVisible = true,
  }) : _position = initialPosition,
       _visible = initialVisible,
       _opacity = initialVisible ? 1.0 : 0.0;

  final _PointerStyle style;
  Offset _position;
  bool _visible;
  bool _pressed = false;
  double _opacity;
  double _pressScale = 1.0;

  final List<_ClickRipple> _ripples = <_ClickRipple>[];
  final List<_TrailDot> _trail = <_TrailDot>[];

  Offset get position => _position;
  bool get visible => _visible;
  bool get pressed => _pressed;
  double get opacity => _opacity;
  double get pressScale => _pressScale;
  List<_ClickRipple> get ripples => _ripples;
  List<_TrailDot> get trail => _trail;

  bool get hasActiveEffects =>
      _ripples.isNotEmpty ||
      _trail.isNotEmpty ||
      (_pressScale - 1.0).abs() > 0.01;

  void setPosition(Offset value, {bool recordTrail = false}) {
    if (recordTrail && (value - _position).distance >= 2.0) {
      _trail.add(_TrailDot(_position));
      if (_trail.length > 10) {
        _trail.removeAt(0);
      }
    }
    _position = value;
    notifyListeners();
  }

  void setVisible(bool value) {
    _visible = value;
    if (!value) {
      _pressed = false;
      _opacity = 0.0;
    }
    notifyListeners();
  }

  void setOpacity(double value) {
    _opacity = value.clamp(0.0, 1.0);
    notifyListeners();
  }

  void setPressed(bool value) {
    _pressed = value;
    notifyListeners();
  }

  void triggerRipple(Offset center) {
    _ripples.add(_ClickRipple(center));
    notifyListeners();
  }

  void clearEffects() {
    _ripples.clear();
    _trail.clear();
    _pressed = false;
    _pressScale = 1.0;
    notifyListeners();
  }

  void tick() {
    var dirty = false;
    final targetScale = _pressed ? 0.86 : 1.0;
    if ((_pressScale - targetScale).abs() > 0.005) {
      _pressScale += (targetScale - _pressScale) * 0.45;
      dirty = true;
    } else if (_pressScale != targetScale) {
      _pressScale = targetScale;
      dirty = true;
    }
    if (_ripples.isNotEmpty) {
      for (final r in _ripples) {
        r.age++;
      }
      _ripples.removeWhere((r) => r.expired);
      dirty = true;
    }
    if (_trail.isNotEmpty) {
      for (final d in _trail) {
        d.age++;
      }
      _trail.removeWhere((d) => d.expired);
      dirty = true;
    }
    if (dirty) {
      notifyListeners();
    }
  }
}

class _DemoPointerOverlay extends StatelessWidget {
  const _DemoPointerOverlay({required this.controller});

  final _DemoPointerController controller;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: AnimatedBuilder(
        animation: controller,
        builder: (context, _) => CustomPaint(
          painter: _DemoPointerPainter(controller),
          size: Size.infinite,
        ),
      ),
    );
  }
}

class _DemoPointerPainter extends CustomPainter {
  _DemoPointerPainter(this.ctrl);

  final _DemoPointerController ctrl;

  @override
  void paint(Canvas canvas, Size size) {
    if (ctrl.style == _PointerStyle.desktop) {
      _paintDesktopRipples(canvas);
      if (ctrl.visible && ctrl.opacity > 0.0) {
        _paintDesktopCursor(canvas);
      }
    } else {
      _paintTouchTrail(canvas);
      _paintTouchRipples(canvas);
      if (ctrl.visible && ctrl.opacity > 0.0) {
        _paintTouchThumb(canvas);
      }
    }
  }

  void _paintDesktopRipples(Canvas canvas) {
    for (final r in ctrl.ripples) {
      final p = r.progress;
      final eased = 1.0 - math.pow(1.0 - p, 2).toDouble();
      final radius = 4.0 + 20.0 * eased;
      final alpha = (1.0 - p) * 0.58;
      final ringPaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.2 - 1.2 * p
        ..color = Color.fromRGBO(186, 108, 56, alpha);
      canvas.drawCircle(r.center, radius, ringPaint);
      if (p < 0.45) {
        final fillAlpha = (1.0 - p / 0.45) * 0.16;
        final fillPaint = Paint()
          ..style = PaintingStyle.fill
          ..color = Color.fromRGBO(186, 108, 56, fillAlpha);
        canvas.drawCircle(r.center, radius * 0.72, fillPaint);
      }
    }
  }

  void _paintDesktopCursor(Canvas canvas) {
    canvas.save();
    canvas.translate(ctrl.position.dx, ctrl.position.dy);
    canvas.scale(ctrl.pressScale, ctrl.pressScale);

    // Classic crisp macOS/desktop pointer arrow anchored with tip at (0, 0).
    final arrow = Path()
      ..moveTo(0.0, 0.0)
      ..lineTo(0.0, 20.0)
      ..lineTo(4.7, 15.6)
      ..lineTo(8.3, 22.8)
      ..lineTo(11.3, 21.3)
      ..lineTo(7.7, 14.2)
      ..lineTo(14.5, 13.9)
      ..close();

    // Soft drop shadow for clean legibility on both light and dark themes.
    canvas.save();
    canvas.translate(1.2, 2.2);
    final shadowPaint = Paint()
      ..color = Color.fromRGBO(0, 0, 0, 0.34 * ctrl.opacity)
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2.6);
    canvas.drawPath(arrow, shadowPaint);
    canvas.restore();

    // High-contrast outer white stroke.
    final outlinePaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.4
      ..strokeJoin = StrokeJoin.round
      ..strokeCap = StrokeCap.round
      ..color = Color.fromRGBO(255, 255, 255, 0.96 * ctrl.opacity);
    canvas.drawPath(arrow, outlinePaint);

    // Crisp near-black interior fill.
    final fillPaint = Paint()
      ..style = PaintingStyle.fill
      ..color = Color.fromRGBO(22, 20, 18, 0.98 * ctrl.opacity);
    canvas.drawPath(arrow, fillPaint);

    canvas.restore();
  }

  void _paintTouchTrail(Canvas canvas) {
    for (final dot in ctrl.trail) {
      final p = dot.progress;
      final alpha = (1.0 - p) * 0.24;
      final radius = 12.0 * (1.0 - p * 0.65);
      final paint = Paint()
        ..style = PaintingStyle.fill
        ..color = Color.fromRGBO(196, 114, 62, alpha);
      canvas.drawCircle(dot.position, radius, paint);
    }
  }

  void _paintTouchRipples(Canvas canvas) {
    for (final r in ctrl.ripples) {
      final p = r.progress;
      final eased = 1.0 - math.pow(1.0 - p, 2).toDouble();
      final radius = 15.0 + 24.0 * eased;
      final alpha = (1.0 - p) * 0.56;
      final paint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.4 - 1.4 * p
        ..color = Color.fromRGBO(196, 114, 62, alpha);
      canvas.drawCircle(r.center, radius, paint);
    }
  }

  void _paintTouchThumb(Canvas canvas) {
    final center = ctrl.position;
    final op = ctrl.opacity;
    final baseRadius = (ctrl.pressed ? 17.5 : 20.5) * ctrl.pressScale;

    // Soft outer shadow so the thumb pad is clear on both Warm Sepia and Warm Dark.
    final shadowPaint = Paint()
      ..color = Color.fromRGBO(0, 0, 0, 0.20 * op)
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 5.0);
    canvas.drawCircle(center + const Offset(0, 2), baseRadius, shadowPaint);

    // Translucent radial thumb pad.
    final fillAlpha = (ctrl.pressed ? 0.34 : 0.22) * op;
    final radial = Paint()
      ..shader = ui.Gradient.radial(center, baseRadius, <Color>[
        Color.fromRGBO(210, 128, 72, fillAlpha * 1.25),
        Color.fromRGBO(196, 114, 62, fillAlpha * 0.65),
      ]);
    canvas.drawCircle(center, baseRadius, radial);

    // Crisp translucent rim.
    final rimPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = ctrl.pressed ? 2.2 : 1.6
      ..color = Color.fromRGBO(
        255,
        250,
        245,
        (ctrl.pressed ? 0.88 : 0.72) * op,
      );
    canvas.drawCircle(center, baseRadius, rimPaint);

    // Subtle accent outer ring.
    final accentRim = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2
      ..color = Color.fromRGBO(196, 114, 62, (ctrl.pressed ? 0.85 : 0.60) * op);
    canvas.drawCircle(center, baseRadius + 1.0, accentRim);

    // Tactile inner contact dot.
    final corePaint = Paint()
      ..style = PaintingStyle.fill
      ..color = Color.fromRGBO(
        255,
        252,
        248,
        (ctrl.pressed ? 0.92 : 0.72) * op,
      );
    canvas.drawCircle(center, ctrl.pressed ? 4.6 : 3.8, corePaint);
  }

  @override
  bool shouldRepaint(covariant _DemoPointerPainter oldDelegate) => true;
}

class _DemoRecorder {
  _DemoRecorder({
    required this.tester,
    required this.boundaryKey,
    required this.outDir,
    required this.pixelRatio,
    required this.writeDisk,
    this.pointer,
  });

  final WidgetTester tester;
  final GlobalKey boundaryKey;
  final Directory outDir;
  final double pixelRatio;
  final bool writeDisk;
  final _DemoPointerController? pointer;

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
    var remaining = frames;
    // Drain any in-flight cursor ripple or touch trail before locking static hold bytes.
    while (remaining > 1 && (pointer?.hasActiveEffects ?? false)) {
      await captureFrame();
      remaining--;
    }
    final firstBytes = await captureFrame();
    if (!writeDisk || firstBytes == null) {
      for (var i = 1; i < remaining; i++) {
        await tester.pump(_kFrameStep);
        frameCount++;
      }
      return;
    }
    for (var i = 1; i < remaining; i++) {
      await tester.pump(_kFrameStep);
      final idx = frameCount++;
      final name = 'frame_${idx.toString().padLeft(4, '0')}.png';
      File('${outDir.path}/$name').writeAsBytesSync(firstBytes);
    }
  }

  Future<Uint8List?> captureFrame() async {
    pointer?.tick();
    await tester.pump(_kFrameStep);
    final idx = frameCount++;
    if (!writeDisk) return null;
    Uint8List? bytes;
    await tester.runAsync(() async {
      final ro =
          boundaryKey.currentContext!.findRenderObject()!
              as RenderRepaintBoundary;
      final img = await ro.toImage(pixelRatio: pixelRatio);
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
