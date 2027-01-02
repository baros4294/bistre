/// Deterministic 60 fps flagship Mobile showcase capture (`1080x2340`, `3.0` DPR).
///
/// Opens directly on the rich active Bistre mobile conversation (never a blank
/// screen), showcases the sculpted Mobile Tools bottom sheet (walnut `Act | Plan`
/// track + circular brass gear medallion + antique-brass mechanical switch),
/// stacked-folio Pocket Hub, thumb-scrolled Math/Table/Mermaid artifacts, inline
/// Branch Compare, live streaming + filigree Tool Approval, acoustic Live Voice
/// pill, and Light <-> Dark live theme switching before looping seamlessly to Frame 0.
@Tags(<String>['demo'])
library;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/features/chat/composer/composer_add_control.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'demo_capture_harness.dart';
import 'support/demo_caption_overlay.dart';
import 'support/demo_pointer_overlay.dart';
import 'support/demo_stage_cue_overlay.dart';
import 'support/fake_context.dart' show kTestChatModel;
import 'support/gallery_harness.dart';

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await loadBundledFonts();
  });

  testWidgets(
    'demo: deterministic 60 fps mobile Bistre showcase',
    (tester) => runDemoShowcaseTest(
      tester,
      physicalSize: kMobilePhysicalSize,
      devicePixelRatio: kMobileDevicePixelRatio,
      initialPointerPosition: const Offset(180, 560),
      presetName: 'mobile',
      mp4OutputName: 'bistre-demo-mobile-60fps.mp4',
      isMobile: true,
      expectedCaptions: kMobileDemoCaptions,
      record: _recordMobileShowcase,
    ),
  );
}

Future<void> _recordMobileShowcase(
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

  // Beat 1: Flagship portrait Atelier conversation (hero PNG + clean opening).
  await rec.hold(kCleanLaunchHoldFrames);
  await showCaptionCue(rec, cap, kMobileDemoCaptions, 'workspace');
  await rec.hold(kWelcomeOrientationHoldFrames);

  // Beat 2: Mobile Tools bottom sheet (walnut Act|Plan track + brass gear + brass switch).
  await showCaptionCue(rec, cap, kMobileDemoCaptions, 'mobile_tools');
  final trayToggle = find.byKey(const Key('composer_phone_tray_toggle'));
  if (trayToggle.evaluate().isNotEmpty) {
    await touchTap(tester, rec, ptr, trayToggle.first, fadeIn: true);
  }
  final addCtrl = find.byType(ComposerAddControl);
  if (addCtrl.evaluate().isNotEmpty) {
    await touchTap(tester, rec, ptr, addCtrl.first, fadeIn: true);
    await rec.animate(14);
    final toolsEntry = find.byKey(const Key('composer_add_tools'));
    if (toolsEntry.evaluate().isNotEmpty) {
      await touchTap(tester, rec, ptr, toolsEntry.first);
      await rec.hold(62);
      final planSeg = find.text(l10n.t(L10nKey.modePlan));
      if (planSeg.evaluate().isNotEmpty) {
        await spotlightWidget(
          tester,
          rec,
          cue,
          planSeg.first,
          label: 'Walnut Act / Plan Track',
          dwellFrames: 30,
        );
        await touchTap(tester, rec, ptr, planSeg.first);
        await clearSpotlight(rec, cue);
        await rec.hold(46);
      }
      final webSwitch = find.byType(BistreSwitch);
      if (webSwitch.evaluate().isNotEmpty) {
        await spotlightWidget(
          tester,
          rec,
          cue,
          webSwitch.first,
          label: 'Antique Brass Switch',
          dwellFrames: 28,
        );
        await touchTap(tester, rec, ptr, webSwitch.first);
        await clearSpotlight(rec, cue);
        await rec.hold(52);
      }
      // Dismiss bottom sheet cleanly by tapping scrim at top.
      await tester.tapAt(const Offset(180, 120));
      await rec.animate(20);
    }
  }
  if (trayToggle.evaluate().isNotEmpty) {
    await tester.tap(trayToggle.first);
    await rec.animate(14);
  }

  // Beat 3: Pocket Hub + Assistant Directory.
  final sidebarToggle = find.bySemanticsLabel(l10n.t(L10nKey.sidebarToggle));
  await touchTap(tester, rec, ptr, sidebarToggle, fadeIn: true);
  await showCaptionCue(rec, cap, kMobileDemoCaptions, 'mobile_hub');
  await rec.hold(72);

  final assistantsNav = find.byKey(
    const ValueKey<String>('mobile_nav_assistants'),
  );
  if (assistantsNav.evaluate().isNotEmpty) {
    await touchTap(tester, rec, ptr, assistantsNav);
    await rec.hold(68);
    final chatsNav = find.byKey(const ValueKey<String>('mobile_nav_chats'));
    if (chatsNav.evaluate().isNotEmpty) {
      await touchTap(tester, rec, ptr, chatsNav);
      await rec.hold(48);
    }
  }

  // Beat 4: Touch-scrolled Math plaque, Booktabs Table, and Mermaid flowchart.
  await touchTap(
    tester,
    rec,
    ptr,
    find.text('Architecture & Benchmark Report'),
  );
  await tester.pumpAndSettle();
  await scrollFeedSmoothly(tester, rec, targetFraction: 0.0, steps: 4);
  await showCaptionCue(rec, cap, kMobileDemoCaptions, 'rich_artifacts');
  await rec.hold(68);
  await scrollFeedWithTouch(
    tester,
    rec,
    ptr,
    targetFraction: 1.0,
    steps: 68,
    startPoint: const Offset(205, 540),
    endPoint: const Offset(190, 220),
  );
  rec.captureMidKeyframeNext();
  await rec.hold(kScreenDwellFrames);

  // Beat 5: Mobile Inline Branch Compare.
  await touchTap(tester, rec, ptr, sidebarToggle, fadeIn: true);
  await touchTap(
    tester,
    rec,
    ptr,
    find.text('Refactor SQLite WAL actor').first,
  );
  await tester.pumpAndSettle();
  await showCaptionCue(rec, cap, kMobileDemoCaptions, 'branch_compare');
  await recordBranchCompareBeat(
    tester,
    ctrl,
    l10n,
    rec,
    ptr,
    isMobile: true,
    stageCue: cue,
  );

  // Beat 6: Mobile live streaming + filigree Tool Approval card.
  await showCaptionCue(rec, cap, kMobileDemoCaptions, 'live_stream');
  final composerField = find.descendant(
    of: find.byType(FolioComposer),
    matching: find.byType(EditableText),
  );
  await touchTap(tester, rec, ptr, composerField, fadeIn: true);
  await typeGradually(tester, rec, composerField, kDemoPrompt);
  await rec.hold(26);
  final sendBtn = find.bySemanticsLabel(l10n.t(L10nKey.shellComposerSend));
  if (sendBtn.evaluate().isNotEmpty) {
    await touchTap(tester, rec, ptr, sendBtn);
  }
  await rec.animate(12);
  final liveUserNodeId = gw.nodesOf('t-1').lastOrNull?.id;
  await recordLiveStreamingBeat(
    tester,
    gw,
    rec,
    threadId: 't-1',
    parentUserId: liveUserNodeId,
    mobileTouch: ptr,
    stageCue: cue,
  );

  // Beat 7: Mobile acoustic Live Voice pill.
  await ctrl.providerCatalogController.selectActiveProviderModel(
    'openai',
    kTestChatModel,
    forOpenChat: true,
  );
  await tester.pump(const Duration(seconds: 5));
  await tester.pumpAndSettle();
  await showCaptionCue(rec, cap, kMobileDemoCaptions, 'live_voice');
  await recordLiveVoiceBeat(
    tester,
    ctrl,
    gw,
    l10n,
    rec,
    ptr,
    isMobile: true,
    stageCue: cue,
  );

  // Beat 8: Mobile Settings -> Appearance -> live Light -> Dark switch.
  await touchTap(tester, rec, ptr, sidebarToggle, fadeIn: true);
  final settingsNav = find.byKey(const ValueKey<String>('mobile_nav_settings'));
  if (settingsNav.evaluate().isNotEmpty) {
    await touchTap(tester, rec, ptr, settingsNav);
    await rec.hold(52);
    final appearanceCard = find.text(l10n.t(L10nKey.settingsTabAppearance));
    if (appearanceCard.evaluate().isNotEmpty) {
      await showCaptionCue(
        rec,
        cap,
        kMobileDemoCaptions,
        'settings_appearance',
      );
      await touchTap(tester, rec, ptr, appearanceCard);
      await rec.hold(56);
    }
  } else {
    await showCaptionCue(rec, cap, kMobileDemoCaptions, 'settings_appearance');
    ctrl.settingsController.openSettings(SettingsTab.appearance);
    await rec.animate(16);
    await rec.hold(56);
  }

  final darkSegment = find.text(l10n.t(L10nKey.shellThemeNight));
  if (darkSegment.evaluate().isNotEmpty) {
    await spotlightWidget(
      tester,
      rec,
      cue,
      darkSegment.first,
      label: 'Live Twilight Theme',
      dwellFrames: 28,
    );
    await touchTap(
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
  await rec.hold(68);

  final backToSettings = find.text(l10n.t(L10nKey.settingsTitle));
  if (backToSettings.evaluate().isNotEmpty) {
    await touchTap(tester, rec, ptr, backToSettings);
    await rec.hold(32);
  }
  final backToChat = find.text(l10n.t(L10nKey.settingsBackToChat));
  if (backToChat.evaluate().isNotEmpty) {
    await touchTap(tester, rec, ptr, backToChat);
  } else {
    ctrl.settingsController.closeSettings();
    await rec.animate(16);
  }

  // Beat 9: Dark Bistre portrait chat -> seamless loop back to Frame 0.
  await fadeOutPointer(rec, ptr, steps: 8);
  await showCaptionCue(rec, cap, kMobileDemoCaptions, 'dark_chat');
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
    sidebarOpen: false,
  );
  await rec.hold(kFinalHeroHoldFrames);
}
