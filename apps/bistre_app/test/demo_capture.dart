/// Deterministic 60 fps end-to-end showcase captures for:
/// - `docs/assets/bistre-demo-60fps.mp4` (desktop 1920x1080, 1.5x DPR)
/// - `docs/assets/bistre-demo-mobile-60fps.mp4` (mobile 1080x2340, 3.0x DPR)
/// - `docs/assets/bistre-demo-desktop.png` and `docs/assets/bistre-demo-mobile.png`
///
/// Regenerate cleanly from the repository root with:
///   just demo-mp4
/// Or manually:
///   cd apps/bistre_app && BISTRE_CAPTURE_DEMO=1 flutter test --no-pub --timeout=none test/demo_capture.dart
///   python3 tools/assemble_demo_mp4.py --all
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/main.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'gallery_sheets.dart' show seedMultiKeyProvider;
import 'support/demo_caption_overlay.dart';
import 'support/demo_pointer_overlay.dart';
import 'support/fake_context.dart' show kTestChatModel, kTestProModel;
import 'support/gallery_harness.dart';
import 'support/gallery_scenes.dart';
import 'support/recording_stub_gateway.dart' show StubCall;
import 'support/shell_harness.dart' show configureTestView;

const Size _kDesktopPhysicalSize = Size(1920, 1080);
const double _kDesktopDevicePixelRatio = 1.5;

const Size _kMobilePhysicalSize = Size(1080, 2340);
const double _kMobileDevicePixelRatio = 3.0;

const Duration _kFrameStep = Duration(milliseconds: 16);

// Human-paced timing baselines at 60 fps (1 frame = 16.67 ms, 60 frames = 1.0 s).
// 1. Visual reaction (~250 ms) + target recognition (~200-350 ms) = ~500 ms.
const int _kReactionFrames = 30;
// 2. Pointer/touch cadence: pre-click hover (250 ms), press hold (133 ms),
//    and post-click settle (233 ms animated ring/spring drain + 200 ms hold = 433 ms).
const int _kPreClickHoverFrames = 15;
const int _kPressHoldFrames = 8;
const int _kPostClickAnimateFrames = 14;
const int _kPostClickSettleHoldFrames = 12;
// 3. Comprehension dwells grounded in ~200-250 WPM reading + visual fixations.
const int _kCleanLaunchHoldFrames =
    48; // 0.8 s spotless hero absorption before first caption.
const int _kWelcomeOrientationHoldFrames =
    114; // 1.9 s welcome orientation with caption visible.
const int _kSimpleDwellFrames = 90; // 1.5 s toggles, menus, and simple states.
const int _kScreenDwellFrames = 165; // 2.75 s new screens, modals, and tabs.
const int _kRichContentDwellFrames =
    180; // 3.0 s rich artifacts and dark-mode views.
const int _kStreamedReplyDwellFrames =
    195; // 3.25 s completed streamed replies.
const int _kFinalHeroHoldFrames = 165; // 2.75 s settled hero before loop wrap.

const String _kDemoPrompt = 'Compare SQLite WAL checkpoint modes';

const Set<String> _kFastDigraphs = <String>{
  'th',
  'he',
  'in',
  'er',
  'an',
  're',
  'on',
  'at',
  'en',
  'es',
  'st',
  'ar',
  'te',
  'co',
  'om',
  'mp',
  'pa',
  'ch',
  'ec',
  'ck',
  'po',
  'oi',
  'nt',
  'ts',
  'mo',
  'od',
  'de',
};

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
      initialPosition: const Offset(760, 460),
    );
    final caption = DemoCaptionController();
    final recorder = _DemoRecorder(
      tester: tester,
      boundaryKey: GlobalKey(),
      pointer: pointer,
      caption: caption,
      outDir: Directory('build/demo_frames'),
      devicePixelRatio: _kDesktopDevicePixelRatio,
      writeDisk: Platform.environment['BISTRE_CAPTURE_DEMO'] == '1',
    );
    recorder.prepareOutputDir();

    await tester.pumpWidget(
      RepaintBoundary(
        key: recorder.boundaryKey,
        child: DemoPointerOverlay(
          controller: pointer,
          devicePixelRatio: _kDesktopDevicePixelRatio,
          child: DemoCaptionOverlay(
            controller: caption,
            themeListenable: ctrl,
            resolveTheme: () => _resolveDemoTheme(ctrl),
            child: BistreApp(l10nController: l10n, folioController: ctrl),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await _recordDesktopShowcase(
      tester,
      ctrl,
      gw,
      l10n,
      recorder,
      pointer,
      caption,
    );

    expect(tester.takeException(), isNull);
    expect(recorder.frameCount, greaterThan(400));

    caption.dispose();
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
      initialPosition: const Offset(180, 560),
    );
    final caption = DemoCaptionController(
      initialPlacement: DemoCaptionPlacement.mobileTopSafe,
    );
    final recorder = _DemoRecorder(
      tester: tester,
      boundaryKey: GlobalKey(),
      pointer: pointer,
      caption: caption,
      outDir: Directory('build/demo_frames_mobile'),
      devicePixelRatio: _kMobileDevicePixelRatio,
      writeDisk: Platform.environment['BISTRE_CAPTURE_DEMO'] == '1',
    );
    recorder.prepareOutputDir();

    await tester.pumpWidget(
      RepaintBoundary(
        key: recorder.boundaryKey,
        child: DemoTouchOverlay(
          controller: pointer,
          devicePixelRatio: _kMobileDevicePixelRatio,
          child: DemoCaptionOverlay(
            controller: caption,
            themeListenable: ctrl,
            resolveTheme: () => _resolveDemoTheme(ctrl),
            compact: true,
            child: BistreApp(l10nController: l10n, folioController: ctrl),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await _recordMobileShowcase(
      tester,
      ctrl,
      gw,
      l10n,
      recorder,
      pointer,
      caption,
    );

    expect(tester.takeException(), isNull);
    expect(recorder.frameCount, greaterThan(400));

    caption.dispose();
    pointer.dispose();
    ctrl.dispose();
    await gw.shutdown();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
  });
}

BistreThemeData _resolveDemoTheme(FolioController ctrl) =>
    ctrl.settings.theme == 'night'
    ? BistreThemeData.warmDark
    : BistreThemeData.warmSepia;

void _seedDemoFixtures(GalleryGateway gw) {
  final now = galleryClock().millisecondsSinceEpoch;
  gw.settings = gw.settings.copyWith(otaAutoCheck: false);
  seedContextAndSkills(gw);
  seedMultiKeyProvider(gw);

  // Commit the user's real typed prompt without auto-firing the generic stub reply,
  // so the deterministic 60 fps live stream responds directly to the sent prompt.
  EngineNode handleDemoSend(StubCall call) {
    final tid = call.named['threadId']! as String;
    final content = call.named['userContent']! as String;
    final user = gw.seedNode(
      threadId: tid,
      parentId: call.named['parentId'] as String?,
      role: 'user',
      content: content,
    );
    gw.emit(NodeCommittedEvent(user));
    return user;
  }

  gw
    ..on<EngineNode>('sendAndStreamReply', handleDemoSend)
    ..on<EngineNode>('sendAndStreamReplyWithContext', handleDemoSend);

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
  DemoCaptionController cap,
) async {
  // Beat 1: Clean launch / Warm Sepia Editorial Welcome.
  // Frame 0 stays spotless (no caption, no cursor) for static hero PNG & loop wrap.
  await ctrl.threadController.createNewFolio();
  await tester.pumpAndSettle();
  final welcomeThreadId = ctrl.threadStore.activeThread!.id;
  final initialThreads = List<EngineThread>.of(gw.threads);
  await rec.hold(_kCleanLaunchHoldFrames);

  await _showCaption(
    rec,
    cap,
    'Calm, local-first workspace for focused chats',
    placement: DemoCaptionPlacement.desktopTopRight,
  );
  await rec.hold(_kWelcomeOrientationHoldFrames);

  // Beat 2: Choose a model from the vertical searchable model picker.
  await _showCaption(
    rec,
    cap,
    'Pick a model from the searchable menu',
    placement: DemoCaptionPlacement.desktopTopRight,
  );
  final modelSwitcher = find.byKey(const Key('composer_model_switcher'));
  if (modelSwitcher.evaluate().isNotEmpty) {
    await _glideAndTap(tester, rec, ptr, modelSwitcher, fadeIn: true);
    await rec.hold(_kSimpleDwellFrames);

    final proModelRow = find.text(kTestProModel);
    if (proModelRow.evaluate().isNotEmpty) {
      await _glideAndTap(tester, rec, ptr, proModelRow);
      await rec.hold(42);
    }
  }

  // Beat 3: Compose and send a real prompt at ~55-65 WPM human typing speed.
  await _showCaption(
    rec,
    cap,
    'Write a prompt and send to start',
    placement: DemoCaptionPlacement.desktopTopRight,
  );
  final composerField = find.descendant(
    of: find.byType(FolioComposer),
    matching: find.byType(EditableText),
  );
  await _glideAndTap(tester, rec, ptr, composerField, fadeIn: true);
  await _typeGradually(tester, rec, composerField, _kDemoPrompt);
  await rec.hold(36);

  final sendBtn = find.bySemanticsLabel(l10n.t(L10nKey.shellComposerSend));
  if (sendBtn.evaluate().isNotEmpty) {
    await _glideAndTap(tester, rec, ptr, sendBtn);
  }
  await rec.animate(10);

  // Park cursor quietly in the right margin during live response streaming.
  await _glidePointer(
    rec,
    ptr,
    const Offset(1120, 420),
    steps: _fittsTravelFrames(
      (const Offset(1120, 420) - ptr.position).distance,
    ),
  );

  // Beat 4: Watch thinking, tool execution, and 60 fps streamed reply.
  await _showCaption(
    rec,
    cap,
    'Follow thinking, tool runs, and streamed replies',
    placement: DemoCaptionPlacement.desktopTopRight,
  );
  final liveThreadId = ctrl.threadStore.activeThread?.id ?? welcomeThreadId;
  final liveUserNodeId = gw.nodesOf(liveThreadId).lastOrNull?.id;
  await _recordLiveStreamingBeat(
    tester,
    gw,
    rec,
    threadId: liveThreadId,
    parentUserId: liveUserNodeId,
  );

  // Beat 5: Inspect saved history & rich technical artifacts (LaTeX, GFM Table, Mermaid).
  await _showCaption(
    rec,
    cap,
    'Read equations, tables, and diagrams inline',
    placement: DemoCaptionPlacement.desktopTopRight,
  );
  await _glideAndTap(
    tester,
    rec,
    ptr,
    find.text('Architecture & Benchmark Report'),
  );
  await _scrollFeedSmoothly(tester, rec, targetFraction: 0.0, steps: 2);
  await rec.hold(_kScreenDwellFrames);
  await _scrollFeedSmoothly(tester, rec, targetFraction: 1.0, steps: 72);
  await rec.hold(_kRichContentDwellFrames);

  // Beat 6: Inspect Studio Workbench (Work + Files tabs) on an active engineering thread.
  await _showCaption(
    rec,
    cap,
    'Inspect tasks and files in Studio',
    placement: DemoCaptionPlacement.desktopTopRight,
  );
  await _glideAndTap(tester, rec, ptr, find.text('Refactor SQLite WAL actor'));
  await ctrl.refreshTodos();
  await ctrl.libraryController.ensureLibraryLoaded();
  await rec.animate(10);

  final studioBtn = find.byKey(
    const ValueKey<String>('chat_header_studio_btn'),
  );
  if (studioBtn.evaluate().isNotEmpty) {
    await _glideAndTap(tester, rec, ptr, studioBtn);
  } else {
    ctrl.openStudioPane();
    await rec.animate(12);
  }
  await rec.hold(_kScreenDwellFrames);

  final filesTab = find.text(l10n.t(L10nKey.studioTabFiles));
  if (filesTab.evaluate().isNotEmpty) {
    await _glideAndTap(tester, rec, ptr, filesTab);
  } else {
    ctrl.setWorkbenchTab(WorkbenchTab.files);
    await rec.animate(8);
  }
  await rec.hold(_kScreenDwellFrames);

  if (studioBtn.evaluate().isNotEmpty) {
    await _glideAndTap(tester, rec, ptr, studioBtn);
  } else {
    ctrl.toggleWorkbench();
    await rec.animate(10);
  }

  // Beat 7: Switch cleanly between Warm Sepia and Warm Dark themes.
  await _showCaption(
    rec,
    cap,
    'Switch between Warm Sepia and Warm Dark',
    placement: DemoCaptionPlacement.desktopTopRight,
  );
  final settingsBtn = find.text(l10n.t(L10nKey.settingsTitle));
  if (settingsBtn.evaluate().isNotEmpty) {
    await _glideAndTap(
      tester,
      rec,
      ptr,
      settingsBtn,
      action: () async {
        await tester.tap(settingsBtn.first);
        // Skip the initial opacity=0 frame of FolioFadeSlide so zero blank frames appear.
        await tester.pump(_kFrameStep);
      },
    );
    final appearanceTab = find.text(l10n.t(L10nKey.settingsTabAppearance));
    if (appearanceTab.evaluate().isNotEmpty) {
      await _glideAndTap(tester, rec, ptr, appearanceTab);
    }
  } else {
    ctrl.openSettings(SettingsTab.appearance);
    await tester.pump(_kFrameStep);
    await rec.animate(12);
  }
  await rec.hold(_kSimpleDwellFrames);

  final themeTrigger = find.text(
    l10n.t(L10nKey.settingsAppearancePresetWarmSepia),
  );
  if (themeTrigger.evaluate().isNotEmpty) {
    await _glideAndTap(
      tester,
      rec,
      ptr,
      themeTrigger,
      action: () => _switchThemeCleanly(tester, ctrl, 'night'),
    );
  } else {
    await _switchThemeCleanly(tester, ctrl, 'night');
  }
  await rec.hold(_kScreenDwellFrames);

  // Return to live chat in Warm Dark.
  final backToChat = find.text(l10n.t(L10nKey.settingsBackToChat));
  if (backToChat.evaluate().isNotEmpty) {
    await _glideAndTap(tester, rec, ptr, backToChat);
  } else {
    ctrl.closeSettings();
    await rec.animate(10);
  }
  await _showCaption(
    rec,
    cap,
    'Same calm typography in Warm Dark',
    placement: DemoCaptionPlacement.desktopTopRight,
  );
  await rec.hold(_kRichContentDwellFrames);

  // Beat 8: Seamless pixel-identical loop back to Warm Sepia Editorial Welcome.
  await _hideCaption(rec, cap);
  await _fadeOutPointer(rec, ptr, steps: 6);
  await _restoreCleanWelcomeState(
    tester,
    ctrl,
    gw,
    welcomeThreadId: welcomeThreadId,
    initialThreads: initialThreads,
  );
  await rec.hold(_kFinalHeroHoldFrames);
}

Future<void> _recordMobileShowcase(
  WidgetTester tester,
  FolioController ctrl,
  GalleryGateway gw,
  BistreLocalizationController l10n,
  _DemoRecorder rec,
  DemoPointerController ptr,
  DemoCaptionController cap,
) async {
  // Beat 1: Clean launch / Spotless portrait Editorial Welcome in Warm Sepia.
  await ctrl.threadController.createNewFolio();
  await tester.pumpAndSettle();
  final welcomeThreadId = ctrl.threadStore.activeThread!.id;
  final initialThreads = List<EngineThread>.of(gw.threads);
  await rec.hold(_kCleanLaunchHoldFrames);

  await _showCaption(
    rec,
    cap,
    'Calm, local-first workspace for focused chats',
    placement: DemoCaptionPlacement.mobileTopSafe,
  );
  await rec.hold(_kWelcomeOrientationHoldFrames);

  // Beat 2: Choose a model from the vertical searchable model picker.
  await _showCaption(
    rec,
    cap,
    'Pick a model from the searchable menu',
    placement: DemoCaptionPlacement.mobileTopSafe,
  );
  final modelSwitcher = find.byKey(const Key('composer_model_switcher'));
  if (modelSwitcher.evaluate().isNotEmpty) {
    await _touchTap(tester, rec, ptr, modelSwitcher, fadeIn: true);
    await rec.hold(_kSimpleDwellFrames);

    final proModelRow = find.text(kTestProModel);
    if (proModelRow.evaluate().isNotEmpty) {
      await _touchTap(tester, rec, ptr, proModelRow);
      await rec.hold(42);
    }
  }

  // Beat 3: Compose and send a real prompt at ~55-65 WPM human typing speed.
  await _showCaption(
    rec,
    cap,
    'Write a prompt and send to start',
    placement: DemoCaptionPlacement.mobileTopSafe,
  );
  final composerField = find.descendant(
    of: find.byType(FolioComposer),
    matching: find.byType(EditableText),
  );
  await _touchTap(tester, rec, ptr, composerField, fadeIn: true);
  await _typeGradually(tester, rec, composerField, _kDemoPrompt);
  await rec.hold(30);
  await _hideCaption(rec, cap);

  final sendBtn = find.bySemanticsLabel(l10n.t(L10nKey.shellComposerSend));
  if (sendBtn.evaluate().isNotEmpty) {
    await _touchTap(tester, rec, ptr, sendBtn);
  }
  await rec.animate(10);

  // Beat 4: Fade touch indicator and watch live thinking, tools, and streamed reply.
  await _fadeOutPointer(rec, ptr, steps: 6);
  await _showCaption(
    rec,
    cap,
    'Follow thinking, tool runs, and streamed replies',
    placement: DemoCaptionPlacement.mobileAboveComposer,
  );
  final liveThreadId = ctrl.threadStore.activeThread?.id ?? welcomeThreadId;
  final liveUserNodeId = gw.nodesOf(liveThreadId).lastOrNull?.id;
  await _recordLiveStreamingBeat(
    tester,
    gw,
    rec,
    threadId: liveThreadId,
    parentUserId: liveUserNodeId,
    mobileTouch: ptr,
  );

  // Beat 5: Browse history via mobile drawer and read rich technical notes.
  await _hideCaption(rec, cap);
  final sidebarToggle = find.bySemanticsLabel(l10n.t(L10nKey.sidebarToggle));
  await _touchTap(tester, rec, ptr, sidebarToggle, fadeIn: true);
  await tester.pumpAndSettle();
  await rec.hold(48);

  await _touchTap(
    tester,
    rec,
    ptr,
    find.text('Architecture & Benchmark Report'),
  );
  await tester.pumpAndSettle();
  await _scrollFeedSmoothly(tester, rec, targetFraction: 0.0, steps: 2);
  await _showCaption(
    rec,
    cap,
    'Read equations, tables, and diagrams inline',
    placement: DemoCaptionPlacement.mobileAboveComposer,
  );
  await rec.hold(_kScreenDwellFrames);
  await _scrollFeedWithTouch(
    tester,
    rec,
    ptr,
    targetFraction: 1.0,
    steps: 54,
    startPoint: const Offset(205, 540),
    endPoint: const Offset(190, 230),
  );
  await rec.hold(_kRichContentDwellFrames);

  // Beat 6: Switch cleanly between Warm Sepia and Warm Dark themes on mobile.
  await _hideCaption(rec, cap);
  await _touchTap(tester, rec, ptr, sidebarToggle);
  await tester.pumpAndSettle();

  final settingsBtn = find.text(l10n.t(L10nKey.settingsTitle));
  if (settingsBtn.evaluate().isNotEmpty) {
    await _touchTap(
      tester,
      rec,
      ptr,
      settingsBtn,
      action: () async {
        await tester.tap(settingsBtn.first);
        // Skip initial opacity=0 frame of FolioFadeSlide so zero blank frames appear.
        await tester.pump(_kFrameStep);
      },
    );
    await tester.pumpAndSettle();
    await _showCaption(
      rec,
      cap,
      'Switch between Warm Sepia and Warm Dark',
      placement: DemoCaptionPlacement.mobileBottomSafe,
    );
    await rec.hold(_kSimpleDwellFrames);
    await _hideCaption(rec, cap);

    final appearanceCard = find.text(l10n.t(L10nKey.settingsTabAppearance));
    if (appearanceCard.evaluate().isNotEmpty) {
      await _touchTap(tester, rec, ptr, appearanceCard);
      await tester.pumpAndSettle();
      await rec.hold(_kSimpleDwellFrames);
    }
  } else {
    ctrl.openSettings(SettingsTab.appearance);
    await tester.pump(_kFrameStep);
    await rec.animate(10);
    await rec.hold(_kSimpleDwellFrames);
  }

  final themeTrigger = find.text(
    l10n.t(L10nKey.settingsAppearancePresetWarmSepia),
  );
  if (themeTrigger.evaluate().isNotEmpty) {
    await _touchTap(
      tester,
      rec,
      ptr,
      themeTrigger,
      action: () => _switchThemeCleanly(tester, ctrl, 'night'),
    );
  } else {
    await _switchThemeCleanly(tester, ctrl, 'night');
  }
  await rec.hold(_kScreenDwellFrames);

  // Step back from Appearance -> Settings root -> live chat in Warm Dark.
  await _hideCaption(rec, cap);
  final backToSettings = find.text(l10n.t(L10nKey.settingsTitle));
  if (backToSettings.evaluate().isNotEmpty) {
    await _touchTap(tester, rec, ptr, backToSettings);
    await rec.hold(_kSimpleDwellFrames ~/ 2);
  }
  final backToChat = find.text(l10n.t(L10nKey.settingsBackToChat));
  if (backToChat.evaluate().isNotEmpty) {
    await _touchTap(tester, rec, ptr, backToChat);
  } else {
    ctrl.closeSettings();
    await rec.animate(10);
  }
  await _fadeOutPointer(rec, ptr, steps: 6);
  await tester.pumpAndSettle();
  await _showCaption(
    rec,
    cap,
    'Same calm typography in Warm Dark',
    placement: DemoCaptionPlacement.mobileAboveComposer,
  );
  await rec.hold(_kRichContentDwellFrames);

  // Beat 7: Seamless pixel-identical loop back to Warm Sepia Editorial Welcome.
  await _hideCaption(rec, cap);
  await _restoreCleanWelcomeState(
    tester,
    ctrl,
    gw,
    welcomeThreadId: welcomeThreadId,
    initialThreads: initialThreads,
  );
  await rec.hold(_kFinalHeroHoldFrames);
}

Future<void> _showCaption(
  _DemoRecorder rec,
  DemoCaptionController cap,
  String text, {
  DemoCaptionPlacement? placement,
}) async {
  final nextPlacement = placement ?? cap.placement;
  if (cap.isVisible &&
      cap.text == text &&
      cap.placement == nextPlacement &&
      cap.targetVisible) {
    return;
  }
  if (cap.isVisible || cap.targetVisible) {
    cap.hide();
    await rec.animate(cap.fadeOutFrames);
  }
  cap.show(text, placement: nextPlacement);
  await rec.animate(cap.fadeInFrames);
}

Future<void> _hideCaption(_DemoRecorder rec, DemoCaptionController cap) async {
  if (!cap.isVisible && !cap.targetVisible) return;
  cap.hide();
  await rec.animate(cap.fadeOutFrames + 2);
}

/// Restores the exact initial Warm Sepia Welcome state so the final hero frames
/// match frame 0 pixel-for-pixel for seamless looping.
Future<void> _restoreCleanWelcomeState(
  WidgetTester tester,
  FolioController ctrl,
  GalleryGateway gw, {
  required String welcomeThreadId,
  required List<EngineThread> initialThreads,
}) async {
  FocusManager.instance.primaryFocus?.unfocus();
  await _switchThemeCleanly(tester, ctrl, 'day');
  gw.nodes.removeWhere((n) => n.threadId == welcomeThreadId);
  gw.threads
    ..clear()
    ..addAll(initialThreads);
  await ctrl.threadController.selectThread(welcomeThreadId);
  await ctrl.threadController.renameThread(welcomeThreadId, 'New chat');
  await ctrl.providerCatalogController.setActiveProviderAndModel(
    'openai',
    kTestChatModel,
    forOpenChat: true,
  );
  // Drain transient "Settings saved" toast off-camera so the hero frame is spotless.
  await tester.pump(const Duration(seconds: 5));
  await tester.pumpAndSettle();
}

/// Fitts's-law movement time in 60 fps frames (~400-700 ms for non-trivial travel).
int _fittsTravelFrames(double distance) {
  if (distance < 4.0) return 0;
  final indexOfDifficulty = math.log(1.0 + distance / 48.0) / math.ln2;
  return (18.0 + 5.2 * indexOfDifficulty).round().clamp(24, 42);
}

/// Glides the desktop cursor smoothly at 60 fps to [finder] with human reaction,
/// Fitts's-law eased travel, pre-click hover settle, realistic press hold, and
/// post-click settle.
Future<void> _glideAndTap(
  WidgetTester tester,
  _DemoRecorder rec,
  DemoPointerController ptr,
  Finder finder, {
  bool fadeIn = false,
  int reactionFrames = _kReactionFrames,
  Future<void> Function()? action,
}) async {
  if (reactionFrames > 0) {
    await rec.hold(reactionFrames);
  }
  final target = tester.getCenter(finder.first);
  final dist = (target - ptr.position).distance;
  final steps = _fittsTravelFrames(dist);
  if (steps > 0) {
    await _glidePointer(rec, ptr, target, steps: steps, fadeIn: fadeIn);
  } else if (fadeIn && !ptr.visible) {
    ptr.showAt(target);
  }
  await rec.hold(_kPreClickHoverFrames);
  await _clickEffect(rec, ptr, action ?? () => tester.tap(finder.first));
}

/// Renders human-paced mobile reaction pause, tactile touch-down compression,
/// realistic press hold, hairline micro-pulse release, and post-tap settle.
Future<void> _touchTap(
  WidgetTester tester,
  _DemoRecorder rec,
  DemoPointerController ptr,
  Finder finder, {
  bool fadeIn = false,
  int reactionFrames = _kReactionFrames,
  Future<void> Function()? action,
}) async {
  if (reactionFrames > 0) {
    await rec.hold(reactionFrames);
  }
  final target = tester.getCenter(finder.first);
  await _touchEffect(
    rec,
    ptr,
    target,
    action ?? () => tester.tap(finder.first),
  );
}

Future<void> _glidePointer(
  _DemoRecorder rec,
  DemoPointerController ptr,
  Offset target, {
  required int steps,
  bool fadeIn = false,
}) async {
  if (fadeIn && !ptr.visible) {
    ptr.showAt(ptr.position);
  }
  final dist = (target - ptr.position).distance;
  final arcMag = math.min(dist * 0.06, 18.0);
  await ptr.moveTo(
    target,
    frames: steps,
    arcHeight: arcMag,
    onFrame: rec.captureFrame,
  );
}

Future<void> _clickEffect(
  _DemoRecorder rec,
  DemoPointerController ptr,
  Future<void> Function() action,
) async {
  ptr.pressDown(emitClickRing: true);
  await rec.animate(_kPressHoldFrames);
  await action();
  ptr.release();
  await rec.animate(_kPostClickAnimateFrames);
  await rec.hold(_kPostClickSettleHoldFrames);
}

Future<void> _touchEffect(
  _DemoRecorder rec,
  DemoPointerController ptr,
  Offset target,
  Future<void> Function() action,
) async {
  ptr.pressDown(at: target);
  await rec.animate(_kPressHoldFrames);
  await action();
  ptr.release();
  await rec.animate(_kPostClickAnimateFrames);
  await rec.hold(_kPostClickSettleHoldFrames);
}

Future<void> _fadeOutPointer(
  _DemoRecorder rec,
  DemoPointerController ptr, {
  required int steps,
}) async {
  ptr.hide();
  await rec.animate(steps);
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
  required String threadId,
  String? parentUserId,
  DemoPointerController? mobileTouch,
}) async {
  const liveNodeId = 'live-demo';
  gw.emit(RunStartedEvent(threadId: threadId, nodeId: liveNodeId));
  await rec.animate(12);

  const thinkingText =
      'Checking WAL frame count and concurrent reader latency.';
  gw.emit(
    ThinkingDeltaEvent(
      threadId: threadId,
      nodeId: liveNodeId,
      delta: thinkingText,
    ),
  );
  await rec.animate(72);

  gw.emit(
    ToolExecutionUpdatedEvent(
      threadId: threadId,
      runId: 'run-demo',
      callId: 'c-read',
      toolName: 'read',
      riskTier: 'tier0_read_only',
      status: 'completed',
      summary: 'read crates/bistre-storage/src/wal.rs',
      outputText: '212 lines',
    ),
  );
  await rec.animate(60);

  gw.emit(
    ToolExecutionUpdatedEvent(
      threadId: threadId,
      runId: 'run-demo',
      callId: 'c-bench',
      toolName: 'shell',
      riskTier: 'tier2_side_effect',
      status: 'running',
      summary: 'cargo bench -p bistre-storage wal_checkpoint',
      outputText: '',
    ),
  );
  await rec.animate(48);

  gw.emit(
    ToolExecutionUpdatedEvent(
      threadId: threadId,
      runId: 'run-demo',
      callId: 'c-bench',
      toolName: 'shell',
      riskTier: 'tier2_side_effect',
      status: 'completed',
      summary: 'cargo bench -p bistre-storage wal_checkpoint',
      outputText: 'p95 1.4 ms across 8 readers',
    ),
  );
  await rec.animate(60);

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
      DeltaBatchEvent(threadId: threadId, nodeId: liveNodeId, textDelta: chunk),
    );
    await rec.animate(6);
  }
  // Drain every remaining VSYNC character reveal so the final sentence finishes cleanly
  // before committing and holding on the completed streamed reply.
  await rec.animate(30);
  if (mobileTouch != null) {
    await _scrollFeedSmoothly(tester, rec, targetFraction: 1.0, steps: 16);
  } else {
    await _scrollFeedSmoothly(tester, rec, targetFraction: 1.0, steps: 20);
  }
  await rec.hold(_kStreamedReplyDwellFrames);

  final assistantNode = EngineNode(
    id: liveNodeId,
    threadId: threadId,
    parentId: parentUserId,
    role: 'assistant',
    content: chunks.join(),
    createdAtMs: galleryClock().millisecondsSinceEpoch,
    providerMetaJson: jsonEncode(<String, Object?>{
      'model_id': kTestProModel,
      'provider_name': 'Google Gemini',
      'icon_slug': 'gemini',
      'input_tokens': 142,
      'output_tokens': 48,
      'cost_micros': 640,
      'thinking_text': thinkingText,
      'thinking_duration_ms': 1200,
    }),
  );
  gw.nodes.add(assistantNode);
  gw.emit(NodeCommittedEvent(assistantNode));
  gw.emit(
    RunFinishedEvent(threadId: threadId, nodeId: liveNodeId, cancelled: false),
  );
  await rec.animate(12);
}

/// Deterministic ~55-65 WPM (~180-220 ms/char) keystroke interval in 60 fps frames.
int _humanCharFrames(String text, int index) {
  final ch = text[index];
  if (ch == ' ' || ch == '.' || ch == ',' || ch == '@' || ch == '-') {
    return 14;
  }
  final code = ch.codeUnitAt(0);
  if (code >= 65 && code <= 90) {
    return 13;
  }
  if (index > 0) {
    final pair = text.substring(index - 1, index + 1).toLowerCase();
    if (_kFastDigraphs.contains(pair)) {
      return 10;
    }
    return 11 + ((text.codeUnitAt(index - 1) + code) % 3);
  }
  return 12;
}

Future<void> _typeGradually(
  WidgetTester tester,
  _DemoRecorder rec,
  Finder field,
  String text,
) async {
  for (var i = 0; i < text.length; i++) {
    await tester.enterText(field, text.substring(0, i + 1));
    await rec.hold(_humanCharFrames(text, i));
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
  ptr.pressDown(at: startPoint);
  await rec.animate(4);

  for (var i = 1; i <= steps; i++) {
    final t = i / steps;
    final eased = t * t * (3 - 2 * t);
    pos.jumpTo(startScroll + (endScroll - startScroll) * eased);

    final finger = Offset.lerp(startPoint, endPoint, eased)!;
    ptr.setPosition(finger);
    await rec.captureFrame();
  }

  // Release cleanly on finger lift and drain release micro-pulse.
  ptr.release();
  await rec.animate(_kPostClickAnimateFrames);
}

class _DemoRecorder {
  _DemoRecorder({
    required this.tester,
    required this.boundaryKey,
    required this.outDir,
    required this.devicePixelRatio,
    required this.writeDisk,
    this.pointer,
    this.caption,
  });

  final WidgetTester tester;
  final GlobalKey boundaryKey;
  final Directory outDir;
  final double devicePixelRatio;
  final bool writeDisk;
  final DemoPointerController? pointer;
  final DemoCaptionController? caption;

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
    while (remaining > 0 && (caption?.isAnimating ?? false)) {
      await captureFrame();
      remaining--;
    }
    if (remaining <= 0) return;

    final firstBytes = await captureFrame();
    if (!writeDisk || firstBytes == null) {
      for (var i = 1; i < remaining; i++) {
        pointer?.advanceFrame();
        caption?.advanceFrame();
        await tester.pump(_kFrameStep);
        frameCount++;
      }
      return;
    }
    for (var i = 1; i < remaining; i++) {
      pointer?.advanceFrame();
      caption?.advanceFrame();
      await tester.pump(_kFrameStep);
      final idx = frameCount++;
      final name = 'frame_${idx.toString().padLeft(4, '0')}.png';
      File('${outDir.path}/$name').writeAsBytesSync(firstBytes);
    }
  }

  Future<Uint8List?> captureFrame() async {
    pointer?.advanceFrame();
    caption?.advanceFrame();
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
