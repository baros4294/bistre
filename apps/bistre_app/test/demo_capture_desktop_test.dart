/// Deterministic 60 fps flagship Desktop showcase capture (`1920x1080`, `1.5` DPR).
///
/// Opens directly on the rich active Bistre Atelier workspace (never a blank
/// screen), glides through floating-sheet edge coupling, 1-row Inline Branch
/// Compare, golden Math / Booktabs Table / Mermaid artifacts, searchable Model
/// Picker & Context Breakdown, live streaming + filigree Tool Approval diff,
/// acoustic Live Voice pill, Studio Workbench, filigree Command Palette,
/// floating Provider cards + antique-brass switches, and Light <-> Dark live
/// switching before looping seamlessly back to Frame 0.
library;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'demo_capture_harness.dart';
import 'support/demo_caption_overlay.dart';
import 'support/demo_pointer_overlay.dart';
import 'support/demo_stage_cue_overlay.dart';
import 'support/fake_context.dart' show kTestChatModel, kTestProModel;
import 'support/gallery_harness.dart';

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await loadBundledFonts();
  });

  testWidgets(
    'demo: deterministic 60 fps end-to-end Bistre showcase',
    (tester) => runDemoShowcaseTest(
      tester,
      physicalSize: kDesktopPhysicalSize,
      devicePixelRatio: kDesktopDevicePixelRatio,
      initialPointerPosition: const Offset(760, 420),
      presetName: 'desktop',
      mp4OutputName: 'bistre-demo-60fps.mp4',
      isMobile: false,
      expectedCaptions: kDesktopDemoCaptions,
      record: _recordDesktopShowcase,
    ),
  );
}

Future<void> _recordDesktopShowcase(
  WidgetTester tester,
  FolioController ctrl,
  GalleryGateway gw,
  BistreLocalizationController l10n,
  DemoRecorder rec,
  DemoPointerController ptr,
  DemoCaptionController cap,
  DemoStageCueController cue,
) async {
  // Snapshot exact flagship starting state (`t-1` Refactor SQLite WAL actor).
  await ctrl.threadController.selectThread('t-1');
  await tester.pump(const Duration(seconds: 2));
  await tester.pumpAndSettle();
  final initialThreads = List<EngineThread>.of(gw.threads);
  final initialNodes = List<EngineNode>.of(gw.nodes);
  final initialAssistantId = ctrl.activeAssistant?.id ?? 'default_assistant';
  final initialSidebarOpen = ctrl.sidebarOpenNotifier.value;

  // Beat 1: Flagship active Atelier workspace + tactile Ctrl+B keycap HUD
  // + archival paper-unfurl of the Thought disclosure drawer.
  await rec.hold(kCleanLaunchHoldFrames);
  await showCaptionCue(rec, cap, kDesktopDemoCaptions, 'workspace');
  await rec.hold(kWelcomeOrientationHoldFrames);

  Future<void> sendCtrlB() async {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyB);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyB);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  }

  await triggerDemoShortcut(
    tester,
    rec,
    cue,
    keyLabels: const <String>['Ctrl', 'B'],
    actionLabel: 'Hide sidebar',
    dispatch: sendCtrlB,
    postFrames: 34,
    keepVisible: true,
  );
  await rec.hold(24);
  await triggerDemoShortcut(
    tester,
    rec,
    cue,
    keyLabels: const <String>['Ctrl', 'B'],
    actionLabel: 'Restore sidebar',
    dispatch: sendCtrlB,
  );

  final thoughtChip = find.textContaining('Thought');
  if (thoughtChip.evaluate().isNotEmpty) {
    await spotlightWidget(
      tester,
      rec,
      cue,
      thoughtChip.first,
      label: 'Reasoning Trace Drawer',
      dwellFrames: 34,
    );
    await glideAndTap(tester, rec, ptr, thoughtChip.first, fadeIn: true);
    await clearSpotlight(rec, cue);
    await rec.hold(54);
    await glideAndTap(tester, rec, ptr, thoughtChip.first);
    await rec.hold(26);
  }

  // Beat 2: Single-row Inline Branch Compare & framed diff code plate.
  await showCaptionCue(rec, cap, kDesktopDemoCaptions, 'branch_compare');
  await recordBranchCompareBeat(
    tester,
    ctrl,
    l10n,
    rec,
    ptr,
    isMobile: false,
    stageCue: cue,
  );

  // Beat 3: Rich inline technical artifacts (golden Math, Booktabs Table, Mermaid).
  await glideAndTap(
    tester,
    rec,
    ptr,
    find.text('Architecture & Benchmark Report'),
    fadeIn: true,
  );
  await showCaptionCue(rec, cap, kDesktopDemoCaptions, 'rich_artifacts');
  await scrollFeedSmoothly(tester, rec, targetFraction: 0.0, steps: 4);
  await rec.hold(kSimpleDwellFrames);
  await scrollFeedSmoothly(tester, rec, targetFraction: 1.0, steps: 78);
  rec.captureMidKeyframeNext();
  await rec.hold(kScreenDwellFrames);

  // Beat 4: Searchable Model Picker & Context Gauge Breakdown.
  await showCaptionCue(rec, cap, kDesktopDemoCaptions, 'model_picker');
  final modelSwitcher = find.byKey(const Key('composer_model_switcher'));
  if (modelSwitcher.evaluate().isNotEmpty) {
    await spotlightWidget(
      tester,
      rec,
      cue,
      modelSwitcher,
      label: 'Model & Effort Switcher',
      dwellFrames: 28,
    );
    await glideAndTap(tester, rec, ptr, modelSwitcher);
    await clearSpotlight(rec, cue);
    await rec.hold(72);
    final proModelRow = find.text(kTestProModel);
    if (proModelRow.evaluate().isNotEmpty) {
      await glideAndTap(tester, rec, ptr, proModelRow);
      await rec.hold(42);
    }
  }
  final contextRing = find.byType(ContextGaugeRing);
  if (contextRing.evaluate().isNotEmpty) {
    await spotlightWidget(
      tester,
      rec,
      cue,
      contextRing.first,
      label: 'Live Context Budget Ring',
      dwellFrames: 28,
    );
    await glideAndTap(tester, rec, ptr, contextRing.first);
    await clearSpotlight(rec, cue);
    await rec.hold(76);
    await triggerDemoShortcut(
      tester,
      rec,
      cue,
      keyLabels: const <String>['Esc'],
      actionLabel: 'Close breakdown',
      dispatch: () => tester.sendKeyEvent(LogicalKeyboardKey.escape),
      postFrames: 20,
    );
  }

  // Beat 5: Live streaming reply + filigree split-diff Tool Approval card.
  await showCaptionCue(rec, cap, kDesktopDemoCaptions, 'live_stream');
  await glideAndTap(
    tester,
    rec,
    ptr,
    find.text('Refactor SQLite WAL actor').first,
  );
  final composerField = find.descendant(
    of: find.byType(FolioComposer),
    matching: find.byType(EditableText),
  );
  await glideAndTap(
    tester,
    rec,
    ptr,
    composerField,
    hoverVariant: DemoPointerVariant.ibeam,
  );
  await typeGradually(tester, rec, composerField, kDemoPrompt);
  await rec.hold(28);
  final sendBtn = find.bySemanticsLabel(l10n.t(L10nKey.shellComposerSend));
  if (sendBtn.evaluate().isNotEmpty) {
    await glideAndTap(tester, rec, ptr, sendBtn);
  }
  await rec.animate(12);
  final liveUserNodeId = gw.nodesOf('t-1').lastOrNull?.id;
  await recordLiveStreamingBeat(
    tester,
    gw,
    rec,
    threadId: 't-1',
    parentUserId: liveUserNodeId,
    desktopPointer: ptr,
    stageCue: cue,
  );

  // Beat 6: Pillowy beveled Live Voice pill with circular bronze stop button.
  await ctrl.providerCatalogController.setActiveProviderAndModel(
    'openai',
    kTestChatModel,
    forOpenChat: true,
  );
  await tester.pump(const Duration(seconds: 5));
  await tester.pumpAndSettle();
  await showCaptionCue(rec, cap, kDesktopDemoCaptions, 'live_voice');
  await recordLiveVoiceBeat(
    tester,
    ctrl,
    gw,
    l10n,
    rec,
    ptr,
    isMobile: false,
    stageCue: cue,
  );

  // Beat 7: Studio Workbench (lifted Run cards, Prompt, Files).
  await ctrl.threadBranchController.refreshTodos();
  await ctrl.libraryController.ensureLibraryLoaded();
  await rec.animate(8);
  await showCaptionCue(rec, cap, kDesktopDemoCaptions, 'studio');
  final studioBtn = find.byKey(
    const ValueKey<String>('chat_header_studio_btn'),
  );
  if (studioBtn.evaluate().isNotEmpty) {
    await spotlightWidget(
      tester,
      rec,
      cue,
      studioBtn,
      label: 'Studio Workbench',
      dwellFrames: 24,
    );
    await glideAndTap(tester, rec, ptr, studioBtn);
    await clearSpotlight(rec, cue);
  } else {
    ctrl.settingsController.openStudioPane();
    await rec.animate(18);
  }
  await rec.hold(kSimpleDwellFrames);
  final filesTab = find.text(l10n.t(L10nKey.studioTabFiles));
  if (filesTab.evaluate().isNotEmpty) {
    await glideAndTap(tester, rec, ptr, filesTab);
    await rec.hold(72);
  }
  if (studioBtn.evaluate().isNotEmpty) {
    await glideAndTap(tester, rec, ptr, studioBtn);
  } else {
    ctrl.settingsController.toggleWorkbench();
    await rec.animate(16);
  }

  // Beat 8: Double-line filigree Command Palette with 3D Ctrl+K keycap HUD -> Settings.
  await showCaptionCue(rec, cap, kDesktopDemoCaptions, 'command_menu');
  await triggerDemoShortcut(
    tester,
    rec,
    cue,
    keyLabels: const <String>['Ctrl', 'K'],
    actionLabel: 'Command palette',
    dispatch: () async {
      ctrl.settingsController.toggleCommandPalette();
    },
    postFrames: 28,
  );
  await rec.hold(kSimpleDwellFrames);
  final paletteSettings = find.text(l10n.t(L10nKey.shortcutSettings));
  if (paletteSettings.evaluate().isNotEmpty) {
    await glideAndTap(tester, rec, ptr, paletteSettings);
  } else {
    ctrl.settingsController.closeCommandPalette();
    ctrl.settingsController.openSettings(SettingsTab.providers);
    await rec.animate(18);
  }

  // Beat 9: Providers floating cards + Agent antique-brass mechanical switches.
  await showCaptionCue(rec, cap, kDesktopDemoCaptions, 'settings_providers');
  final providersTab = find.text(l10n.t(L10nKey.settingsTabProviders));
  if (providersTab.evaluate().isNotEmpty) {
    await glideAndTap(tester, rec, ptr, providersTab);
  } else {
    ctrl.settingsController.openSettings(SettingsTab.providers);
    await rec.animate(16);
  }
  await rec.hold(84);

  final agentTab = find.text(l10n.t(L10nKey.settingsTabAgent));
  if (agentTab.evaluate().isNotEmpty) {
    await glideAndTap(tester, rec, ptr, agentTab);
    await rec.hold(52);
    final brassSwitch = find.byType(BistreSwitch);
    if (brassSwitch.evaluate().isNotEmpty) {
      await spotlightWidget(
        tester,
        rec,
        cue,
        brassSwitch.first,
        label: 'Antique Brass Mechanical Switch',
        dwellFrames: 34,
      );
      await glideAndTap(tester, rec, ptr, brassSwitch.first);
      await clearSpotlight(rec, cue);
      await rec.hold(56);
    }
  }

  // Beat 10: Appearance Settings: 3-option System | Light | Dark live transition.
  await showCaptionCue(rec, cap, kDesktopDemoCaptions, 'settings_appearance');
  final appearanceTab = find.text(l10n.t(L10nKey.settingsTabAppearance));
  if (appearanceTab.evaluate().isNotEmpty) {
    await glideAndTap(tester, rec, ptr, appearanceTab);
  } else {
    ctrl.settingsController.openSettings(SettingsTab.appearance);
    await rec.animate(16);
  }
  await rec.hold(62);

  final darkSegment = find.text(l10n.t(L10nKey.shellThemeNight));
  if (darkSegment.evaluate().isNotEmpty) {
    await spotlightWidget(
      tester,
      rec,
      cue,
      darkSegment.first,
      label: 'Live Twilight Theme Morph',
      dwellFrames: 30,
    );
    await glideAndTap(
      tester,
      rec,
      ptr,
      darkSegment.first,
      action: () => switchThemeCleanly(tester, ctrl, 'night', rec: rec),
    );
    await clearSpotlight(rec, cue);
  } else {
    await switchThemeCleanly(tester, ctrl, 'night', rec: rec);
  }
  await rec.hold(72);

  // Beat 11: Dark Bistre candlelit workspace -> seamless loop back to Frame 0.
  final backToChat = find.text(l10n.t(L10nKey.settingsBackToChat));
  if (backToChat.evaluate().isNotEmpty) {
    await glideAndTap(tester, rec, ptr, backToChat);
  } else {
    ctrl.settingsController.closeSettings();
    await rec.animate(18);
  }
  await fadeOutPointer(rec, ptr, steps: 8);
  await showCaptionCue(rec, cap, kDesktopDemoCaptions, 'dark_chat');
  await rec.hold(kScreenDwellFrames);

  await clearSpotlight(rec, cue);
  await hideCaption(rec, cap);
  await restoreFlagshipWorkspaceState(
    tester,
    ctrl,
    gw,
    initialThreads: initialThreads,
    initialNodes: initialNodes,
    initialAssistantId: initialAssistantId,
    sidebarOpen: initialSidebarOpen,
  );
  await rec.hold(kFinalHeroHoldFrames);
}
