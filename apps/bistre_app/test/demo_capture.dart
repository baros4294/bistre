/// Deterministic 60 fps end-to-end showcase captures for:
/// - `docs/assets/bistre-demo-60fps.mp4` (desktop 1920x1080, 1.5x DPR)
/// - `docs/assets/bistre-demo-mobile-60fps.mp4` (mobile 1080x2340, 3.0x DPR)
/// - `docs/assets/bistre-demo-desktop.png` and `docs/assets/bistre-demo-mobile.png`
///
/// Regenerate cleanly from the repository root with:
///   just demo-mp4
/// Or manually:
///   cd apps/bistre_app && BISTRE_CAPTURE_DEMO=1 flutter test --no-pub test/demo_capture.dart
///   python3 tools/assemble_demo_mp4.py --all
library;

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/main.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'gallery_sheets.dart' show seedMultiKeyProvider;
import 'support/demo_pointer_overlay.dart';
import 'support/gallery_harness.dart';
import 'support/gallery_scenes.dart';
import 'support/shell_harness.dart' show configureTestView;

const Size _kDesktopPhysicalSize = Size(1920, 1080);
const double _kDesktopDevicePixelRatio = 1.5;

const Size _kMobilePhysicalSize = Size(1080, 2340);
const double _kMobileDevicePixelRatio = 3.0;

const Duration _kFrameStep = Duration(milliseconds: 16);

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await loadBundledFonts();
  });

  testWidgets('demo: deterministic 60 fps end-to-end Bistre showcase', (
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

    final pointer = DemoPointerController(
      mode: DemoPointerMode.desktopCursor,
      initialPosition: const Offset(760, 460),
    );
    final recorder = _DemoRecorder(
      tester: tester,
      boundaryKey: GlobalKey(),
      outDir: Directory('build/demo_frames'),
      devicePixelRatio: _kDesktopDevicePixelRatio,
      writeDisk: Platform.environment['BISTRE_CAPTURE_DEMO'] == '1',
    );
    recorder.prepareOutputDir();

    await tester.pumpWidget(
      RepaintBoundary(
        key: recorder.boundaryKey,
        child: Stack(
          textDirection: TextDirection.ltr,
          fit: StackFit.expand,
          children: <Widget>[
            BistreApp(l10nController: l10n, folioController: ctrl),
            DemoPointerOverlay(controller: pointer),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();

    await _recordDesktopShowcase(tester, ctrl, gw, l10n, recorder, pointer);

    expect(tester.takeException(), isNull);
    expect(recorder.frameCount, greaterThan(400));

    pointer.dispose();
    ctrl.dispose();
    await gw.shutdown();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
  });

  testWidgets('demo: deterministic 60 fps mobile Bistre showcase', (
    tester,
  ) async {
    resetGalleryView(tester);
    configureTestView(tester, _kMobilePhysicalSize, registerTearDown: false);
    tester.view.devicePixelRatio = _kMobileDevicePixelRatio;

    final (ctrl, gw, l10n) = await bootGalleryController(
      clock: galleryClock,
      fixtures: _seedDemoFixtures,
    );
    l10n.setLocale('en');

    final pointer = DemoPointerController(
      mode: DemoPointerMode.mobileTouch,
      initialPosition: const Offset(180, 560),
    );
    final recorder = _DemoRecorder(
      tester: tester,
      boundaryKey: GlobalKey(),
      outDir: Directory('build/demo_frames_mobile'),
      devicePixelRatio: _kMobileDevicePixelRatio,
      writeDisk: Platform.environment['BISTRE_CAPTURE_DEMO'] == '1',
    );
    recorder.prepareOutputDir();

    await tester.pumpWidget(
      RepaintBoundary(
        key: recorder.boundaryKey,
        child: Stack(
          textDirection: TextDirection.ltr,
          fit: StackFit.expand,
          children: <Widget>[
            BistreApp(l10nController: l10n, folioController: ctrl),
            DemoPointerOverlay(controller: pointer),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();

    await _recordMobileShowcase(tester, ctrl, gw, l10n, recorder, pointer);

    expect(tester.takeException(), isNull);
    expect(recorder.frameCount, greaterThan(400));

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
  BistreLocalizationController l10n,
  _DemoRecorder rec,
  DemoPointerController ptr,
) async {
  // Beat 1: Clean Home / Editorial Welcome centerpiece in Warm Sepia.
  await ctrl.threadController.createNewFolio();
  await tester.pumpAndSettle();
  await rec.hold(96);

  // Beat 2: Quiet borderless composer interaction on Welcome (1-char-at-a-time).
  final composerField = find.descendant(
    of: find.byType(FolioComposer),
    matching: find.byType(EditableText),
  );
  await _glideAndTap(tester, rec, ptr, composerField, fadeIn: true);
  await rec.animate(6);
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
  await rec.animate(8);

  // Beat 3: Sidebar thread switch + Thought VSYNC disclosure + Shared Todo Ledger + @ mentions.
  await _glideAndTap(tester, rec, ptr, find.text('Refactor SQLite WAL actor'));
  await rec.animate(12);
  await ctrl.refreshTodos();
  await ctrl.libraryController.ensureLibraryLoaded();
  await rec.animate(8);
  await rec.hold(48);

  // Expand and collapse the VSYNC Thought 2s disclosure row.
  final thoughtToggle = find.textContaining('Thought');
  if (thoughtToggle.evaluate().isNotEmpty) {
    await _glideAndTap(tester, rec, ptr, thoughtToggle);
    await rec.animate(12);
    await rec.hold(84);
    await _glideAndTap(tester, rec, ptr, thoughtToggle);
    await rec.animate(10);
  }

  // Expand and collapse the Shared Todo Ledger.
  final todoToggle = find.byKey(const Key('shared_todo_ledger_toggle'));
  if (todoToggle.evaluate().isNotEmpty) {
    await _glideAndTap(tester, rec, ptr, todoToggle);
    await rec.animate(12);
    await rec.hold(84);
    await _glideAndTap(tester, rec, ptr, todoToggle);
    await rec.animate(10);
  }

  // Live @ context mention popup above the docked composer.
  await _glideAndTap(tester, rec, ptr, composerField);
  await tester.enterText(composerField, '@');
  await rec.animate(12);
  await rec.hold(84);
  await tester.enterText(composerField, '');
  FocusManager.instance.primaryFocus?.unfocus();
  await rec.animate(10);

  // Park cursor quietly in the right margin during live token streaming.
  await _glidePointer(rec, ptr, const Offset(1120, 420), steps: 8);

  // Beat 4: Live streaming reply (Thinking + Tool timeline + 60 fps token stream).
  await _recordLiveStreamingBeat(tester, gw, rec);

  // Beat 5: Sidebar switch to Rich Technical Artifacts (LaTeX, GFM Table, Mermaid).
  await _glideAndTap(
    tester,
    rec,
    ptr,
    find.text('Architecture & Benchmark Report'),
  );
  await rec.animate(10);
  await _scrollFeedSmoothly(tester, rec, targetFraction: 0.0, steps: 2);
  await rec.hold(72);
  await _scrollFeedSmoothly(tester, rec, targetFraction: 1.0, steps: 36);
  await rec.hold(90);

  // Beat 6: Studio Workbench (Work + Files tabs) & full-width Diff Review.
  await _glideAndTap(tester, rec, ptr, find.text('Refactor SQLite WAL actor'));
  await rec.animate(10);

  final studioBtn = find.byKey(
    const ValueKey<String>('chat_header_studio_btn'),
  );
  if (studioBtn.evaluate().isNotEmpty) {
    await _glideAndTap(tester, rec, ptr, studioBtn);
  } else {
    ctrl.openStudioPane();
  }
  await rec.animate(12);
  await rec.hold(84);

  final filesTab = find.text(l10n.t(L10nKey.studioTabFiles));
  if (filesTab.evaluate().isNotEmpty) {
    await _glideAndTap(tester, rec, ptr, filesTab);
  } else {
    ctrl.setWorkbenchTab(WorkbenchTab.files);
  }
  await rec.animate(8);
  await rec.hold(84);

  // Close Studio completely so Diff Review spans the full reading column.
  if (studioBtn.evaluate().isNotEmpty) {
    await _glideAndTap(tester, rec, ptr, studioBtn);
  } else {
    ctrl.toggleWorkbench();
  }
  await rec.animate(10);

  // Full-width Diff Review: Diff-Highlight -> Side-by-Side transition.
  ctrl.toggleLatestForkCompare();
  await rec.animate(12);
  await _scrollFeedSmoothly(tester, rec, targetFraction: 1.0, steps: 12);
  await rec.hold(84);

  final sideBySide = find.text('Side-by-Side');
  if (sideBySide.evaluate().isNotEmpty) {
    await _glideAndTap(tester, rec, ptr, sideBySide);
    await rec.animate(10);
    await rec.hold(90);
  }
  ctrl.toggleLatestForkCompare();
  await rec.animate(8);

  // Beat 7: Editorial Settings + clean Warm Sepia -> Warm Dark theme shift.
  final settingsBtn = find.text(l10n.t(L10nKey.settingsTitle));
  if (settingsBtn.evaluate().isNotEmpty) {
    final target = tester.getCenter(settingsBtn.first);
    final dist = (target - ptr.value.position).distance;
    await _glidePointer(
      rec,
      ptr,
      target,
      steps: (dist / 85.0).round().clamp(6, 9),
    );
    await _clickEffect(rec, ptr, () async {
      await tester.tap(settingsBtn.first);
      // Skip the initial opacity=0 frame of FolioFadeSlide so zero blank frames appear.
      await tester.pump(_kFrameStep);
    });
    await rec.animate(10);
    final appearanceTab = find.text(l10n.t(L10nKey.settingsTabAppearance));
    if (appearanceTab.evaluate().isNotEmpty) {
      await _glideAndTap(tester, rec, ptr, appearanceTab);
      await rec.animate(8);
    }
  } else {
    ctrl.openSettings(SettingsTab.appearance);
    await tester.pump(_kFrameStep);
    await rec.animate(12);
  }
  await rec.hold(84);

  final themeTrigger = find.text(
    l10n.t(L10nKey.settingsAppearancePresetWarmSepia),
  );
  if (themeTrigger.evaluate().isNotEmpty) {
    await _glidePointer(
      rec,
      ptr,
      tester.getCenter(themeTrigger.first),
      steps: 8,
    );
    await _clickEffect(rec, ptr, () async {
      await _switchThemeCleanly(tester, ctrl, 'night');
      ptr.setDark(true);
    });
  } else {
    await _switchThemeCleanly(tester, ctrl, 'night');
    ptr.setDark(true);
  }
  await rec.hold(84);

  // Return to live chat in Warm Dark.
  final backToChat = find.text(l10n.t(L10nKey.settingsBackToChat));
  if (backToChat.evaluate().isNotEmpty) {
    await _glideAndTap(tester, rec, ptr, backToChat);
  } else {
    ctrl.closeSettings();
  }
  await rec.animate(10);
  await rec.hold(90);

  // Beat 8: Seamless pixel-identical loop back to Warm Sepia Editorial Welcome.
  await _switchThemeCleanly(tester, ctrl, 'day');
  ptr.setDark(false);
  final newChatRow = find.text('New chat');
  if (newChatRow.evaluate().isNotEmpty) {
    await _glideAndTap(tester, rec, ptr, newChatRow);
  }
  await rec.animate(10);
  await _fadeOutPointer(rec, ptr, steps: 5);
  await tester.pumpAndSettle();
  await rec.captureFrame();
}

Future<void> _recordMobileShowcase(
  WidgetTester tester,
  FolioController ctrl,
  GalleryGateway gw,
  BistreLocalizationController l10n,
  _DemoRecorder rec,
  DemoPointerController ptr,
) async {
  // Beat 1: Spotless portrait Editorial Welcome in Warm Sepia.
  await ctrl.threadController.createNewFolio();
  await tester.pumpAndSettle();
  await rec.hold(90);

  // Beat 2: Streamlined mobile composer dock + typing.
  final composerField = find.descendant(
    of: find.byType(FolioComposer),
    matching: find.byType(EditableText),
  );
  await _touchTap(tester, rec, ptr, composerField, fadeIn: true);
  await rec.animate(6);
  await _typeGradually(
    tester,
    rec,
    composerField,
    'Compare SQLite WAL checkpoints',
    framesPerChar: 2,
  );
  await rec.hold(42);
  await tester.enterText(composerField, '');
  FocusManager.instance.primaryFocus?.unfocus();
  await rec.animate(8);

  // Beat 3: Mobile sidebar drawer VSYNC open/close.
  final sidebarToggle = find.bySemanticsLabel(l10n.t(L10nKey.sidebarToggle));
  await _touchTap(tester, rec, ptr, sidebarToggle);
  await rec.animate(11);
  await tester.pumpAndSettle();
  await rec.hold(60);

  await _touchTap(tester, rec, ptr, find.text('Refactor SQLite WAL actor'));
  await rec.animate(11);
  await tester.pumpAndSettle();
  await ctrl.refreshTodos();
  await ctrl.libraryController.ensureLibraryLoaded();
  await rec.animate(6);
  await _scrollFeedSmoothly(tester, rec, targetFraction: 0.0, steps: 2);
  await rec.hold(48);

  // Beat 4: Thought VSYNC disclosure + live streaming reply on mobile.
  final thoughtToggle = find.textContaining('Thought');
  if (thoughtToggle.evaluate().isNotEmpty) {
    await _touchTap(tester, rec, ptr, thoughtToggle);
    await rec.animate(8);
    await rec.hold(60);
    await _touchTap(tester, rec, ptr, thoughtToggle);
    await rec.animate(8);
  }

  // Fade touch contact indicator during passive token streaming.
  await _fadeOutPointer(rec, ptr, steps: 4);
  await _recordLiveStreamingBeat(tester, gw, rec, mobileTouch: ptr);

  // Beat 5: Rich Technical Artifacts (LaTeX, GFM Table, Mermaid) with thumb scroll.
  await _touchTap(tester, rec, ptr, sidebarToggle, fadeIn: true);
  await rec.animate(11);
  await tester.pumpAndSettle();
  await _touchTap(
    tester,
    rec,
    ptr,
    find.text('Architecture & Benchmark Report'),
  );
  await rec.animate(11);
  await tester.pumpAndSettle();
  await _scrollFeedSmoothly(tester, rec, targetFraction: 0.0, steps: 2);
  await rec.hold(60);
  await _scrollFeedWithTouch(
    tester,
    rec,
    ptr,
    targetFraction: 1.0,
    steps: 22,
    startPoint: const Offset(205, 560),
    endPoint: const Offset(190, 230),
  );
  await rec.hold(78);

  // Beat 6: Mobile Settings root list -> Appearance -> Warm Dark theme shift -> Chat.
  await _touchTap(tester, rec, ptr, sidebarToggle);
  await rec.animate(11);
  await tester.pumpAndSettle();

  final settingsBtn = find.text(l10n.t(L10nKey.settingsTitle));
  if (settingsBtn.evaluate().isNotEmpty) {
    final target = tester.getCenter(settingsBtn.first);
    final dist = (target - ptr.value.position).distance;
    await _glidePointer(
      rec,
      ptr,
      target,
      steps: (dist / 58.0).round().clamp(5, 8),
    );
    await _clickEffect(rec, ptr, () async {
      await tester.tap(settingsBtn.first);
      // Skip initial opacity=0 frame of FolioFadeSlide so zero blank frames appear.
      await tester.pump(_kFrameStep);
    });
    await rec.animate(10);
    await tester.pumpAndSettle();
    await rec.hold(60);

    final appearanceCard = find.text(l10n.t(L10nKey.settingsTabAppearance));
    if (appearanceCard.evaluate().isNotEmpty) {
      await _touchTap(tester, rec, ptr, appearanceCard);
      await rec.animate(10);
      await tester.pumpAndSettle();
      await rec.hold(60);
    }
  } else {
    ctrl.openSettings(SettingsTab.appearance);
    await tester.pump(_kFrameStep);
    await rec.animate(10);
    await rec.hold(60);
  }

  final themeTrigger = find.text(
    l10n.t(L10nKey.settingsAppearancePresetWarmSepia),
  );
  if (themeTrigger.evaluate().isNotEmpty) {
    await _glidePointer(
      rec,
      ptr,
      tester.getCenter(themeTrigger.first),
      steps: 7,
    );
    await _clickEffect(rec, ptr, () async {
      await _switchThemeCleanly(tester, ctrl, 'night');
      ptr.setDark(true);
    });
  } else {
    await _switchThemeCleanly(tester, ctrl, 'night');
    ptr.setDark(true);
  }
  await rec.hold(72);

  // Step back from Appearance -> Settings root -> live chat in Warm Dark.
  final backToSettings = find.text(l10n.t(L10nKey.settingsTitle));
  if (backToSettings.evaluate().isNotEmpty) {
    await _touchTap(tester, rec, ptr, backToSettings);
    await rec.animate(8);
  }
  final backToChat = find.text(l10n.t(L10nKey.settingsBackToChat));
  if (backToChat.evaluate().isNotEmpty) {
    await _touchTap(tester, rec, ptr, backToChat);
  } else {
    ctrl.closeSettings();
  }
  await rec.animate(8);
  await _fadeOutPointer(rec, ptr, steps: 4);
  await tester.pumpAndSettle();
  await rec.hold(78);

  // Beat 7: Seamless pixel-identical loop back to Warm Sepia Editorial Welcome.
  await _switchThemeCleanly(tester, ctrl, 'day');
  ptr.setDark(false);
  final welcomeThread = ctrl.threads
      .where((t) => t.title == 'New chat')
      .firstOrNull;
  if (welcomeThread != null) {
    await ctrl.threadController.selectThread(welcomeThread.id);
  }
  await rec.animate(8);
  await tester.pumpAndSettle();
  await rec.captureFrame();
}

/// Glides the desktop cursor smoothly at 60 fps to [finder], renders a tactile
/// press with a fine hairline ring, and taps the widget.
Future<void> _glideAndTap(
  WidgetTester tester,
  _DemoRecorder rec,
  DemoPointerController ptr,
  Finder finder, {
  bool fadeIn = false,
}) async {
  final target = tester.getCenter(finder.first);
  final dist = (target - ptr.value.position).distance;
  final steps = (dist / 72.0).round().clamp(8, 12);
  await _glidePointer(rec, ptr, target, steps: steps, fadeIn: fadeIn);
  await _clickEffect(rec, ptr, () => tester.tap(finder.first));
}

/// Moves the mobile touch indicator cleanly to [finder], renders press compression
/// and a clean hairline tap release ripple, and taps the widget.
Future<void> _touchTap(
  WidgetTester tester,
  _DemoRecorder rec,
  DemoPointerController ptr,
  Finder finder, {
  bool fadeIn = false,
}) async {
  final target = tester.getCenter(finder.first);
  final dist = (target - ptr.value.position).distance;
  final steps = (dist / 52.0).round().clamp(6, 10);
  await _glidePointer(rec, ptr, target, steps: steps, fadeIn: fadeIn);
  await _clickEffect(rec, ptr, () => tester.tap(finder.first));
}

Future<void> _glidePointer(
  _DemoRecorder rec,
  DemoPointerController ptr,
  Offset target, {
  required int steps,
  bool fadeIn = false,
  bool withTrail = false,
}) async {
  final start = ptr.value.position;
  final delta = target - start;
  final dist = delta.distance;
  // Subtle perpendicular arc so trajectories feel hand-guided rather than mechanical.
  final arcMag = math.min(dist * 0.06, 18.0);
  final perp = dist > 1.0
      ? Offset(-delta.dy / dist, delta.dx / dist) * arcMag
      : Offset.zero;
  final startOpacity = fadeIn ? 0.0 : ptr.value.opacity;
  final trail = <Offset>[];
  for (var i = 1; i <= steps; i++) {
    final t = i / steps;
    final eased = t < 0.5
        ? 4.0 * t * t * t
        : 1.0 - math.pow(-2.0 * t + 2.0, 3).toDouble() / 2.0;
    final arc = math.sin(eased * math.pi);
    final pos = Offset.lerp(start, target, eased)! + perp * arc;
    if (withTrail) {
      trail.add(pos);
      if (trail.length > 7) trail.removeAt(0);
    }
    final opacity = fadeIn
        ? (startOpacity + (1.0 - startOpacity) * math.min(1.0, t * 2.0))
        : 1.0;
    ptr.update(
      position: pos,
      opacity: opacity,
      press: 0.0,
      ringProgress: 0.0,
      clearRingCenter: true,
      trail: withTrail ? List<Offset>.unmodifiable(trail) : const <Offset>[],
    );
    await rec.captureFrame();
  }
}

Future<void> _clickEffect(
  _DemoRecorder rec,
  DemoPointerController ptr,
  Future<void> Function() action,
) async {
  final center = ptr.value.position;
  // Tactile press compression (2 frames down).
  for (final press in const <double>[0.55, 1.0]) {
    ptr.update(
      opacity: 1.0,
      press: press,
      ringProgress: 0.0,
      ringCenter: center,
      trail: const <Offset>[],
    );
    await rec.captureFrame();
  }

  await action();

  // Release + restrained expanding hairline ring (5 frames).
  const releaseSteps = 5;
  for (var i = 1; i <= releaseSteps; i++) {
    final t = i / releaseSteps;
    final press = math.max(0.0, 1.0 - t * 2.2);
    ptr.update(
      opacity: 1.0,
      press: press,
      ringProgress: t,
      ringCenter: center,
      trail: const <Offset>[],
    );
    await rec.captureFrame();
  }
  ptr.update(
    press: 0.0,
    ringProgress: 0.0,
    clearRingCenter: true,
    trail: const <Offset>[],
  );
}

Future<void> _fadeOutPointer(
  _DemoRecorder rec,
  DemoPointerController ptr, {
  required int steps,
}) async {
  final startOpacity = ptr.value.opacity;
  if (startOpacity <= 0.001) return;
  for (var i = 1; i <= steps; i++) {
    final t = i / steps;
    ptr.update(
      opacity: startOpacity * (1.0 - t),
      press: 0.0,
      ringProgress: 0.0,
      clearRingCenter: true,
      trail: const <Offset>[],
    );
    await rec.captureFrame();
  }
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
  // Settle BistreMotion.micro/travelling cross-fades before capturing the new palette.
  await tester.pump(const Duration(milliseconds: 240));
  await tester.pump(_kFrameStep);
}

Future<void> _recordLiveStreamingBeat(
  WidgetTester tester,
  GalleryGateway gw,
  _DemoRecorder rec, {
  DemoPointerController? mobileTouch,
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
  if (mobileTouch != null) {
    await _scrollFeedWithTouch(
      tester,
      rec,
      mobileTouch,
      targetFraction: 1.0,
      steps: 14,
      startPoint: const Offset(230, 560),
      endPoint: const Offset(224, 390),
    );
  } else {
    await _scrollFeedSmoothly(tester, rec, targetFraction: 1.0, steps: 14);
  }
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
  await rec.animate(12);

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
  // Drain every remaining VSYNC character reveal so the final sentence finishes cleanly
  // before holding on the completed streamed reply.
  await rec.animate(30);
  await _scrollFeedSmoothly(tester, rec, targetFraction: 1.0, steps: 10);
  await rec.hold(90);

  gw.emit(
    const RunFinishedEvent(
      threadId: 't-1',
      nodeId: 'live-demo',
      cancelled: false,
    ),
  );
  await rec.animate(10);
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

/// Scrolls the active feed smoothly while rendering a tactile thumb contact ring
/// and subtle tapered motion trail along the swipe gesture.
Future<void> _scrollFeedWithTouch(
  WidgetTester tester,
  _DemoRecorder rec,
  DemoPointerController ptr, {
  required double targetFraction,
  required int steps,
  required Offset startPoint,
  required Offset endPoint,
}) async {
  final feed = find.bySubtype<CustomScrollView>();
  if (feed.evaluate().isEmpty) return;
  final scrollable = find.descendant(
    of: feed.first,
    matching: find.byType(Scrollable),
  );
  if (scrollable.evaluate().isEmpty) return;
  final pos = tester.state<ScrollableState>(scrollable.first).position;
  final startScroll = pos.pixels;
  final endScroll = pos.maxScrollExtent * targetFraction;

  // Engage thumb contact at startPoint.
  ptr.update(
    position: startPoint,
    opacity: 0.75,
    press: 0.5,
    ringProgress: 0.0,
    clearRingCenter: true,
    trail: <Offset>[startPoint],
  );
  await rec.captureFrame();

  final trail = <Offset>[startPoint];
  for (var i = 1; i <= steps; i++) {
    final t = i / steps;
    final eased = t * t * (3 - 2 * t);
    pos.jumpTo(startScroll + (endScroll - startScroll) * eased);

    final finger = Offset.lerp(startPoint, endPoint, eased)!;
    trail.add(finger);
    if (trail.length > 8) trail.removeAt(0);
    // Keep contact compressed during drag, easing off gently in the final 15%.
    final lift = t > 0.85 ? ((t - 0.85) / 0.15) : 0.0;
    ptr.update(
      position: finger,
      opacity: 1.0 - 0.25 * lift,
      press: 0.9 * (1.0 - lift),
      ringProgress: 0.0,
      clearRingCenter: true,
      trail: List<Offset>.unmodifiable(trail),
    );
    await rec.captureFrame();
  }

  // Clear trail cleanly on finger lift.
  ptr.update(
    opacity: 0.85,
    press: 0.0,
    ringProgress: 0.0,
    clearRingCenter: true,
    trail: const <Offset>[],
  );
  await rec.captureFrame();
}

class _DemoRecorder {
  _DemoRecorder({
    required this.tester,
    required this.boundaryKey,
    required this.outDir,
    required this.devicePixelRatio,
    required this.writeDisk,
  });

  final WidgetTester tester;
  final GlobalKey boundaryKey;
  final Directory outDir;
  final double devicePixelRatio;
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
      final img = await ro.toImage(pixelRatio: devicePixelRatio);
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
