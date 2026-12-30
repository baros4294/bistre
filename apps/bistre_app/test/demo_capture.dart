/// Deterministic 60 fps end-to-end showcase captures for:
/// - `demos/bistre-demo-60fps.mp4` on the orphan `assets` branch (desktop 1920x1080, 1.5x DPR)
/// - `demos/bistre-demo-mobile-60fps.mp4` on the orphan `assets` branch (mobile 1080x2340, 3.0x DPR)
/// - `demos/bistre-demo-desktop.png` and `demos/bistre-demo-mobile.png` on the orphan `assets` branch
///
/// Regenerate cleanly from the repository root with:
///   just demo-mp4
/// Or manually:
///   cd apps/bistre_app && BISTRE_CAPTURE_DEMO=1 flutter test --no-pub --timeout=none test/demo_capture.dart
///   python3 tools/assemble_demo_mp4.py --all
/// Then publish the encoded MP4s and hero PNGs from `apps/bistre_app/build/demo_mp4/` to the orphan `assets` branch.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/shell/chrome/global_search_modal.dart';
import 'package:bistre_app/features/shell/chrome/inline_find_bar.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/main.dart';
import 'package:bistre_app/platform/desktop_host_helpers.dart';
import 'package:bistre_app/platform/host_bridge.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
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
import 'support/test_helpers.dart' show mockHostChannel;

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
const int _kStreamedReplyDwellFrames =
    195; // 3.25 s completed streamed replies.
const int _kFinalHeroHoldFrames = 165; // 2.75 s settled hero before loop wrap.

const String _kDemoPrompt = 'Compare SQLite WAL checkpoint modes';

class DemoCaptionCue {
  const DemoCaptionCue(this.sceneId, this.text);

  final String sceneId;
  final String text;
}

String resolveDemoCaptionText(
  DemoCaptionCue cue,
  BistreLocalizationController l10n,
) {
  final dayLabel = l10n.t(L10nKey.shellThemeDay);
  final nightLabel = l10n.t(L10nKey.shellThemeNight);
  return cue.text
      .replaceAll('{dayTheme}', dayLabel)
      .replaceAll('{nightTheme}', nightLabel);
}

class _RecordedCaptionSpan {
  _RecordedCaptionSpan({
    required this.sceneId,
    required this.text,
    required this.startFrame,
  });

  final String sceneId;
  final String text;
  final int startFrame;
  int? endFrame;
}

const List<DemoCaptionCue> kDesktopDemoCaptions = <DemoCaptionCue>[
  DemoCaptionCue(
    'welcome',
    'Start local-first chats with saved thread history',
  ),
  DemoCaptionCue(
    'assistants',
    'Switch between chats and specialized assistants',
  ),
  DemoCaptionCue('model_picker', 'Pick a model from the searchable menu'),
  DemoCaptionCue('compose_send', 'Write a prompt and send it to start a reply'),
  DemoCaptionCue(
    'live_stream',
    'Track thinking, tool calls, and streamed output',
  ),
  DemoCaptionCue(
    'rich_artifacts',
    'Read equations, tables, and diagrams inline',
  ),
  DemoCaptionCue('search', 'Find in the active chat or search all chats'),
  DemoCaptionCue(
    'branch_compare',
    'Compare sibling branches inline with diff highlights',
  ),
  DemoCaptionCue(
    'dictation',
    'Speak offline to dictate directly into the composer',
  ),
  DemoCaptionCue('live_voice', 'Talk hands-free with live voice transcripts'),
  DemoCaptionCue('studio', 'Inspect tasks, runs, prompts, and files in Studio'),
  DemoCaptionCue('command_menu', 'Jump to actions from the command menu'),
  DemoCaptionCue(
    'settings_general',
    'Configure switches, sound previews, and shortcuts',
  ),
  DemoCaptionCue(
    'settings_appearance',
    'Switch between {dayTheme} and {nightTheme} themes',
  ),
  DemoCaptionCue(
    'dark_chat',
    'Read code and conversations in {nightTheme} theme',
  ),
];

const List<DemoCaptionCue> kMobileDemoCaptions = <DemoCaptionCue>[
  DemoCaptionCue('welcome', 'Start local-first chats in a clean workspace'),
  DemoCaptionCue('model_picker', 'Pick a model from the searchable menu'),
  DemoCaptionCue('compose_send', 'Write a prompt and send it to start a reply'),
  DemoCaptionCue(
    'live_stream',
    'Track thinking, tool calls, and streamed output',
  ),
  DemoCaptionCue(
    'drawer_assistants',
    'Switch between chats and specialized assistants',
  ),
  DemoCaptionCue(
    'rich_artifacts',
    'Read equations, tables, and diagrams inline',
  ),
  DemoCaptionCue('inline_find', 'Find matching text inside the current chat'),
  DemoCaptionCue('global_search', 'Search across every saved local chat'),
  DemoCaptionCue(
    'branch_compare',
    'Compare sibling branches inline with diff highlights',
  ),
  DemoCaptionCue(
    'dictation',
    'Speak offline to dictate directly into the composer',
  ),
  DemoCaptionCue('live_voice', 'Talk hands-free with live voice transcripts'),
  DemoCaptionCue('studio', 'Inspect tasks, runs, prompts, and files in Studio'),
  DemoCaptionCue('settings_general', 'Adjust general preferences and switches'),
  DemoCaptionCue(
    'settings_appearance',
    'Switch between {dayTheme} and {nightTheme} themes',
  ),
  DemoCaptionCue(
    'dark_chat',
    'Read code and conversations in {nightTheme} theme',
  ),
];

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
    _mockDemoDesktopHost(tester);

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
      l10n: l10n,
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
    _verifyCaptionTimeline(recorder, caption, kDesktopDemoCaptions);
    recorder.writeCaptionManifest();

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
    _mockDemoDesktopHost(tester);

    final (ctrl, gw, l10n) = await bootGalleryController(
      clock: galleryClock,
      fixtures: _seedDemoFixtures,
    );
    l10n.setLocale('en');

    final pointer = DemoPointerController(
      initialPosition: const Offset(180, 560),
    );
    final caption = DemoCaptionController();
    final recorder = _DemoRecorder(
      tester: tester,
      boundaryKey: GlobalKey(),
      l10n: l10n,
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
    _verifyCaptionTimeline(recorder, caption, kMobileDemoCaptions);
    recorder.writeCaptionManifest();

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
    BistreThemePreset.resolvePreset(
      ctrl.settings.theme,
      isDark: ctrl.isDark,
    ).theme;

VoidCallback? _onDemoStopDictation;

void _mockDemoDesktopHost(WidgetTester tester) {
  debugDesktopStartMicCaptureOverride = ({
    required onFrame,
    required onError,
  }) async => true;
  debugDesktopStopMicCaptureOverride = () async {};
  debugDesktopPlayWavOverride = (_, {required bool waitForCompletion}) async =>
      true;
  debugDesktopStopPlaybackOverride = () async {};
  addTearDown(() {
    _onDemoStopDictation = null;
    debugDesktopStartMicCaptureOverride = null;
    debugDesktopStopMicCaptureOverride = null;
    debugDesktopPlayWavOverride = null;
    debugDesktopStopPlaybackOverride = null;
  });
  mockHostChannel(tester, (call) {
    switch (call.method) {
      case 'startMicCapture':
      case 'stopMicCapture':
      case 'playMediaFile':
      case 'playWavBytes':
      case 'stopAudioPlayback':
        return true;
      case 'stopVoiceDictation':
        _onDemoStopDictation?.call();
        return true;
      default:
        return null;
    }
  });
}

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

  // Scope todos to t-1 so the Welcome screen stays uncluttered.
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

  gw.on<EngineInspectedRequest>(
    'inspectNextRequest',
    (_) => const EngineInspectedRequest(
      method: 'POST',
      url: 'https://generativelanguage.googleapis.com/v1beta/models/test-pro-model:streamGenerateContent',
      dialect: 'gemini',
      model: kTestProModel,
      headers: <(String, String)>[
        ('content-type', 'application/json'),
        ('x-goog-api-key', '••••9c2d'),
      ],
      bodyJson: '{"model":"test-pro-model","system_instruction":"Review Rust and Dart changes with strict soundness.","temperature":0.4,"max_output_tokens":4096}',
    ),
  );

  gw.on<List<EngineSearchHit>>('searchNodes', (call) {
    final query = (call.arg(0) as String? ?? '').trim().toLowerCase();
    if (query.isEmpty) return const <EngineSearchHit>[];
    return <EngineSearchHit>[
      EngineSearchHit(
        nodeId: 'n-1',
        threadId: 't-1',
        threadTitle: 'Refactor SQLite WAL actor',
        workspaceId: 'ws',
        role: 'user',
        snippet: 'How should we keep SQLite WAL checkpoints fast without blocking UI reads?',
        highlightRanges: const <EngineSearchHighlightRange>[
          (start: 26, end: 29),
        ],
        createdAtMs: now - 500000,
      ),
      EngineSearchHit(
        nodeId: 'n-2b',
        threadId: 't-1',
        threadTitle: 'Refactor SQLite WAL actor',
        workspaceId: 'ws',
        role: 'assistant',
        snippet: 'Keep one dedicated writer thread and run PASSIVE WAL checkpoints between bursts.',
        highlightRanges: const <EngineSearchHighlightRange>[
          (start: 49, end: 52),
        ],
        createdAtMs: now - 300000,
      ),
      EngineSearchHit(
        nodeId: 'n-rich-2',
        threadId: 't-rich',
        threadTitle: 'Architecture & Benchmark Report',
        workspaceId: 'ws',
        role: 'assistant',
        snippet: 'Bistre storage layer uses SQLite WAL mode with zero-copy projections.',
        highlightRanges: const <EngineSearchHighlightRange>[
          (start: 33, end: 36),
        ],
        createdAtMs: now - 430000000,
      ),
    ];
  });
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
  // Beat 1: Clean launch / Light theme Welcome.
  // Frame 0 stays spotless (no caption, no cursor) for static hero PNG & loop wrap.
  await ctrl.threadController.createNewFolio();
  await tester.pumpAndSettle();
  final welcomeThreadId = ctrl.threadStore.activeThread!.id;
  final initialThreads = List<EngineThread>.of(gw.threads);
  await rec.hold(_kCleanLaunchHoldFrames);

  await _showCaptionCue(rec, cap, kDesktopDemoCaptions, 'welcome');
  await rec.hold(_kWelcomeOrientationHoldFrames);

  // Beat 2: Multi-thread sidebar organization & Assistant Directory persona selection.
  await _showCaptionCue(rec, cap, kDesktopDemoCaptions, 'assistants');
  final assistantsTab = find.text(l10n.t(L10nKey.sidebarTabAssistant));
  if (assistantsTab.evaluate().isNotEmpty) {
    await _glideAndTap(tester, rec, ptr, assistantsTab, fadeIn: true);
    await rec.hold(_kSimpleDwellFrames);

    final rustArchitect = find.text('Rust Architect');
    if (rustArchitect.evaluate().isNotEmpty) {
      await _glideAndTap(tester, rec, ptr, rustArchitect);
      await rec.hold(54);
    }

    final chatsTab = find.text(l10n.t(L10nKey.sidebarTabChat));
    if (chatsTab.evaluate().isNotEmpty) {
      await _glideAndTap(tester, rec, ptr, chatsTab);
      await rec.hold(48);
    }
  }

  // Beat 3: Choose a model from the vertical searchable model and provider selector.
  await _showCaptionCue(rec, cap, kDesktopDemoCaptions, 'model_picker');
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

  // Beat 4: Compose and send a real prompt at ~55-65 WPM human typing speed.
  await _showCaptionCue(rec, cap, kDesktopDemoCaptions, 'compose_send');
  final composerField = find.descendant(
    of: find.byType(FolioComposer),
    matching: find.byType(EditableText),
  );
  await _glideAndTap(
    tester,
    rec,
    ptr,
    composerField,
    fadeIn: true,
    hoverVariant: DemoPointerVariant.ibeam,
  );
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

  // Beat 5: Watch thinking, tool execution, and 60 fps streamed reply.
  await _showCaptionCue(rec, cap, kDesktopDemoCaptions, 'live_stream');
  final liveThreadId = ctrl.threadStore.activeThread?.id ?? welcomeThreadId;
  final liveUserNodeId = gw.nodesOf(liveThreadId).lastOrNull?.id;
  await _recordLiveStreamingBeat(
    tester,
    gw,
    rec,
    threadId: liveThreadId,
    parentUserId: liveUserNodeId,
  );

  // Beat 6: Inspect saved history & rich technical artifacts (LaTeX, GFM Table, Mermaid).
  await _glideAndTap(
    tester,
    rec,
    ptr,
    find.text('Architecture & Benchmark Report'),
  );
  await _showCaptionCue(rec, cap, kDesktopDemoCaptions, 'rich_artifacts');
  await _scrollFeedSmoothly(tester, rec, targetFraction: 0.0, steps: 2);
  await rec.hold(_kSimpleDwellFrames);
  await _scrollFeedSmoothly(tester, rec, targetFraction: 1.0, steps: 66);
  await rec.hold(_kScreenDwellFrames);

  // Beat 7: Inline Find bar escalating into Global Cross-Chat Search.
  await _showCaptionCue(rec, cap, kDesktopDemoCaptions, 'search');
  final searchHeaderBtn = find.bySemanticsLabel(
    l10n.t(L10nKey.shellHeaderSearchMessages),
  );
  if (searchHeaderBtn.evaluate().isNotEmpty) {
    await _glideAndTap(tester, rec, ptr, searchHeaderBtn);
    await rec.animate(10);
    final inlineFindField = find.descendant(
      of: find.byType(InlineFindBar),
      matching: find.byType(EditableText),
    );
    if (inlineFindField.evaluate().isNotEmpty) {
      await _typeGradually(tester, rec, inlineFindField, 'WAL');
      await rec.hold(54);
    }
    final allChatsBtn = find.byKey(
      const ValueKey<String>('inline_find_all_chats'),
    );
    if (allChatsBtn.evaluate().isNotEmpty) {
      await _glideAndTap(tester, rec, ptr, allChatsBtn);
      await rec.animate(12);
      final globalSearchField = find.descendant(
        of: find.byType(GlobalSearchModal),
        matching: find.byType(EditableText),
      );
      if (globalSearchField.evaluate().isNotEmpty) {
        final editable = tester.widget<EditableText>(globalSearchField.first);
        if (editable.controller.text.trim().isEmpty) {
          await _typeGradually(tester, rec, globalSearchField.first, 'WAL');
        }
      }
      // Wait for GlobalSearchModal's 120 ms debounce timer and FTS5 hits.
      await tester.pump(const Duration(milliseconds: 160));
      await rec.animate(12);
      await rec.hold(_kSimpleDwellFrames);
      final searchHit = find.descendant(
        of: find.byType(GlobalSearchModal),
        matching: find.text('Refactor SQLite WAL actor'),
      );
      if (searchHit.evaluate().isNotEmpty) {
        await _glideAndTap(tester, rec, ptr, searchHit.first);
        await tester.pumpAndSettle();
      } else {
        ctrl.closeGlobalSearch();
      }
    }
  }
  if (ctrl.searchPanelOpen) {
    ctrl.toggleSearchPanel();
    await rec.animate(8);
  }

  // Beat 8: Spatial DAG Branch Navigator & Inline Branch Comparison.
  await _showCaptionCue(rec, cap, kDesktopDemoCaptions, 'branch_compare');
  await _recordBranchCompareBeat(tester, ctrl, l10n, rec, ptr, isMobile: false);

  // Beat 9: Local Offline Dictation with live waveform & inline partial span.
  await _showCaptionCue(rec, cap, kDesktopDemoCaptions, 'dictation');
  await _recordLocalDictationBeat(
    tester,
    ctrl,
    l10n,
    rec,
    ptr,
    isMobile: false,
  );

  // Beat 10: Live Voice acoustic waveform & streaming transcript overlay.
  await ctrl.providerCatalogController.setActiveProviderAndModel(
    'openai',
    kTestChatModel,
    forOpenChat: true,
  );
  await tester.pump(const Duration(seconds: 5));
  await tester.pumpAndSettle();
  await _showCaptionCue(rec, cap, kDesktopDemoCaptions, 'live_voice');
  await _recordLiveVoiceBeat(tester, ctrl, gw, l10n, rec, ptr, isMobile: false);

  // Beat 9: Studio Workbench (Work: Background Tasks, Runs, Sources, Prompt; Files).
  await ctrl.refreshTodos();
  await ctrl.libraryController.ensureLibraryLoaded();
  await rec.animate(6);
  await _showCaptionCue(rec, cap, kDesktopDemoCaptions, 'studio');
  final studioBtn = find.byKey(
    const ValueKey<String>('chat_header_studio_btn'),
  );
  if (studioBtn.evaluate().isNotEmpty) {
    await _glideAndTap(tester, rec, ptr, studioBtn);
  } else {
    ctrl.openStudioPane();
    await rec.animate(12);
  }
  await rec.hold(_kSimpleDwellFrames);

  final promptSection = find.text(l10n.t(L10nKey.studioTabPrompt));
  if (promptSection.evaluate().isNotEmpty) {
    await _glideAndTap(tester, rec, ptr, promptSection);
    await rec.hold(_kSimpleDwellFrames);
  }

  final filesTab = find.text(l10n.t(L10nKey.studioTabFiles));
  if (filesTab.evaluate().isNotEmpty) {
    await _glideAndTap(tester, rec, ptr, filesTab);
  } else {
    ctrl.setWorkbenchTab(WorkbenchTab.files);
    await rec.animate(8);
  }
  await rec.hold(_kSimpleDwellFrames);

  if (studioBtn.evaluate().isNotEmpty) {
    await _glideAndTap(tester, rec, ptr, studioBtn);
  } else {
    ctrl.toggleWorkbench();
    await rec.animate(10);
  }

  // Beat 10: Command Palette -> Settings (BistreSwitch, Sound Preview, Shortcuts, Dark mode).
  await _showCaptionCue(rec, cap, kDesktopDemoCaptions, 'command_menu');
  final overflowBtn = find.byKey(
    const ValueKey<String>('chat_header_overflow'),
  );
  if (overflowBtn.evaluate().isNotEmpty) {
    await _glideAndTap(tester, rec, ptr, overflowBtn);
    await rec.hold(30);
    final paletteRow = find.text(l10n.t(L10nKey.shortcutPalette));
    if (paletteRow.evaluate().isNotEmpty) {
      await _glideAndTap(tester, rec, ptr, paletteRow);
    } else {
      ctrl.toggleCommandPalette();
      await rec.animate(10);
    }
  } else {
    ctrl.toggleCommandPalette();
    await rec.animate(10);
  }
  await rec.hold(_kSimpleDwellFrames);

  final paletteSettings = find.text(l10n.t(L10nKey.shortcutSettings));
  if (paletteSettings.evaluate().isNotEmpty) {
    await _glideAndTap(
      tester,
      rec,
      ptr,
      paletteSettings,
      action: () async {
        await tester.tap(paletteSettings.first);
        await tester.pump(_kFrameStep);
      },
    );
  } else {
    ctrl.closeCommandPalette();
    ctrl.openSettings(SettingsTab.general);
    await tester.pump(_kFrameStep);
    await rec.animate(10);
  }
  await tester.pumpAndSettle();

  await _showCaptionCue(rec, cap, kDesktopDemoCaptions, 'settings_general');
  final generalTab = find.text(l10n.t(L10nKey.settingsTabGeneral));
  if (generalTab.evaluate().isNotEmpty) {
    await _glideAndTap(tester, rec, ptr, generalTab);
  } else {
    ctrl.openSettings(SettingsTab.general);
    await rec.animate(10);
  }
  await rec.hold(48);

  final generalSwitch = find.byType(BistreSwitch);
  if (generalSwitch.evaluate().isNotEmpty) {
    await _glideAndTap(tester, rec, ptr, generalSwitch.first);
    await rec.hold(42);
  }

  final previewSoundBtn = find.text(
    l10n.t(L10nKey.settingsDesktopNotifyPreview),
  );
  if (previewSoundBtn.evaluate().isNotEmpty) {
    await tester.ensureVisible(previewSoundBtn.first);
    await tester.pumpAndSettle();
    await _glideAndTap(tester, rec, ptr, previewSoundBtn);
    await rec.hold(42);
  }

  final shortcutsRow = find.byKey(
    const ValueKey<String>('general_shortcuts_row'),
  );
  if (shortcutsRow.evaluate().isNotEmpty) {
    await tester.ensureVisible(shortcutsRow.first);
    await tester.pumpAndSettle();
    await _glideAndTap(tester, rec, ptr, shortcutsRow);
    await rec.hold(_kSimpleDwellFrames);
  }

  await _showCaptionCue(rec, cap, kDesktopDemoCaptions, 'settings_appearance');
  final appearanceTab = find.text(l10n.t(L10nKey.settingsTabAppearance));
  if (appearanceTab.evaluate().isNotEmpty) {
    await _glideAndTap(tester, rec, ptr, appearanceTab);
  } else {
    ctrl.openSettings(SettingsTab.appearance);
    await rec.animate(10);
  }
  await rec.hold(60);

  final themeTrigger = find.byKey(const ValueKey('appearance_theme_dropdown'));
  if (themeTrigger.evaluate().isNotEmpty) {
    expect(
      find.descendant(
        of: themeTrigger,
        matching: find.text(l10n.t(L10nKey.shellThemeDay)),
      ),
      findsOneWidget,
    );
    await _glideAndTap(
      tester,
      rec,
      ptr,
      themeTrigger,
      action: () => _switchThemeCleanly(tester, ctrl, 'night'),
    );
    expect(
      find.descendant(
        of: themeTrigger,
        matching: find.text(l10n.t(L10nKey.shellThemeNight)),
      ),
      findsOneWidget,
    );
  } else {
    await _switchThemeCleanly(tester, ctrl, 'night');
  }
  await rec.hold(60);

  final colorStudioRow = find.byKey(
    const ValueKey<String>('appearance_customize_surfaces_toggle'),
  );
  if (colorStudioRow.evaluate().isNotEmpty) {
    await _glideAndTap(tester, rec, ptr, colorStudioRow);
    await rec.hold(_kSimpleDwellFrames);
  }

  // Return to live chat in Dark mode.
  final backToChat = find.text(l10n.t(L10nKey.settingsBackToChat));
  if (backToChat.evaluate().isNotEmpty) {
    await _glideAndTap(tester, rec, ptr, backToChat);
  } else {
    ctrl.closeSettings();
    await rec.animate(10);
  }
  await _showCaptionCue(rec, cap, kDesktopDemoCaptions, 'dark_chat');
  await rec.hold(_kScreenDwellFrames);

  // Beat 11: Pixel-identical loop back to Light theme Welcome.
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
  // Beat 1: Clean launch / Portrait Welcome in Light mode.
  await ctrl.threadController.createNewFolio();
  await tester.pumpAndSettle();
  final welcomeThreadId = ctrl.threadStore.activeThread!.id;
  final initialThreads = List<EngineThread>.of(gw.threads);
  await rec.hold(_kCleanLaunchHoldFrames);

  await _showCaptionCue(rec, cap, kMobileDemoCaptions, 'welcome');
  await rec.hold(_kWelcomeOrientationHoldFrames);

  // Beat 2: Choose a model from the vertical searchable model picker.
  await _showCaptionCue(rec, cap, kMobileDemoCaptions, 'model_picker');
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
  await _showCaptionCue(rec, cap, kMobileDemoCaptions, 'compose_send');
  final composerField = find.descendant(
    of: find.byType(FolioComposer),
    matching: find.byType(EditableText),
  );
  await _touchTap(tester, rec, ptr, composerField, fadeIn: true);
  await _typeGradually(tester, rec, composerField, _kDemoPrompt);
  await rec.hold(30);

  final sendBtn = find.bySemanticsLabel(l10n.t(L10nKey.shellComposerSend));
  if (sendBtn.evaluate().isNotEmpty) {
    await _touchTap(tester, rec, ptr, sendBtn);
  }
  await rec.animate(10);

  // Beat 4: Fade touch indicator and watch live thinking, tools, and streamed reply.
  await _fadeOutPointer(rec, ptr, steps: 6);
  await _showCaptionCue(rec, cap, kMobileDemoCaptions, 'live_stream');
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

  // Beat 5: Mobile navigation drawer, Assistants directory, and rich technical notes.
  final sidebarToggle = find.bySemanticsLabel(l10n.t(L10nKey.sidebarToggle));
  await _touchTap(tester, rec, ptr, sidebarToggle, fadeIn: true);
  await tester.pumpAndSettle();
  await _showCaptionCue(rec, cap, kMobileDemoCaptions, 'drawer_assistants');
  await rec.hold(48);

  final assistantsTab = find.text(l10n.t(L10nKey.sidebarTabAssistant));
  if (assistantsTab.evaluate().isNotEmpty) {
    await _touchTap(tester, rec, ptr, assistantsTab);
    await rec.hold(66);
    final chatsTab = find.text(l10n.t(L10nKey.sidebarTabChat));
    if (chatsTab.evaluate().isNotEmpty) {
      await _touchTap(tester, rec, ptr, chatsTab);
      await rec.hold(42);
    }
  }

  await _touchTap(
    tester,
    rec,
    ptr,
    find.text('Architecture & Benchmark Report'),
  );
  await tester.pumpAndSettle();
  await _scrollFeedSmoothly(tester, rec, targetFraction: 0.0, steps: 2);
  await _showCaptionCue(rec, cap, kMobileDemoCaptions, 'rich_artifacts');
  await rec.hold(_kSimpleDwellFrames);
  await _scrollFeedWithTouch(
    tester,
    rec,
    ptr,
    targetFraction: 1.0,
    steps: 54,
    startPoint: const Offset(205, 540),
    endPoint: const Offset(190, 230),
  );
  await rec.hold(_kScreenDwellFrames);

  // Beat 6: Mobile Inline Find bar -> Global Cross-Chat Search -> jump to engineering thread.
  final overflowBtn = find.byKey(
    const ValueKey<String>('chat_header_overflow'),
  );
  if (overflowBtn.evaluate().isNotEmpty) {
    await _touchTap(tester, rec, ptr, overflowBtn, fadeIn: true);
    await tester.pumpAndSettle();
    final searchRow = find.text(l10n.t(L10nKey.shellHeaderSearchMessages));
    if (searchRow.evaluate().isNotEmpty) {
      await _touchTap(tester, rec, ptr, searchRow);
      await tester.pumpAndSettle();
      await _showCaptionCue(rec, cap, kMobileDemoCaptions, 'inline_find');
      final inlineFindField = find.descendant(
        of: find.byType(InlineFindBar),
        matching: find.byType(EditableText),
      );
      if (inlineFindField.evaluate().isNotEmpty) {
        await _typeGradually(tester, rec, inlineFindField, 'WAL');
        await rec.hold(48);
      }
      final allChatsBtn = find.byKey(
        const ValueKey<String>('inline_find_all_chats'),
      );
      if (allChatsBtn.evaluate().isNotEmpty) {
        await _touchTap(tester, rec, ptr, allChatsBtn);
        await tester.pumpAndSettle();
        final globalSearchField = find.descendant(
          of: find.byType(GlobalSearchModal),
          matching: find.byType(EditableText),
        );
        if (globalSearchField.evaluate().isNotEmpty) {
          final editable = tester.widget<EditableText>(globalSearchField.first);
          if (editable.controller.text.trim().isEmpty) {
            await tester.tap(globalSearchField.first);
            await tester.pump(_kFrameStep);
            await _typeGradually(tester, rec, globalSearchField.first, 'WAL');
          }
        }
        await tester.pump(const Duration(milliseconds: 200));
        await tester.pumpAndSettle();
        await rec.animate(10);
        await _showCaptionCue(rec, cap, kMobileDemoCaptions, 'global_search');
        await rec.hold(_kSimpleDwellFrames);
        final searchHit = find.descendant(
          of: find.byType(GlobalSearchModal),
          matching: find.text('Refactor SQLite WAL actor'),
        );
        if (searchHit.evaluate().isNotEmpty) {
          await _touchTap(tester, rec, ptr, searchHit.first);
          await tester.pumpAndSettle();
        } else {
          ctrl.closeGlobalSearch();
        }
      }
    }
  }
  if (ctrl.searchPanelOpen) {
    ctrl.toggleSearchPanel();
    await rec.animate(8);
  }

  // Beat 7: Spatial DAG Branch Navigator & Inline Branch Comparison on mobile.
  await _showCaptionCue(rec, cap, kMobileDemoCaptions, 'branch_compare');
  await _recordBranchCompareBeat(tester, ctrl, l10n, rec, ptr, isMobile: true);

  // Beat 8: Local Offline Dictation with live waveform & inline partial span.
  await _showCaptionCue(rec, cap, kMobileDemoCaptions, 'dictation');
  await _recordLocalDictationBeat(tester, ctrl, l10n, rec, ptr, isMobile: true);

  // Beat 9: Live Voice acoustic waveform & transcript overlay on mobile.
  await ctrl.providerCatalogController.setActiveProviderAndModel(
    'openai',
    kTestChatModel,
    forOpenChat: true,
  );
  await tester.pump(const Duration(seconds: 5));
  await tester.pumpAndSettle();
  await _showCaptionCue(rec, cap, kMobileDemoCaptions, 'live_voice');
  await _recordLiveVoiceBeat(tester, ctrl, gw, l10n, rec, ptr, isMobile: true);

  // Beat 8: Mobile Studio Workbench (Work: Background Tasks, Runs, Sources, Prompt; Files).
  await ctrl.refreshTodos();
  await ctrl.libraryController.ensureLibraryLoaded();
  if (overflowBtn.evaluate().isNotEmpty) {
    await _touchTap(tester, rec, ptr, overflowBtn, fadeIn: true);
    await tester.pumpAndSettle();
    final studioRow = find.text(l10n.t(L10nKey.studioTitle));
    if (studioRow.evaluate().isNotEmpty) {
      await _touchTap(tester, rec, ptr, studioRow);
      await rec.animate(10);
    } else {
      ctrl.openStudioPane();
      await rec.animate(10);
    }
  } else {
    ctrl.openStudioPane();
    await rec.animate(10);
  }
  await _showCaptionCue(rec, cap, kMobileDemoCaptions, 'studio');
  await rec.hold(_kSimpleDwellFrames);

  final filesTab = find.text(l10n.t(L10nKey.studioTabFiles));
  if (filesTab.evaluate().isNotEmpty) {
    await _touchTap(tester, rec, ptr, filesTab);
    await rec.hold(_kSimpleDwellFrames);
  }
  final closeStudioBtn = find.bySemanticsLabel(l10n.t(L10nKey.shellClose));
  if (closeStudioBtn.evaluate().isNotEmpty) {
    await _touchTap(tester, rec, ptr, closeStudioBtn);
  } else {
    ctrl.closeWorkbench();
    await rec.animate(10);
  }

  // Beat 9: Mobile Settings (General switches & Dark mode Appearance).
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

    final generalCard = find.text(l10n.t(L10nKey.settingsTabGeneral));
    if (generalCard.evaluate().isNotEmpty) {
      await _touchTap(tester, rec, ptr, generalCard);
      await tester.pumpAndSettle();
      await _showCaptionCue(rec, cap, kMobileDemoCaptions, 'settings_general');
      await rec.hold(_kSimpleDwellFrames);
      final backToSettingsFromGen = find.text(l10n.t(L10nKey.settingsTitle));
      if (backToSettingsFromGen.evaluate().isNotEmpty) {
        await _touchTap(tester, rec, ptr, backToSettingsFromGen);
        await tester.pumpAndSettle();
      }
    }

    final appearanceCard = find.text(l10n.t(L10nKey.settingsTabAppearance));
    if (appearanceCard.evaluate().isNotEmpty) {
      await _showCaptionCue(
        rec,
        cap,
        kMobileDemoCaptions,
        'settings_appearance',
      );
      await rec.hold(42);
      await _touchTap(tester, rec, ptr, appearanceCard);
      await tester.pumpAndSettle();
      await rec.hold(48);
    }
  } else {
    await _showCaptionCue(rec, cap, kMobileDemoCaptions, 'settings_appearance');
    ctrl.openSettings(SettingsTab.appearance);
    await tester.pump(_kFrameStep);
    await rec.animate(10);
    await rec.hold(60);
  }

  final themeTrigger = find.byKey(const ValueKey('appearance_theme_dropdown'));
  if (themeTrigger.evaluate().isNotEmpty) {
    expect(
      find.descendant(
        of: themeTrigger,
        matching: find.text(l10n.t(L10nKey.shellThemeDay)),
      ),
      findsOneWidget,
    );
    await _touchTap(
      tester,
      rec,
      ptr,
      themeTrigger,
      action: () => _switchThemeCleanly(tester, ctrl, 'night'),
    );
    expect(
      find.descendant(
        of: themeTrigger,
        matching: find.text(l10n.t(L10nKey.shellThemeNight)),
      ),
      findsOneWidget,
    );
  } else {
    await _switchThemeCleanly(tester, ctrl, 'night');
  }
  await rec.hold(60);

  final colorStudioRow = find.byKey(
    const ValueKey<String>('appearance_customize_surfaces_toggle'),
  );
  if (colorStudioRow.evaluate().isNotEmpty) {
    await _touchTap(tester, rec, ptr, colorStudioRow);
    await tester.pumpAndSettle();
    await rec.hold(_kSimpleDwellFrames);
    final backFromColorStudio = find.text(l10n.t(L10nKey.settingsBack));
    if (backFromColorStudio.evaluate().isNotEmpty) {
      await _touchTap(tester, rec, ptr, backFromColorStudio);
      await tester.pumpAndSettle();
      await rec.hold(24);
    }
  }

  // Step back from Appearance -> Settings root -> live chat in Dark mode.
  final backToSettings = find.text(l10n.t(L10nKey.settingsTitle));
  if (backToSettings.evaluate().isNotEmpty) {
    await _touchTap(tester, rec, ptr, backToSettings);
    await rec.hold(36);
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
  await _showCaptionCue(rec, cap, kMobileDemoCaptions, 'dark_chat');
  await rec.hold(_kScreenDwellFrames);

  // Beat 10: Pixel-identical loop back to Light theme Welcome.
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

Future<void> _recordBranchCompareBeat(
  WidgetTester tester,
  FolioController ctrl,
  BistreLocalizationController l10n,
  _DemoRecorder rec,
  DemoPointerController ptr, {
  required bool isMobile,
}) async {
  Future<void> tapTarget(
    Finder finder, {
    bool fadeIn = false,
    int reactionFrames = 18,
  }) => isMobile
      ? _touchTap(
          tester,
          rec,
          ptr,
          finder,
          fadeIn: fadeIn,
          reactionFrames: reactionFrames,
        )
      : _glideAndTap(
          tester,
          rec,
          ptr,
          finder,
          fadeIn: fadeIn,
          reactionFrames: reactionFrames,
        );

  if (!isMobile) {
    final headerSwitcher = find.byKey(
      const ValueKey<String>('shell.header_branch_switcher'),
    );
    if (headerSwitcher.evaluate().isNotEmpty) {
      await tapTarget(
        headerSwitcher,
        fadeIn: true,
        reactionFrames: _kReactionFrames,
      );
      await rec.animate(10);
      await rec.hold(36);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await rec.animate(10);
    }
  }

  final counter = find.byKey(const ValueKey<String>('passage_branch_counter'));
  if (counter.evaluate().isEmpty) {
    await _scrollFeedSmoothly(tester, rec, targetFraction: 0.0, steps: 6);
  }
  expect(counter, findsAtLeastNWidgets(1));
  await tester.ensureVisible(counter.first);
  await tester.pumpAndSettle();
  // On mobile, ensure the branch counter sits above the composer and caption bar.
  if (isMobile && tester.getCenter(counter.first).dy > 520) {
    await _scrollFeedSmoothly(tester, rec, targetFraction: 1.0, steps: 8);
  }

  await tapTarget(counter, fadeIn: true, reactionFrames: _kReactionFrames);
  await rec.animate(10);
  final popover = find.byKey(const ValueKey<String>('branch_navigator_ledger'));
  expect(popover, findsOneWidget);
  await rec.hold(54);

  final popoverCompare = find.byKey(
    const ValueKey<String>('branch_nav_compare_0'),
  );
  expect(popoverCompare, findsOneWidget);
  if (!isMobile) {
    final mouse = await tester.createGesture(kind: ui.PointerDeviceKind.mouse);
    await mouse.addPointer(location: tester.getCenter(popoverCompare));
    await tester.pump(_kFrameStep);
    await tapTarget(popoverCompare);
    await mouse.removePointer();
  } else {
    await tapTarget(popoverCompare);
  }
  await rec.animate(12);
  final compareFrame = find.byKey(
    const ValueKey<String>('branch_compare_canvas_frame'),
  );
  expect(compareFrame, findsOneWidget);
  final closeCompare = find.descendant(
    of: compareFrame,
    matching: find.bySemanticsLabel(l10n.t(L10nKey.chatBranchCompareClose)),
  );
  expect(closeCompare, findsAtLeastNWidgets(1));
  await tester.ensureVisible(closeCompare.first);
  await tester.pumpAndSettle();
  await rec.hold(60);

  if (!isMobile) {
    final splitBtn = find.descendant(
      of: compareFrame,
      matching: find.text(l10n.t(L10nKey.chatBranchCompareModeSplit)),
    );
    expect(splitBtn, findsOneWidget);
    await tester.ensureVisible(splitBtn.first);
    await tester.pumpAndSettle();
    await tapTarget(splitBtn.first);
    await rec.animate(10);
    await rec.hold(60);
  } else {
    final stackedBtn = find.descendant(
      of: compareFrame,
      matching: find.text(l10n.t(L10nKey.chatBranchCompareModeStacked)),
    );
    if (stackedBtn.evaluate().isNotEmpty) {
      await tester.ensureVisible(stackedBtn.first);
      await tester.pumpAndSettle();
      await tapTarget(stackedBtn.first);
      await rec.animate(10);
      await rec.hold(48);
    }
  }

  await tester.ensureVisible(closeCompare.first);
  await tester.pumpAndSettle();
  await tapTarget(closeCompare.first);
  await rec.animate(10);
}

Future<void> _recordLocalDictationBeat(
  WidgetTester tester,
  FolioController ctrl,
  BistreLocalizationController l10n,
  _DemoRecorder rec,
  DemoPointerController ptr, {
  required bool isMobile,
}) async {
  Future<void> tapTarget(
    Finder finder, {
    bool fadeIn = false,
    int reactionFrames = 18,
  }) => isMobile
      ? _touchTap(
          tester,
          rec,
          ptr,
          finder,
          fadeIn: fadeIn,
          reactionFrames: reactionFrames,
        )
      : _glideAndTap(
          tester,
          rec,
          ptr,
          finder,
          fadeIn: fadeIn,
          reactionFrames: reactionFrames,
        );

  final dictateBtn = find.bySemanticsLabel(
    l10n.t(L10nKey.composerVoiceDictate),
  );
  expect(dictateBtn, findsAtLeastNWidgets(1));

  const finalTranscript = 'Verify WAL checkpoint latency under load';
  const partials = <String>[
    'Verify WAL',
    'Verify WAL checkpoint latency',
    finalTranscript,
  ];
  final completer = Completer<String?>();
  ctrl.media.debugDictateHostOverride = () => completer.future;
  _onDemoStopDictation = () {
    if (!completer.isCompleted) {
      completer.complete(finalTranscript);
    }
  };

  final composerField = find.descendant(
    of: find.byType(FolioComposer),
    matching: find.byType(EditableText),
  );
  try {
    await tapTarget(dictateBtn, fadeIn: true, reactionFrames: _kReactionFrames);
    await rec.animate(10);
    expect(find.byKey(const Key('floating_voice_strip')), findsOneWidget);

    for (var i = 0; i < 66; i++) {
      if (i == 6 || i == 26 || i == 46) {
        final partial = partials[i == 6 ? 0 : (i == 26 ? 1 : 2)];
        final encoded = const StandardMethodCodec().encodeMethodCall(
          MethodCall('onDictationPartial', partial),
        );
        await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .handlePlatformMessage(
              BistreHostBridge.channel.name,
              encoded,
              (_) {},
            );
      }
      final t = i / 66.0;
      final env = math.sin(t * math.pi);
      final wave = 0.22 + 0.68 * env * (0.5 + 0.5 * math.sin(i * 0.45).abs());
      ctrl.voiceController.voiceAmplitudeNotifier.value = wave.clamp(0.0, 1.0);
      await rec.captureFrame();
    }
    expect(ctrl.voiceController.dictationPreview, equals(finalTranscript));
    expect(
      tester.widget<EditableText>(composerField.first).controller.text,
      contains('Verify WAL'),
    );
    ctrl.voiceController.voiceAmplitudeNotifier.value = 0.08;
    await rec.hold(24);

    final stopBtn = find.bySemanticsLabel(l10n.t(L10nKey.voicePillStop));
    expect(stopBtn, findsAtLeastNWidgets(1));
    await tapTarget(stopBtn.first);
    await rec.animate(10);
    await rec.hold(36);
    expect(
      tester.widget<EditableText>(composerField.first).controller.text,
      contains(finalTranscript),
    );
  } finally {
    if (!completer.isCompleted) {
      completer.complete(null);
    }
    _onDemoStopDictation = null;
    ctrl.media.debugDictateHostOverride = null;
  }

  // Clear the dictated draft cleanly before the Live Voice beat.
  if (composerField.evaluate().isNotEmpty) {
    tester.widget<EditableText>(composerField.first).controller.clear();
  }
  await tester.pump(const Duration(seconds: 5));
  await tester.pumpAndSettle();
}

Future<void> _recordLiveVoiceBeat(
  WidgetTester tester,
  FolioController ctrl,
  GalleryGateway gw,
  BistreLocalizationController l10n,
  _DemoRecorder rec,
  DemoPointerController ptr, {
  required bool isMobile,
}) async {
  final voiceBtn = find.bySemanticsLabel(l10n.t(L10nKey.composerLiveVoicePill));
  if (voiceBtn.evaluate().isEmpty) return;

  if (isMobile) {
    await _touchTap(tester, rec, ptr, voiceBtn, fadeIn: true);
  } else {
    await _glideAndTap(tester, rec, ptr, voiceBtn, fadeIn: true);
  }
  await rec.animate(10);

  final sid = ctrl.voiceController.liveVoiceSessionId ?? 'live_stub_1';
  gw.emit(LiveVoiceStateEvent(sessionId: sid, state: 'listening'));
  await rec.animate(12);

  // Drive a natural vocal amplitude envelope across 84 frames (1.4 s) with live transcript.
  const transcriptParts = <String>[
    'Summarize ',
    'the SQLite WAL ',
    'checkpoint benchmarks',
  ];
  for (var i = 0; i < 84; i++) {
    if (i == 10) {
      gw.emit(
        LiveVoiceTranscriptEvent(
          sessionId: sid,
          role: 'user',
          text: transcriptParts[0],
          isFinal: false,
        ),
      );
    } else if (i == 32) {
      gw.emit(
        LiveVoiceTranscriptEvent(
          sessionId: sid,
          role: 'user',
          text: transcriptParts[1],
          isFinal: false,
        ),
      );
    } else if (i == 56) {
      gw.emit(
        LiveVoiceTranscriptEvent(
          sessionId: sid,
          role: 'user',
          text: transcriptParts[2],
          isFinal: false,
        ),
      );
    }
    final t = i / 84.0;
    final env = math.sin(t * math.pi);
    final wave = 0.25 + 0.65 * env * (0.55 + 0.45 * math.sin(i * 0.42).abs());
    ctrl.voiceController.voiceAmplitudeNotifier.value = wave.clamp(0.0, 1.0);
    await rec.captureFrame();
  }
  ctrl.voiceController.voiceAmplitudeNotifier.value = 0.08;
  await rec.hold(42);

  final endLiveBtn = find.bySemanticsLabel(l10n.t(L10nKey.voicePillEndLive));
  if (endLiveBtn.evaluate().isNotEmpty) {
    if (isMobile) {
      await _touchTap(tester, rec, ptr, endLiveBtn);
    } else {
      await _glideAndTap(tester, rec, ptr, endLiveBtn);
    }
  } else {
    await ctrl.voiceController.stopLiveVoice();
    await rec.animate(10);
  }
}

Future<void> _showCaptionCue(
  _DemoRecorder rec,
  DemoCaptionController cap,
  List<DemoCaptionCue> cues,
  String sceneId,
) async {
  final cue = cues.firstWhere((c) => c.sceneId == sceneId);
  final resolvedText = resolveDemoCaptionText(cue, rec.l10n);
  if (cap.isVisible && cap.text == resolvedText && cap.targetVisible) {
    return;
  }
  if (cap.isVisible || cap.targetVisible) {
    cap.hide();
    await rec.animate(cap.fadeOutFrames);
    rec.finishCaptionSpan();
  }
  rec.startCaptionSpan(cue.sceneId, resolvedText);
  cap.show(resolvedText);
  await rec.animate(cap.fadeInFrames);
}

Future<void> _hideCaption(_DemoRecorder rec, DemoCaptionController cap) async {
  if (!cap.isVisible && !cap.targetVisible) return;
  cap.hide();
  await rec.animate(cap.fadeOutFrames + 2);
  rec.finishCaptionSpan();
}

void _verifyCaptionTimeline(
  _DemoRecorder rec,
  DemoCaptionController cap,
  List<DemoCaptionCue> expectedCues,
) {
  expect(BistreThemePreset.tryById('day'), isNotNull);
  expect(BistreThemePreset.tryById('night'), isNotNull);
  final dayLabel = rec.l10n.t(L10nKey.shellThemeDay);
  final nightLabel = rec.l10n.t(L10nKey.shellThemeNight);
  expect(dayLabel, isNotEmpty);
  expect(nightLabel, isNotEmpty);

  expect(
    rec.captionSpans.map((s) => s.sceneId).toList(),
    expectedCues.map((c) => c.sceneId).toList(),
  );
  expect(
    rec.captionSpans.map((s) => s.text).toList(),
    expectedCues.map((c) => resolveDemoCaptionText(c, rec.l10n)).toList(),
  );
  for (final span in rec.captionSpans) {
    expect(span.startFrame, greaterThan(0));
    expect(span.endFrame, isNotNull);
    expect(span.endFrame! - span.startFrame, greaterThanOrEqualTo(30));
    expect(span.text.length, lessThanOrEqualTo(54));
    expect(span.text.contains('{'), isFalse);
    expect(span.text.contains('}'), isFalse);
    expect(span.text.contains('\u2014'), isFalse);
    final lowerText = span.text.toLowerCase();
    for (final stale in const <String>[
      'warm sepia',
      'warm paper',
      'warm charcoal',
      'warm dark',
    ]) {
      expect(lowerText.contains(stale), isFalse);
    }
    if (span.sceneId == 'settings_appearance') {
      expect(span.text, contains(dayLabel));
      expect(span.text, contains(nightLabel));
    }
    if (span.sceneId == 'dark_chat') {
      expect(span.text, contains(nightLabel));
    }
  }
  expect(cap.isVisible, isFalse);
  expect(cap.text, isEmpty);
}

/// Restores the exact initial Light theme Welcome state so the final hero frames
/// match frame 0 pixel-for-pixel for continuous looping.
Future<void> _restoreCleanWelcomeState(
  WidgetTester tester,
  FolioController ctrl,
  GalleryGateway gw, {
  required String welcomeThreadId,
  required List<EngineThread> initialThreads,
}) async {
  FocusManager.instance.primaryFocus?.unfocus();
  if (ctrl.workbenchOpen) ctrl.closeWorkbench();
  if (ctrl.searchPanelOpen) ctrl.toggleSearchPanel();
  ctrl.closeGlobalSearch();
  ctrl.closeCommandPalette();
  ctrl.threadStore.comparingBranchParents.clear();
  await ctrl.voiceController.cancelDictation(force: true);
  await ctrl.voiceController.stopLiveVoice();
  await _switchThemeCleanly(tester, ctrl, 'day');
  gw.nodes.removeWhere((n) => n.threadId == welcomeThreadId);
  gw.threads
    ..clear()
    ..addAll(initialThreads);
  await ctrl.assistantCatalogController.selectAssistant('default_assistant');
  await ctrl.threadController.selectThread(welcomeThreadId);
  await ctrl.threadController.renameThread(welcomeThreadId, 'New chat');
  gw.threads
    ..clear()
    ..addAll(initialThreads);
  ctrl.threadStore.threads = List<EngineThread>.of(initialThreads);
  ctrl.threadStore.notify();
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
  DemoPointerVariant hoverVariant = DemoPointerVariant.hand,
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
  ptr.setVariant(hoverVariant);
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
  ptr.setVariant(DemoPointerVariant.arrow);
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
    required this.l10n,
    required this.outDir,
    required this.devicePixelRatio,
    required this.writeDisk,
    this.pointer,
    this.caption,
  });

  final WidgetTester tester;
  final GlobalKey boundaryKey;
  final BistreLocalizationController l10n;
  final Directory outDir;
  final double devicePixelRatio;
  final bool writeDisk;
  final DemoPointerController? pointer;
  final DemoCaptionController? caption;

  int frameCount = 0;
  final List<_RecordedCaptionSpan> captionSpans = <_RecordedCaptionSpan>[];

  void startCaptionSpan(String sceneId, String text) {
    finishCaptionSpan();
    captionSpans.add(
      _RecordedCaptionSpan(
        sceneId: sceneId,
        text: text,
        startFrame: frameCount,
      ),
    );
  }

  void finishCaptionSpan() {
    if (captionSpans.isEmpty) return;
    captionSpans.last.endFrame ??= frameCount;
  }

  void writeCaptionManifest() {
    if (!writeDisk) return;
    finishCaptionSpan();
    final payload = <String, Object?>{
      'total_frames': frameCount,
      'captions': captionSpans
          .map(
            (s) => <String, Object?>{
              'scene_id': s.sceneId,
              'text': s.text,
              'start_frame': s.startFrame,
              'end_frame': s.endFrame ?? frameCount,
            },
          )
          .toList(),
    };
    File('${outDir.path}/captions.json')
        .writeAsStringSync(const JsonEncoder.withIndent('  ').convert(payload));
  }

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

    final firstFramePath = await captureFrame();
    if (!writeDisk || firstFramePath == null) {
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
      _linkOrCopyFrameSync(firstFramePath, '${outDir.path}/$name');
    }
  }

  Future<String?> captureFrame() async {
    pointer?.advanceFrame();
    caption?.advanceFrame();
    await tester.pump(_kFrameStep);
    final idx = frameCount++;
    if (!writeDisk) return null;
    String? framePath;
    await tester.runAsync(() async {
      final ro =
          boundaryKey.currentContext!.findRenderObject()!
              as RenderRepaintBoundary;
      final img = await ro.toImage(pixelRatio: devicePixelRatio);
      final data = await img.toByteData(format: ui.ImageByteFormat.png);
      img.dispose();
      if (data != null) {
        final bytes = data.buffer.asUint8List();
        final name = 'frame_${idx.toString().padLeft(4, '0')}.png';
        framePath = '${outDir.path}/$name';
        File(framePath!).writeAsBytesSync(bytes);
      }
    });
    return framePath;
  }
}

typedef _U8Ptr = ffi.Pointer<ffi.Uint8>;
typedef _PosixMalloc = _U8Ptr Function(int);
typedef _PosixFree = void Function(_U8Ptr);
typedef _PosixLink = int Function(_U8Ptr, _U8Ptr);

final class _PosixHardlink {
  _PosixHardlink._(this._malloc, this._free, this._link);

  static _PosixHardlink? _cached;
  static bool _unavailable = false;

  final _PosixMalloc _malloc;
  final _PosixFree _free;
  final _PosixLink _link;

  static _PosixHardlink? tryLoad() {
    if (_unavailable) return null;
    if (_cached != null) return _cached;
    if (!Platform.isLinux && !Platform.isMacOS) {
      _unavailable = true;
      return null;
    }
    try {
      final lib = ffi.DynamicLibrary.process();
      _cached = _PosixHardlink._(
        lib.lookupFunction<_U8Ptr Function(ffi.IntPtr), _PosixMalloc>('malloc'),
        lib.lookupFunction<ffi.Void Function(_U8Ptr), _PosixFree>('free'),
        lib.lookupFunction<ffi.Int32 Function(_U8Ptr, _U8Ptr), _PosixLink>(
          'link',
        ),
      );
      return _cached;
    } on Object catch (e) {
      debugPrint('[demo_capture] POSIX link unavailable: $e');
      _unavailable = true;
      return null;
    }
  }

  bool linkSync(String sourcePath, String destPath) {
    final srcBytes = utf8.encode(sourcePath);
    final dstBytes = utf8.encode(destPath);
    final srcPtr = _malloc(srcBytes.length + 1);
    final dstPtr = _malloc(dstBytes.length + 1);
    if (srcPtr == ffi.nullptr || dstPtr == ffi.nullptr) {
      if (srcPtr != ffi.nullptr) _free(srcPtr);
      if (dstPtr != ffi.nullptr) _free(dstPtr);
      return false;
    }
    try {
      final srcView = srcPtr.asTypedList(srcBytes.length + 1);
      srcView.setAll(0, srcBytes);
      srcView[srcBytes.length] = 0;
      final dstView = dstPtr.asTypedList(dstBytes.length + 1);
      dstView.setAll(0, dstBytes);
      dstView[dstBytes.length] = 0;
      return _link(srcPtr, dstPtr) == 0;
    } finally {
      _free(srcPtr);
      _free(dstPtr);
    }
  }
}

void _linkOrCopyFrameSync(String sourcePath, String destPath) {
  final posix = _PosixHardlink.tryLoad();
  if (posix != null && posix.linkSync(sourcePath, destPath)) {
    return;
  }
  File(sourcePath).copySync(destPath);
}
