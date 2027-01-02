/// Shared deterministic 60 fps showcase harness, fixture seeding, human-paced
/// pointer/touch/typing drivers, and direct raw-RGBA `ffmpeg` streaming pipe for
/// `demo_capture_desktop_test.dart` and `demo_capture_mobile_test.dart`.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/main.dart';
import 'package:bistre_app/platform/desktop_host_helpers.dart';
import 'package:bistre_app/platform/host_bridge.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'gallery_sheets.dart' show seedMultiKeyProvider;
import 'support/demo_caption_overlay.dart';
import 'support/demo_pointer_overlay.dart';
import 'support/demo_stage_cue_overlay.dart';
import 'support/fake_context.dart' show kTestChatModel, kTestProModel;
import 'support/gallery_harness.dart';
import 'support/gallery_scenes.dart';
import 'support/recording_stub_gateway.dart' show StubCall;
import 'support/shell_harness.dart' show configureTestView;
import 'support/test_helpers.dart' show mockHostChannel;

const Size kDesktopPhysicalSize = Size(1920, 1080);
const double kDesktopDevicePixelRatio = 1.5;

const Size kMobilePhysicalSize = Size(1080, 2340);
const double kMobileDevicePixelRatio = 3.0;

// Exact 60.000 fps frame interval (16.667 ms) so animation physics match video playback 1:1.
const Duration kDemoFrameStep = Duration(microseconds: 16667);

// HCI-calibrated human-paced timing baselines at 60 fps (60 frames = 1.0 s):
// - Choice visual reaction time: ~400 ms (24 frames)
// - Pre-click hover confirmation: ~300 ms (18 frames)
// - Physical keycap click down-up: ~117 ms (7 frames)
// - Post-action spring settle + comprehension: ~733 ms (24 + 20 frames)
const int kReactionFrames = 24;
const int kPreClickHoverFrames = 18;
const int kPressHoldFrames = 7;
const int kPostClickAnimateFrames = 24;
const int kPostClickSettleHoldFrames = 20;
const int kCleanLaunchHoldFrames = 48;
const int kWelcomeOrientationHoldFrames = 108;
const int kSimpleDwellFrames = 96;
const int kScreenDwellFrames = 138;
const int kStreamedReplyDwellFrames = 138;
const int kFinalHeroHoldFrames = 66;

const String kDemoPrompt = 'Compare SQLite WAL checkpoint modes';

Map<String, Object?> _loadDemoAuditConfig() {
  var dir = Directory.current.absolute;
  for (var i = 0; i < 6; i++) {
    final file = File('${dir.path}/.guard/demo_audit.json');
    if (file.existsSync()) {
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is Map<String, Object?>) return decoded;
    }
    final parent = dir.parent;
    if (parent.path == dir.path) break;
    dir = parent;
  }
  return const <String, Object?>{};
}

final Map<String, Object?> _demoAuditCfg = _loadDemoAuditConfig();
final double _kBlankStddevThreshold =
    (_demoAuditCfg['blank_stddev_threshold'] as num?)?.toDouble() ?? 4.0;
final double _kMaxLoopWrapDiffMean =
    (_demoAuditCfg['loop_wrap_diff_max'] as num?)?.toDouble() ?? 1.0;
final double _kMaxUiNearBlackFraction =
    (_demoAuditCfg['max_ui_near_black_fraction'] as num?)?.toDouble() ?? 0.005;
final double _kMinUiLumaDipRatio =
    (_demoAuditCfg['luminance_dip_ratio'] as num?)?.toDouble() ?? 0.85;
final double _kMinUiLumaDipDelta =
    (_demoAuditCfg['min_luminance_dip_delta'] as num?)?.toDouble() ?? 18.0;
final int _kMaxUiFlashWindowFrames =
    (_demoAuditCfg['max_flash_dip_frames'] as num?)?.toInt() ?? 8;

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

class RecordedCaptionSpan {
  RecordedCaptionSpan({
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
    'workspace',
    'Local-first Bistre Atelier with tactile paper depth',
  ),
  DemoCaptionCue(
    'branch_compare',
    'Compare sibling branches inline on one calm row',
  ),
  DemoCaptionCue(
    'rich_artifacts',
    'Read math plaques, tables, and diagrams inline',
  ),
  DemoCaptionCue(
    'model_picker',
    'Switch models and inspect context budget live',
  ),
  DemoCaptionCue(
    'live_stream',
    'Review split-diff tool approvals and live replies',
  ),
  DemoCaptionCue(
    'live_voice',
    'Talk hands-free with live acoustic voice captions',
  ),
  DemoCaptionCue(
    'studio',
    'Track runs, prompts, and files in Studio Workbench',
  ),
  DemoCaptionCue(
    'command_menu',
    'Jump anywhere with the filigree command palette',
  ),
  DemoCaptionCue(
    'settings_providers',
    'Configure providers and tactile brass switches',
  ),
  DemoCaptionCue(
    'settings_appearance',
    'Switch cleanly between {dayTheme} and {nightTheme}',
  ),
  DemoCaptionCue(
    'dark_chat',
    'Read code and threads in candlelit {nightTheme}',
  ),
];

const List<DemoCaptionCue> kMobileDemoCaptions = <DemoCaptionCue>[
  DemoCaptionCue('workspace', 'First-class portrait reading and drafting deck'),
  DemoCaptionCue(
    'mobile_tools',
    'Toggle Act or Plan mode and tools from one sheet',
  ),
  DemoCaptionCue('mobile_hub', 'Browse chats and assistants in Pocket Hub'),
  DemoCaptionCue(
    'rich_artifacts',
    'Scroll math plaques, tables, and flowcharts inline',
  ),
  DemoCaptionCue(
    'branch_compare',
    'Inspect and compare sibling branches inline',
  ),
  DemoCaptionCue(
    'live_stream',
    'Approve file edits and follow streamed replies',
  ),
  DemoCaptionCue(
    'live_voice',
    'Talk hands-free with live acoustic voice captions',
  ),
  DemoCaptionCue(
    'settings_appearance',
    'Switch cleanly between {dayTheme} and {nightTheme}',
  ),
  DemoCaptionCue(
    'dark_chat',
    'Read code and threads in candlelit {nightTheme}',
  ),
];

BistreThemeData resolveDemoTheme(FolioController ctrl) =>
    BistreThemePreset.resolvePreset(
      ctrl.settings.theme,
      isDark: ctrl.isDark,
    ).theme;

VoidCallback? _onDemoStopDictation;

void mockDemoDesktopHost(WidgetTester tester) {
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

void seedDemoFixtures(GalleryGateway gw) {
  final now = galleryClock().millisecondsSinceEpoch;
  gw.settings = gw.settings.copyWith(otaAutoCheck: false);
  seedContextSkills(gw);
  seedMultiKeyProvider(gw);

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
    ..on<EngineNode>('streamReply', handleDemoSend)
    ..on<EngineNode>('streamReplyWithContext', handleDemoSend);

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

Future<void> showCaptionCue(
  DemoRecorder rec,
  DemoCaptionController cap,
  List<DemoCaptionCue> cues,
  String sceneId,
) async {
  final idx = cues.indexWhere((c) => c.sceneId == sceneId);
  final cue = cues[idx];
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
  cap.show(resolvedText, chapterIndex: idx + 1, totalChapters: cues.length);
  await rec.animate(cap.fadeInFrames);
}

Future<void> hideCaption(DemoRecorder rec, DemoCaptionController cap) async {
  if (!cap.isVisible && !cap.targetVisible) return;
  cap.hide();
  await rec.animate(cap.fadeOutFrames + 2);
  rec.finishCaptionSpan();
}

/// Highlights [finder]'s live bounds with machined brass corner brackets and a
/// compact Atelier callout micro-tag so viewers immediately see what is featured.
Future<void> spotlightWidget(
  WidgetTester tester,
  DemoRecorder rec,
  DemoStageCueController cue,
  Finder finder, {
  required String label,
  int dwellFrames = 38,
}) async {
  if (finder.evaluate().isEmpty) return;
  final rect = tester.getRect(finder.first);
  if (rect.isEmpty || !rect.isFinite) return;
  cue.showSpotlight(rect, label: label);
  await rec.animate(cue.spotlightFadeInFrames);
  if (dwellFrames > 0) {
    await rec.hold(dwellFrames);
  }
}

/// Smoothly dismisses any active brass spotlight frame.
Future<void> clearSpotlight(
  DemoRecorder rec,
  DemoStageCueController cue,
) async {
  if (!cue.spotlightTargetVisible && cue.spotlightOpacity <= 0.001) return;
  cue.hideSpotlight();
  await rec.animate(cue.spotlightFadeOutFrames + 2);
}

/// Displays sculpted physical 3D letterpress keycaps (`['Ctrl', 'B']`) while
/// dispatching a keyboard shortcut so viewers see and feel the keypress live.
Future<void> triggerDemoShortcut(
  WidgetTester tester,
  DemoRecorder rec,
  DemoStageCueController cue, {
  required List<String> keyLabels,
  required String actionLabel,
  required Future<void> Function() dispatch,
  int postFrames = 32,
  bool keepVisible = false,
}) async {
  cue.showShortcut(keyLabels, action: actionLabel);
  await rec.animate(cue.shortcutFadeInFrames + 4);
  cue.setShortcutPressed(true);
  await rec.animate(kPressHoldFrames);
  await dispatch();
  await rec.animate(6);
  cue.setShortcutPressed(false);
  await rec.animate(postFrames);
  if (!keepVisible) {
    cue.hideShortcut();
    await rec.animate(cue.shortcutFadeOutFrames + 2);
  }
}

void verifyCaptionTimeline(
  DemoRecorder rec,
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

/// Restores the exact flagship initial workspace (`t-1` Refactor SQLite WAL actor,
/// Light theme, bottom-anchored scroll, original assistant & clean thread catalog)
/// for pixel-identical seamless loops.
Future<void> restoreFlagshipWorkspaceState(
  WidgetTester tester,
  FolioController ctrl,
  GalleryGateway gw, {
  required List<EngineThread> initialThreads,
  required List<EngineNode> initialNodes,
  required String initialAssistantId,
  required bool sidebarOpen,
}) async {
  FocusManager.instance.primaryFocus?.unfocus();
  if (ctrl.settingsOpen) ctrl.settingsController.closeSettings();
  if (ctrl.settingsController.workbenchOpen) {
    ctrl.settingsController.closeWorkbench();
  }
  if (ctrl.searchPanelOpen) ctrl.settingsController.toggleSearchPanel();
  ctrl.settingsController.closeGlobalSearch();
  ctrl.settingsController.closeCommandPalette();
  ctrl.threadStore.comparingBranchParents.clear();
  await ctrl.voiceController.cancelDictation(force: true);
  await ctrl.voiceController.stopLiveVoice();
  await switchThemeCleanly(tester, ctrl, 'day');
  ctrl.settingsController.setSidebarTab(SidebarTab.chat);
  if (ctrl.sidebarOpenNotifier.value != sidebarOpen) {
    ctrl.sidebarOpenNotifier.value = sidebarOpen;
  }
  gw.nodes
    ..clear()
    ..addAll(initialNodes);
  gw.threads
    ..clear()
    ..addAll(initialThreads);
  ctrl.threadStore.threads = List<EngineThread>.of(initialThreads);
  ctrl.threadStore.notify();
  await ctrl.assistantCatalogController.selectAssistant(initialAssistantId);
  await ctrl.assistantCatalogController.setEffectiveWebSearchEndpoint('');
  await ctrl.threadController.selectThread('t-1');
  await ctrl.threadController.setActiveThreadMode('act');
  await ctrl.providerCatalogController.selectActiveProviderModel(
    'openai',
    kTestChatModel,
    forOpenChat: true,
  );
  await tester.pump(const Duration(seconds: 5));
  await tester.pumpAndSettle();
  final feed = find.bySubtype<CustomScrollView>();
  if (feed.evaluate().isNotEmpty) {
    final scrollable = find.descendant(
      of: feed.first,
      matching: find.byType(Scrollable),
    );
    if (scrollable.evaluate().isNotEmpty) {
      final pos = tester.state<ScrollableState>(scrollable.first).position;
      pos.jumpTo(pos.maxScrollExtent);
    }
  }
  await tester.pump(const Duration(seconds: 2));
  await tester.pumpAndSettle();
}

int fittsTravelFrames(double distance) {
  if (distance < 4.0) return 0;
  final indexOfDifficulty = math.log(1.0 + distance / 44.0) / math.ln2;
  return (24.0 + 6.4 * indexOfDifficulty).round().clamp(30, 52);
}

Future<void> glideTap(
  WidgetTester tester,
  DemoRecorder rec,
  DemoPointerController ptr,
  Finder finder, {
  bool fadeIn = false,
  int reactionFrames = kReactionFrames,
  DemoPointerVariant hoverVariant = DemoPointerVariant.hand,
  Future<void> Function()? action,
}) async {
  if (reactionFrames > 0) {
    await rec.hold(reactionFrames);
  }
  final target = tester.getCenter(finder.first);
  final dist = (target - ptr.position).distance;
  final steps = fittsTravelFrames(dist);
  if (steps > 0) {
    await glidePointer(rec, ptr, target, steps: steps, fadeIn: fadeIn);
  } else if (fadeIn && !ptr.visible) {
    ptr.showAt(target);
  }
  ptr.setVariant(hoverVariant);
  await rec.hold(kPreClickHoverFrames);
  await _clickEffect(rec, ptr, action ?? () => tester.tap(finder.first));
}

Future<void> touchTap(
  WidgetTester tester,
  DemoRecorder rec,
  DemoPointerController ptr,
  Finder finder, {
  bool fadeIn = false,
  int reactionFrames = kReactionFrames,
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

Future<void> glidePointer(
  DemoRecorder rec,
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
  final arcMag = math.min(dist * 0.06, 20.0);
  await ptr.moveTo(
    target,
    frames: steps,
    arcHeight: arcMag,
    stepExternally: true,
    onFrame: rec.captureFrame,
  );
}

Future<void> _clickEffect(
  DemoRecorder rec,
  DemoPointerController ptr,
  Future<void> Function() action,
) async {
  ptr.pressDown(emitClickRing: true);
  await rec.animate(kPressHoldFrames);
  await action();
  ptr.release();
  await rec.animate(kPostClickAnimateFrames);
  await rec.hold(kPostClickSettleHoldFrames);
}

Future<void> _touchEffect(
  DemoRecorder rec,
  DemoPointerController ptr,
  Offset target,
  Future<void> Function() action,
) async {
  ptr.pressDown(at: target);
  await rec.animate(kPressHoldFrames);
  await action();
  ptr.release();
  await rec.animate(kPostClickAnimateFrames);
  await rec.hold(kPostClickSettleHoldFrames);
}

Future<void> fadeOutPointer(
  DemoRecorder rec,
  DemoPointerController ptr, {
  required int steps,
}) async {
  ptr.hide();
  await rec.animate(steps);
}

Future<void> switchThemeCleanly(
  WidgetTester tester,
  FolioController ctrl,
  String themeId, {
  DemoRecorder? rec,
}) async {
  await ctrl.applySettingMutation(
    EngineSettingMutation.textValue('theme', themeId),
    quiet: true,
  );
  if (rec != null) {
    await rec.animate(18);
  } else {
    await tester.pump(const Duration(milliseconds: 280));
    await tester.pump(kDemoFrameStep);
  }
}

Future<void> recordLiveStreamingBeat(
  WidgetTester tester,
  GalleryGateway gw,
  DemoRecorder rec, {
  required String threadId,
  String? parentUserId,
  DemoPointerController? mobileTouch,
  DemoPointerController? desktopPointer,
  DemoStageCueController? stageCue,
}) async {
  const liveNodeId = 'live-demo';
  gw.emit(RunStartedEvent(threadId: threadId, nodeId: liveNodeId));
  await rec.animate(14);

  const thinkingText =
      'Checking WAL frame count and concurrent reader latency.';
  gw.emit(
    ThinkingDeltaEvent(
      threadId: threadId,
      nodeId: liveNodeId,
      delta: thinkingText,
    ),
  );
  await rec.animate(42);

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
  await rec.animate(30);

  // Showcase the double-line filigree Tool Approval card with inline diff!
  gw.emit(
    ToolApprovalRequestedEvent(
      threadId: threadId,
      runId: 'run-demo',
      callId: 'c-edit',
      toolName: 'edit',
      argumentsJson: '{"path":"crates/bistre-storage/src/wal.rs","old":"synchronous = FULL","new":"synchronous = NORMAL"}',
      riskTier: 'tier1_reversible_edit',
    ),
  );
  await rec.animate(32);
  await scrollFeedSmoothly(tester, rec, targetFraction: 1.0, steps: 20);
  final approveBtn = find.text(rec.l10n.t(L10nKey.toolApproveOnce));
  if (stageCue != null && approveBtn.evaluate().isNotEmpty) {
    await spotlightWidget(
      tester,
      rec,
      stageCue,
      approveBtn.first,
      label: 'Tactile Split-Diff Approval',
      dwellFrames: 64,
    );
  } else {
    await rec.hold(72);
  }

  if (approveBtn.evaluate().isNotEmpty) {
    final ptr = mobileTouch ?? desktopPointer;
    if (ptr != null) {
      await demoTap(
        tester,
        rec,
        ptr,
        approveBtn.first,
        isMobile: mobileTouch != null,
        fadeIn: true,
        reactionFrames: 14,
      );
    } else {
      await tester.tap(approveBtn.first);
    }
  }
  if (stageCue != null) {
    await clearSpotlight(rec, stageCue);
  }
  gw.emit(
    ToolExecutionUpdatedEvent(
      threadId: threadId,
      runId: 'run-demo',
      callId: 'c-edit',
      toolName: 'edit',
      riskTier: 'tier1_reversible_edit',
      status: 'completed',
      summary: 'edit crates/bistre-storage/src/wal.rs',
      outputText: 'Applied 1 hunk',
    ),
  );
  await rec.animate(26);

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
    await rec.animate(4);
  }
  await rec.animate(18);
  await scrollFeedSmoothly(
    tester,
    rec,
    targetFraction: 1.0,
    steps: mobileTouch != null ? 14 : 16,
  );
  await rec.hold(kStreamedReplyDwellFrames);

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
  await rec.animate(10);
}

/// Shared test runner for Desktop and Mobile deterministic 60 fps showcases.
Future<void> runDemoShowcaseTest(
  WidgetTester tester, {
  required Size physicalSize,
  required double devicePixelRatio,
  required Offset initialPointerPosition,
  required String presetName,
  required String mp4OutputName,
  required bool isMobile,
  required List<DemoCaptionCue> expectedCaptions,
  required Future<void> Function(
    WidgetTester tester,
    FolioController ctrl,
    GalleryGateway gw,
    BistreLocalizationController l10n,
    DemoRecorder rec,
    DemoPointerController ptr,
    DemoCaptionController cap,
    DemoStageCueController cue,
  )
  record,
}) async {
  resetGalleryView(tester);
  configureTestView(tester, physicalSize, registerTearDown: false);
  tester.view.devicePixelRatio = devicePixelRatio;
  mockDemoDesktopHost(tester);

  final (ctrl, gw, l10n) = await bootGalleryController(
    clock: galleryClock,
    fixtures: seedDemoFixtures,
  );
  l10n.setLocale('en');

  final pointer = DemoPointerController(
    initialPosition: initialPointerPosition,
  );
  final caption = DemoCaptionController();
  final stageCue = DemoStageCueController();
  final recorder = DemoRecorder(
    tester: tester,
    boundaryKey: GlobalKey(),
    uiBoundaryKey: GlobalKey(),
    l10n: l10n,
    pointer: pointer,
    caption: caption,
    stageCue: stageCue,
    resolveThemeId: () => ctrl.settings.theme,
    presetName: presetName,
    mp4OutputName: mp4OutputName,
    physicalSize: physicalSize,
    devicePixelRatio: devicePixelRatio,
    writeDisk: Platform.environment['BISTRE_CAPTURE_DEMO'] == '1',
  );
  await recorder.start();
  try {
    final app = DemoCaptionOverlay(
      controller: caption,
      themeListenable: ctrl,
      resolveTheme: () => resolveDemoTheme(ctrl),
      compact: isMobile,
      child: DemoStageCueOverlay(
        controller: stageCue,
        themeListenable: ctrl,
        resolveTheme: () => resolveDemoTheme(ctrl),
        compact: isMobile,
        child: RepaintBoundary(
          key: recorder.uiBoundaryKey,
          child: BistreApp(l10nController: l10n, folioController: ctrl),
        ),
      ),
    );
    await tester.pumpWidget(
      RepaintBoundary(
        key: recorder.boundaryKey,
        child: isMobile
            ? DemoTouchOverlay(
                controller: pointer,
                devicePixelRatio: devicePixelRatio,
                child: app,
              )
            : DemoPointerOverlay(
                controller: pointer,
                devicePixelRatio: devicePixelRatio,
                child: app,
              ),
      ),
    );
    await tester.pumpAndSettle();

    await record(tester, ctrl, gw, l10n, recorder, pointer, caption, stageCue);

    expect(tester.takeException(), isNull);
    expect(recorder.frameCount, greaterThan(400));
    expect(stageCue.isVisible, isFalse);
    verifyCaptionTimeline(recorder, caption, expectedCaptions);
    await recorder.finish();
  } finally {
    await recorder.abortIfRunning();
    stageCue.dispose();
    caption.dispose();
    pointer.dispose();
    ctrl.dispose();
    await gw.shutdown();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
  }
}

/// Dispatches a human-paced tap via touch (mobile) or pointer glide (desktop).
Future<void> demoTap(
  WidgetTester tester,
  DemoRecorder rec,
  DemoPointerController ptr,
  Finder finder, {
  required bool isMobile,
  bool fadeIn = false,
  int reactionFrames = 18,
}) => isMobile
    ? touchTap(
        tester,
        rec,
        ptr,
        finder,
        fadeIn: fadeIn,
        reactionFrames: reactionFrames,
      )
    : glideTap(
        tester,
        rec,
        ptr,
        finder,
        fadeIn: fadeIn,
        reactionFrames: reactionFrames,
      );

Future<void> recordBranchCompareBeat(
  WidgetTester tester,
  FolioController ctrl,
  BistreLocalizationController l10n,
  DemoRecorder rec,
  DemoPointerController ptr, {
  required bool isMobile,
  DemoStageCueController? stageCue,
}) async {
  if (!isMobile) {
    final headerSwitcher = find.byKey(
      const ValueKey<String>('shell.header_branch_switcher'),
    );
    if (headerSwitcher.evaluate().isNotEmpty) {
      if (stageCue != null) {
        await spotlightWidget(
          tester,
          rec,
          stageCue,
          headerSwitcher,
          label: 'Branch History Switcher',
          dwellFrames: 26,
        );
      }
      await demoTap(
        tester,
        rec,
        ptr,
        headerSwitcher,
        isMobile: false,
        fadeIn: true,
        reactionFrames: kReactionFrames,
      );
      if (stageCue != null) await clearSpotlight(rec, stageCue);
      await rec.hold(54);
      if (stageCue != null) {
        await triggerDemoShortcut(
          tester,
          rec,
          stageCue,
          keyLabels: const <String>['Esc'],
          actionLabel: 'Dismiss popover',
          dispatch: () => tester.sendKeyEvent(LogicalKeyboardKey.escape),
          postFrames: 18,
        );
      } else {
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await rec.animate(14);
      }
    }
  }

  final counter = find.byKey(const ValueKey<String>('passage_branch_counter'));
  if (counter.evaluate().isEmpty) {
    await scrollFeedSmoothly(tester, rec, targetFraction: 0.0, steps: 10);
  }
  expect(counter, findsAtLeastNWidgets(1));
  await tester.ensureVisible(counter.first);
  await tester.pumpAndSettle();
  if (isMobile && tester.getCenter(counter.first).dy > 520) {
    await scrollFeedSmoothly(tester, rec, targetFraction: 1.0, steps: 12);
  }

  await demoTap(
    tester,
    rec,
    ptr,
    counter,
    isMobile: isMobile,
    fadeIn: true,
    reactionFrames: kReactionFrames,
  );
  await rec.animate(16);
  final popover = find.byKey(const ValueKey<String>('branch_navigator_ledger'));
  expect(popover, findsOneWidget);
  await rec.hold(72);

  final popoverCompare = find.byKey(
    const ValueKey<String>('branch_nav_compare_0'),
  );
  expect(popoverCompare, findsOneWidget);
  if (!isMobile) {
    final mouse = await tester.createGesture(kind: ui.PointerDeviceKind.mouse);
    await mouse.addPointer(location: tester.getCenter(popoverCompare));
    await tester.pump(kDemoFrameStep);
    await demoTap(tester, rec, ptr, popoverCompare, isMobile: false);
    await mouse.removePointer();
  } else {
    await demoTap(tester, rec, ptr, popoverCompare, isMobile: true);
  }
  await rec.animate(20);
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
  if (stageCue != null) {
    await spotlightWidget(
      tester,
      rec,
      stageCue,
      compareFrame,
      label: 'Inline Branch Diff',
      dwellFrames: 68,
    );
    await clearSpotlight(rec, stageCue);
  } else {
    await rec.hold(84);
  }

  if (!isMobile) {
    final splitBtn = find.descendant(
      of: compareFrame,
      matching: find.text(l10n.t(L10nKey.chatBranchCompareModeSplit)),
    );
    expect(splitBtn, findsOneWidget);
    await tester.ensureVisible(splitBtn.first);
    await tester.pumpAndSettle();
    await demoTap(tester, rec, ptr, splitBtn.first, isMobile: false);
    await rec.hold(84);
  } else {
    final stackedBtn = find.descendant(
      of: compareFrame,
      matching: find.text(l10n.t(L10nKey.chatBranchCompareModeStacked)),
    );
    if (stackedBtn.evaluate().isNotEmpty) {
      await tester.ensureVisible(stackedBtn.first);
      await tester.pumpAndSettle();
      await demoTap(tester, rec, ptr, stackedBtn.first, isMobile: true);
      await rec.hold(72);
    }
  }

  await tester.ensureVisible(closeCompare.first);
  await tester.pumpAndSettle();
  await demoTap(tester, rec, ptr, closeCompare.first, isMobile: isMobile);
  await rec.animate(16);
}

Future<void> recordLocalDictationBeat(
  WidgetTester tester,
  FolioController ctrl,
  BistreLocalizationController l10n,
  DemoRecorder rec,
  DemoPointerController ptr, {
  required bool isMobile,
}) async {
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
    await demoTap(
      tester,
      rec,
      ptr,
      dictateBtn,
      isMobile: isMobile,
      fadeIn: true,
      reactionFrames: kReactionFrames,
    );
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
    await demoTap(tester, rec, ptr, stopBtn.first, isMobile: isMobile);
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

  if (composerField.evaluate().isNotEmpty) {
    tester.widget<EditableText>(composerField.first).controller.clear();
  }
  await tester.pump(const Duration(seconds: 5));
  await tester.pumpAndSettle();
}

Future<void> recordLiveVoiceBeat(
  WidgetTester tester,
  FolioController ctrl,
  GalleryGateway gw,
  BistreLocalizationController l10n,
  DemoRecorder rec,
  DemoPointerController ptr, {
  required bool isMobile,
  DemoStageCueController? stageCue,
}) async {
  final voiceBtn = find.bySemanticsLabel(l10n.t(L10nKey.composerLiveVoicePill));
  if (voiceBtn.evaluate().isEmpty) return;

  await demoTap(
    tester,
    rec,
    ptr,
    voiceBtn,
    isMobile: isMobile,
    fadeIn: true,
    reactionFrames: kReactionFrames,
  );
  await rec.animate(16);

  final sid = ctrl.voiceController.liveVoiceSessionId ?? 'live_stub_1';
  gw.emit(LiveVoiceStateEvent(sessionId: sid, state: 'listening'));
  await rec.animate(14);
  final voiceStrip = find.byKey(const Key('floating_voice_strip'));
  if (stageCue != null && voiceStrip.evaluate().isNotEmpty) {
    final r = tester.getRect(voiceStrip.first);
    if (!r.isEmpty && r.isFinite) {
      stageCue.showSpotlight(r, label: 'Hands-Free Acoustic Pill');
    }
  }

  const transcriptParts = <String>[
    'Summarize ',
    'the SQLite WAL ',
    'checkpoint benchmarks',
  ];
  for (var i = 0; i < 108; i++) {
    if (i == 12 || i == 42 || i == 72) {
      final part = transcriptParts[i == 12 ? 0 : (i == 42 ? 1 : 2)];
      gw.emit(
        LiveVoiceTranscriptEvent(
          sessionId: sid,
          role: 'user',
          text: part,
          isFinal: false,
        ),
      );
    }
    final t = i / 108.0;
    final env = math.sin(t * math.pi);
    final wave = 0.25 + 0.65 * env * (0.55 + 0.45 * math.sin(i * 0.36).abs());
    ctrl.voiceController.voiceAmplitudeNotifier.value = wave.clamp(0.0, 1.0);
    await rec.captureFrame();
  }
  ctrl.voiceController.voiceAmplitudeNotifier.value = 0.08;
  await rec.hold(48);
  if (stageCue != null) await clearSpotlight(rec, stageCue);

  final endLiveBtn = find.bySemanticsLabel(l10n.t(L10nKey.voicePillEndLive));
  if (endLiveBtn.evaluate().isNotEmpty) {
    await demoTap(
      tester,
      rec,
      ptr,
      endLiveBtn,
      isMobile: isMobile,
      reactionFrames: kReactionFrames,
    );
  } else {
    await ctrl.voiceController.stopLiveVoice();
    await rec.animate(16);
  }
}

int _humanCharFrames(String text, int index) {
  final ch = text[index];
  if (ch == ' ' || ch == '.' || ch == ',' || ch == '@' || ch == '-') {
    return 7;
  }
  final code = ch.codeUnitAt(0);
  if (code >= 65 && code <= 90) {
    return 7;
  }
  if (index > 0) {
    final pair = text.substring(index - 1, index + 1).toLowerCase();
    if (_kFastDigraphs.contains(pair)) {
      return 5;
    }
    return 5 + ((text.codeUnitAt(index - 1) + code) % 2);
  }
  return 6;
}

Future<void> typeGradually(
  WidgetTester tester,
  DemoRecorder rec,
  Finder field,
  String text,
) async {
  for (var i = 0; i < text.length; i++) {
    await tester.enterText(field, text.substring(0, i + 1));
    await rec.hold(_humanCharFrames(text, i));
  }
}

Future<void> scrollFeedSmoothly(
  WidgetTester tester,
  DemoRecorder rec, {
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

Future<void> scrollFeedWithTouch(
  WidgetTester tester,
  DemoRecorder rec,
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

  ptr.pressDown(at: startPoint);
  await rec.animate(4);
  for (var i = 1; i <= steps; i++) {
    final t = i / steps;
    final eased = t * t * (3 - 2 * t);
    pos.jumpTo(startScroll + (endScroll - startScroll) * eased);
    ptr.setPosition(Offset.lerp(startPoint, endPoint, eased)!);
    await rec.captureFrame();
  }
  ptr.release();
  await rec.animate(kPostClickAnimateFrames);
}

/// Streams raw RGBA frames directly into `ffmpeg` (default `-preset veryfast -crf 18`,
/// overridable via `BISTRE_DEMO_PRESET` / `BISTRE_DEMO_CRF`,
/// High@L4.2, `yuv420p`, `bt709/pc`, 60/1 CFR, `+faststart`), enforces in-memory
/// blank-frame and loop-wrap audits, captures live frames whenever ANY Flutter
/// ticker or overlay effect is active (zero mid-flight animation freezes), and
/// saves only the 3 audit PNGs (`frame_first.png`, `frame_mid.png`,
/// `frame_last.png`) plus `captions.json`.
class DemoRecorder {
  DemoRecorder({
    required this.tester,
    required this.boundaryKey,
    required this.uiBoundaryKey,
    required this.l10n,
    required this.presetName,
    required this.mp4OutputName,
    required this.physicalSize,
    required this.devicePixelRatio,
    required this.writeDisk,
    this.resolveThemeId,
    this.pointer,
    this.caption,
    this.stageCue,
  }) : outDir = Directory('build/demo_mp4/$presetName');

  final WidgetTester tester;
  final GlobalKey boundaryKey;
  final GlobalKey uiBoundaryKey;
  final BistreLocalizationController l10n;
  final String presetName;
  final String mp4OutputName;
  final Size physicalSize;
  final double devicePixelRatio;
  final bool writeDisk;
  final String Function()? resolveThemeId;
  final DemoPointerController? pointer;
  final DemoCaptionController? caption;
  final DemoStageCueController? stageCue;
  final Directory outDir;

  int frameCount = 0;
  int uniqueFrameCount = 0;
  final List<RecordedCaptionSpan> captionSpans = <RecordedCaptionSpan>[];

  Process? _ffmpeg;
  final StringBuffer _ffmpegStderr = StringBuffer();
  Future<void>? _stderrDone;
  Future<void>? _stdoutDone;
  Future<void>? _stdinDone;
  Object? _pipeWriteError;
  Uint8List? _firstRgba;
  Uint8List? _lastRgba;
  int? _midFrameIndex;
  bool _captureMidNext = false;
  double _minFrameStddev = double.infinity;
  double _maxUiNearBlackFraction = 0.0;
  double _minUiLuma = double.infinity;
  final List<({int frame, double luma, String themeId})> _uiLumaTrace =
      <({int frame, double luma, String themeId})>[];
  int _bufferedPipeFrames = 0;

  int get _width => physicalSize.width.round();
  int get _height => physicalSize.height.round();

  String get mp4Path => '${outDir.path}/$mp4OutputName';

  void startCaptionSpan(String sceneId, String text) {
    finishCaptionSpan();
    captionSpans.add(
      RecordedCaptionSpan(sceneId: sceneId, text: text, startFrame: frameCount),
    );
  }

  void finishCaptionSpan() {
    if (captionSpans.isEmpty) return;
    captionSpans.last.endFrame ??= frameCount;
  }

  /// Marks the next unique captured frame as `frame_mid.png` for keyframe audit.
  void captureMidKeyframeNext() {
    if (_midFrameIndex == null) {
      _captureMidNext = true;
    }
  }

  Future<void> start() async {
    if (!writeDisk) return;
    await tester.runAsync(() async {
      if (outDir.existsSync()) {
        for (final f in outDir.listSync().whereType<File>()) {
          if (f.path.endsWith('.png') ||
              f.path.endsWith('.mp4') ||
              f.path.endsWith('captions.json')) {
            f.deleteSync();
          }
        }
      } else {
        outDir.createSync(recursive: true);
      }

      final supportsFpsMode = await _detectFpsModeSupport();
      final cfrFlags = supportsFpsMode
          ? const <String>['-fps_mode', 'cfr']
          : const <String>['-vsync', 'cfr'];
      final preset =
          Platform.environment['BISTRE_DEMO_PRESET']?.trim().isNotEmpty == true
          ? Platform.environment['BISTRE_DEMO_PRESET']!.trim()
          : 'veryfast';
      final crf =
          Platform.environment['BISTRE_DEMO_CRF']?.trim().isNotEmpty == true
          ? Platform.environment['BISTRE_DEMO_CRF']!.trim()
          : '18';
      final args = <String>[
        '-hide_banner',
        '-y',
        '-f',
        'rawvideo',
        '-pix_fmt',
        'rgba',
        '-s',
        '${_width}x$_height',
        '-r',
        '60',
        '-i',
        'pipe:0',
        '-c:v',
        'libx264',
        '-profile:v',
        'high',
        '-level:v',
        '4.2',
        '-pix_fmt',
        'yuv420p',
        '-vf',
        'scale=in_range=full:out_color_matrix=bt709:out_range=full,setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709:range=full',
        '-colorspace',
        'bt709',
        '-color_primaries',
        'bt709',
        '-color_trc',
        'bt709',
        '-color_range',
        'pc',
        ...cfrFlags,
        '-r',
        '60',
        '-preset',
        preset,
        '-crf',
        crf,
        '-g',
        '120',
        '-bf',
        '2',
        '-maxrate',
        '10M',
        '-bufsize',
        '20M',
        '-movflags',
        '+faststart',
        mp4Path,
      ];
      final proc = await Process.start('ffmpeg', args);
      _ffmpeg = proc;
      _stderrDone = proc.stderr
          .transform(utf8.decoder)
          .forEach(_ffmpegStderr.write);
      _stdoutDone = proc.stdout.drain<void>();
      _stdinDone = proc.stdin.done.catchError((Object err) {
        _pipeWriteError ??= err;
      });
    });
  }

  bool _hasActiveVisuals() =>
      SchedulerBinding.instance.hasScheduledFrame ||
      SchedulerBinding.instance.transientCallbackCount > 0 ||
      (pointer?.hasActiveEffects ?? false) ||
      (caption?.isAnimating ?? false) ||
      (stageCue?.isAnimating ?? false);

  Future<void> animate(int frames) async {
    for (var i = 0; i < frames; i++) {
      await captureFrame();
    }
  }

  /// Holds for [frames] exact 60 fps ticks. Automatically captures fresh live
  /// frames whenever ANY Flutter ticker, spring, hover, ripple, caption, or
  /// stage cue is animating so mid-flight motion never freezes or teleports,
  /// and reuses the settled RGBA frame while the viewport is truly idle.
  Future<void> hold(int frames) async {
    if (frames <= 0) return;
    Uint8List? cachedRgba;
    for (var i = 0; i < frames; i++) {
      final activeBefore = _hasActiveVisuals();
      pointer?.advanceFrame();
      caption?.advanceFrame();
      stageCue?.advanceFrame();
      final activePrePump = activeBefore || _hasActiveVisuals();
      await tester.pump(kDemoFrameStep);
      final activeAfter = _hasActiveVisuals();
      final needsRefresh = activePrePump || activeAfter || cachedRgba == null;
      if (needsRefresh) {
        cachedRgba = await _captureCurrentFrameAfterPump();
      } else {
        frameCount++;
        if (writeDisk) {
          await tester.runAsync(() => _pipeRgbaFrame(cachedRgba!));
        }
      }
    }
  }

  Future<void> captureFrame() async {
    await _captureUniqueFrame();
  }

  Future<Uint8List?> _captureUniqueFrame() async {
    pointer?.advanceFrame();
    caption?.advanceFrame();
    stageCue?.advanceFrame();
    await tester.pump(kDemoFrameStep);
    return _captureCurrentFrameAfterPump();
  }

  Future<Uint8List?> _captureCurrentFrameAfterPump() async {
    final idx = frameCount++;
    if (!writeDisk) return null;

    Uint8List? rgbaBytes;
    await tester.runAsync(() async {
      final ro =
          boundaryKey.currentContext!.findRenderObject()!
              as RenderRepaintBoundary;
      final img = await ro.toImage(pixelRatio: devicePixelRatio);
      try {
        final rawData = await img.toByteData();
        if (rawData == null) {
          throw StateError(
            'FAIL-CLOSED: rawRgba capture returned null at frame $idx',
          );
        }
        final bytes = rawData.buffer.asUint8List(
          rawData.offsetInBytes,
          rawData.lengthInBytes,
        );
        final expectedLen = _width * _height * 4;
        if (bytes.length != expectedLen) {
          throw StateError(
            'FAIL-CLOSED: RGBA byte length ${bytes.length} != $expectedLen (${_width}x$_height) at frame $idx',
          );
        }

        final frameAudit = _computeRgbaFrameAudit(bytes);
        final stddev = frameAudit.maxStddev;
        if (stddev < _minFrameStddev) _minFrameStddev = stddev;
        if (stddev < _kBlankStddevThreshold) {
          throw StateError(
            'FAIL-CLOSED: detected blank source frame $idx (maxRgbStddev=${stddev.toStringAsFixed(2)} < $_kBlankStddevThreshold)',
          );
        }
        await _auditRawUiBounds(
          idx,
          fullFrameNearBlack: frameAudit.nearBlackFraction,
          fullFrameMeanLuma: frameAudit.meanLuma,
        );

        if (idx == 0) {
          _firstRgba = bytes;
          await _writeAuditPngFromImage(img, '${outDir.path}/frame_first.png');
        } else if (_captureMidNext) {
          _captureMidNext = false;
          _midFrameIndex = idx;
          await _writeAuditPngFromImage(img, '${outDir.path}/frame_mid.png');
        }
        _lastRgba = bytes;
        uniqueFrameCount++;
        rgbaBytes = bytes;
        await _pipeRgbaFrame(bytes);
      } finally {
        img.dispose();
      }
    });
    return rgbaBytes;
  }

  Future<void> _pipeRgbaFrame(Uint8List rgba) async {
    final proc = _ffmpeg;
    if (proc == null) {
      throw StateError(
        'DemoRecorder.start() must be called before capturing frames',
      );
    }
    try {
      proc.stdin.add(rgba);
      _bufferedPipeFrames++;
      if (_bufferedPipeFrames >= 4) {
        _bufferedPipeFrames = 0;
        await proc.stdin.flush();
      }
      if (_pipeWriteError != null) {
        await _failWithFfmpegExit(proc, _pipeWriteError!);
      }
    } on Object catch (err) {
      _pipeWriteError ??= err;
      await _failWithFfmpegExit(proc, err);
    }
  }

  Future<Never> _failWithFfmpegExit(Process proc, Object pipeErr) async {
    _ffmpeg = null;
    final code = await proc.exitCode;
    await _stderrDone;
    await _stdoutDone;
    await _stdinDone;
    throw StateError(
      'ffmpeg raw-RGBA pipe failed (exit $code, pipeError=$pipeErr): ${_ffmpegStderr.toString().trim()}',
    );
  }

  Future<void> finish() async {
    finishCaptionSpan();
    if (!writeDisk) return;

    await tester.runAsync(() async {
      final ro =
          boundaryKey.currentContext!.findRenderObject()!
              as RenderRepaintBoundary;
      final lastImg = await ro.toImage(pixelRatio: devicePixelRatio);
      try {
        await _writeAuditPngFromImage(lastImg, '${outDir.path}/frame_last.png');
      } finally {
        lastImg.dispose();
      }

      final proc = _ffmpeg;
      _ffmpeg = null;
      if (proc != null) {
        try {
          await proc.stdin.flush();
        } on Object catch (err) {
          _pipeWriteError ??= err;
        }
        try {
          await proc.stdin.close();
        } on Object catch (err) {
          _pipeWriteError ??= err;
        }
        final exitCode = await proc.exitCode;
        await _stderrDone;
        await _stdoutDone;
        await _stdinDone;
        if (exitCode != 0 || _pipeWriteError != null) {
          throw StateError(
            'ffmpeg raw-RGBA encode failed (exit $exitCode, pipeError=$_pipeWriteError): ${_ffmpegStderr.toString().trim()}',
          );
        }
      }

      final first = _firstRgba;
      final last = _lastRgba;
      if (first == null || last == null) {
        throw StateError(
          'FAIL-CLOSED: no frames were captured for $presetName',
        );
      }
      final loopDiff = _computeRgbaMeanAbsDiff(first, last);
      if (loopDiff >= _kMaxLoopWrapDiffMean) {
        throw StateError(
          'FAIL-CLOSED: source loop_wrap_diff_mean=${loopDiff.toStringAsFixed(4)} >= $_kMaxLoopWrapDiffMean',
        );
      }
      _verifyRawUiLumaContinuity();

      final payload = <String, Object?>{
        'preset': presetName,
        'total_frames': frameCount,
        'unique_frames': uniqueFrameCount,
        'width': _width,
        'height': _height,
        'mp4_file': mp4OutputName,
        'first_frame_png': 'frame_first.png',
        if (_midFrameIndex != null) 'mid_frame_png': 'frame_mid.png',
        if (_midFrameIndex != null) 'mid_frame_index': _midFrameIndex,
        'last_frame_png': 'frame_last.png',
        'loop_wrap_diff_mean': loopDiff,
        'min_frame_rgb_stddev': _minFrameStddev.isFinite
            ? _minFrameStddev
            : 0.0,
        'max_ui_near_black_fraction': _maxUiNearBlackFraction,
        'min_ui_luma': _minUiLuma.isFinite ? _minUiLuma : 0.0,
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
      File(
        '${outDir.path}/captions.json',
      ).writeAsStringSync(const JsonEncoder.withIndent('  ').convert(payload));
    });
  }

  Future<void> abortIfRunning() async {
    final proc = _ffmpeg;
    _ffmpeg = null;
    if (proc == null) return;
    await tester.runAsync(() async {
      proc.kill();
      await proc.exitCode;
    });
  }

  Future<void> _auditRawUiBounds(
    int idx, {
    required double fullFrameNearBlack,
    required double fullFrameMeanLuma,
  }) async {
    var nearBlackFraction = fullFrameNearBlack;
    var meanLuma = fullFrameMeanLuma;
    if (nearBlackFraction > _kMaxUiNearBlackFraction) {
      final ctx = uiBoundaryKey.currentContext;
      if (ctx != null) {
        final ro = ctx.findRenderObject()! as RenderRepaintBoundary;
        final img = await ro.toImage(pixelRatio: 0.25);
        try {
          final raw = await img.toByteData();
          if (raw != null) {
            final bytes = raw.buffer.asUint8List(
              raw.offsetInBytes,
              raw.lengthInBytes,
            );
            final stats = _computeRgbaFlashStats(bytes);
            nearBlackFraction = stats.nearBlackFraction;
            meanLuma = stats.meanLuma;
          }
        } finally {
          img.dispose();
        }
      }
    }
    if (nearBlackFraction > _maxUiNearBlackFraction) {
      _maxUiNearBlackFraction = nearBlackFraction;
    }
    if (meanLuma < _minUiLuma) _minUiLuma = meanLuma;
    if (nearBlackFraction > _kMaxUiNearBlackFraction) {
      throw StateError(
        'FAIL-CLOSED: raw UI black-pixel spike at frame $idx '
        '(nearBlack=${nearBlackFraction.toStringAsFixed(4)} > $_kMaxUiNearBlackFraction)',
      );
    }
    _uiLumaTrace.add((
      frame: idx,
      luma: meanLuma,
      themeId: resolveThemeId?.call() ?? '',
    ));
  }

  void _verifyRawUiLumaContinuity() {
    final n = _uiLumaTrace.length;
    for (var i = 1; i + 1 < n; i++) {
      final before = _uiLumaTrace[i - 1];
      final cur = _uiLumaTrace[i];
      if (cur.themeId != before.themeId) continue;
      if (cur.luma >= before.luma - _kMinUiLumaDipDelta) continue;
      var minSample = cur;
      final maxEnd = math.min(n - 1, i + _kMaxUiFlashWindowFrames);
      for (var j = i + 1; j <= maxEnd; j++) {
        final after = _uiLumaTrace[j];
        if (after.themeId != before.themeId) break;
        if (after.luma < minSample.luma) minSample = after;
        final floor = math.min(before.luma, after.luma);
        if (minSample.luma < floor * _kMinUiLumaDipRatio &&
            floor - minSample.luma >= _kMinUiLumaDipDelta) {
          throw StateError(
            'FAIL-CLOSED: raw UI luminance dip at frame ${minSample.frame} '
            '(luma=${minSample.luma.toStringAsFixed(1)} vs neighbors '
            '${before.luma.toStringAsFixed(1)}/${after.luma.toStringAsFixed(1)})',
          );
        }
      }
    }
  }

  static Future<void> _writeAuditPngFromImage(ui.Image img, String path) async {
    final data = await img.toByteData(format: ui.ImageByteFormat.png);
    if (data == null) {
      throw StateError('FAIL-CLOSED: failed to encode audit PNG $path');
    }
    File(path).writeAsBytesSync(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
    );
  }

  static Future<bool> _detectFpsModeSupport() async {
    final res = await Process.run('ffmpeg', const <String>[
      '-hide_banner',
      '-h',
      'long',
    ]);
    final out = '${res.stdout}\n${res.stderr}';
    return RegExp(r'(?:^|\s)-fps_mode(?:[:\s\[]|$)').hasMatch(out);
  }
}

/// Computes max RGB channel standard deviation, near-black fraction, and mean
/// luminance in a single 4x-strided pass over the already-captured RGBA buffer.
({double maxStddev, double nearBlackFraction, double meanLuma})
_computeRgbaFrameAudit(Uint8List rgba) {
  final pixelCount = rgba.length >> 2;
  if (pixelCount == 0) {
    return (maxStddev: 0.0, nearBlackFraction: 1.0, meanLuma: 0.0);
  }
  var samples = 0;
  var nearBlack = 0;
  var lumaSum = 0.0;
  var sumR = 0;
  var sumG = 0;
  var sumB = 0;
  var sumR2 = 0;
  var sumG2 = 0;
  var sumB2 = 0;
  for (var i = 0; i < rgba.length; i += 16) {
    final r = rgba[i];
    final g = rgba[i + 1];
    final b = rgba[i + 2];
    if (r < 16 && g < 16 && b < 16) nearBlack++;
    lumaSum += 0.2126 * r + 0.7152 * g + 0.0722 * b;
    sumR += r;
    sumG += g;
    sumB += b;
    sumR2 += r * r;
    sumG2 += g * g;
    sumB2 += b * b;
    samples++;
  }
  double channelStd(int sum, int sumSq) {
    final mean = sum / samples;
    final variance = (sumSq / samples) - (mean * mean);
    return variance <= 0.0 ? 0.0 : math.sqrt(variance);
  }

  final stdR = channelStd(sumR, sumR2);
  final stdG = channelStd(sumG, sumG2);
  final stdB = channelStd(sumB, sumB2);
  return (
    maxStddev: math.max(stdR, math.max(stdG, stdB)),
    nearBlackFraction: nearBlack / samples,
    meanLuma: lumaSum / samples,
  );
}

({double nearBlackFraction, double meanLuma}) _computeRgbaFlashStats(
  Uint8List rgba,
) {
  final pixelCount = rgba.length >> 2;
  if (pixelCount == 0) return (nearBlackFraction: 1.0, meanLuma: 0.0);
  var nearBlack = 0;
  var lumaSum = 0.0;
  for (var i = 0; i < rgba.length; i += 4) {
    final r = rgba[i], g = rgba[i + 1], b = rgba[i + 2];
    if (r < 16 && g < 16 && b < 16) nearBlack++;
    lumaSum += 0.2126 * r + 0.7152 * g + 0.0722 * b;
  }
  return (
    nearBlackFraction: nearBlack / pixelCount,
    meanLuma: lumaSum / pixelCount,
  );
}

/// Computes exact mean per-channel RGB absolute difference between two RGBA buffers.
double _computeRgbaMeanAbsDiff(Uint8List a, Uint8List b) {
  if (a.length != b.length || a.isEmpty) return 255.0;
  var diffSum = 0;
  final pixelCount = a.length >> 2;
  for (var i = 0; i < a.length; i += 4) {
    diffSum += (a[i] - b[i]).abs();
    diffSum += (a[i + 1] - b[i + 1]).abs();
    diffSum += (a[i + 2] - b[i + 2]).abs();
  }
  return diffSum / (pixelCount * 3);
}
