/// Deterministic 60 fps end-to-end Mobile showcase capture (`1080x2340`, `3.0` DPR).
///
/// Regenerate cleanly from the repository root with `just demo-mp4`, or run:
///   cd apps/bistre_app && BISTRE_CAPTURE_DEMO=1 flutter test --no-pub --timeout=none test/demo_capture_mobile_test.dart
///   python3 tools/assemble_demo_mp4.py --mobile --audit-only
library;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/shell/chrome/global_search_modal.dart';
import 'package:bistre_app/features/shell/chrome/inline_find_bar.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'demo_capture_harness.dart';
import 'support/demo_caption_overlay.dart';
import 'support/demo_pointer_overlay.dart';
import 'support/fake_context.dart' show kTestChatModel, kTestProModel;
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
) async {
  // Beat 1: Clean launch / Portrait Welcome in Light mode.
  await ctrl.threadController.createNewFolio();
  await tester.pumpAndSettle();
  final welcomeThreadId = ctrl.threadStore.activeThread!.id;
  final initialThreads = List<EngineThread>.of(gw.threads);
  await rec.hold(kCleanLaunchHoldFrames);

  await showCaptionCue(rec, cap, kMobileDemoCaptions, 'welcome');
  await rec.hold(kWelcomeOrientationHoldFrames);

  // Beat 2: Choose a model from the vertical searchable model picker.
  await showCaptionCue(rec, cap, kMobileDemoCaptions, 'model_picker');
  final modelSwitcher = find.byKey(const Key('composer_model_switcher'));
  if (modelSwitcher.evaluate().isNotEmpty) {
    await touchTap(tester, rec, ptr, modelSwitcher, fadeIn: true);
    await rec.hold(kSimpleDwellFrames);

    final proModelRow = find.text(kTestProModel);
    if (proModelRow.evaluate().isNotEmpty) {
      await touchTap(tester, rec, ptr, proModelRow);
      await rec.hold(42);
    }
  }

  // Beat 3: Compose and send a real prompt at ~55-65 WPM human typing speed.
  await showCaptionCue(rec, cap, kMobileDemoCaptions, 'compose_send');
  final composerField = find.descendant(
    of: find.byType(FolioComposer),
    matching: find.byType(EditableText),
  );
  await touchTap(tester, rec, ptr, composerField, fadeIn: true);
  await typeGradually(tester, rec, composerField, kDemoPrompt);
  await rec.hold(30);

  final sendBtn = find.bySemanticsLabel(l10n.t(L10nKey.shellComposerSend));
  if (sendBtn.evaluate().isNotEmpty) {
    await touchTap(tester, rec, ptr, sendBtn);
  }
  await rec.animate(10);

  // Beat 4: Fade touch indicator and watch live thinking, tools, and streamed reply.
  await fadeOutPointer(rec, ptr, steps: 6);
  await showCaptionCue(rec, cap, kMobileDemoCaptions, 'live_stream');
  final liveThreadId = ctrl.threadStore.activeThread?.id ?? welcomeThreadId;
  final liveUserNodeId = gw.nodesOf(liveThreadId).lastOrNull?.id;
  await recordLiveStreamingBeat(
    tester,
    gw,
    rec,
    threadId: liveThreadId,
    parentUserId: liveUserNodeId,
    mobileTouch: ptr,
  );

  // Beat 5: Mobile navigation drawer, Assistants directory, and rich technical notes.
  final sidebarToggle = find.bySemanticsLabel(l10n.t(L10nKey.sidebarToggle));
  await touchTap(tester, rec, ptr, sidebarToggle, fadeIn: true);
  await tester.pumpAndSettle();
  await showCaptionCue(rec, cap, kMobileDemoCaptions, 'drawer_assistants');
  await rec.hold(48);

  final assistantsTab = find.text(l10n.t(L10nKey.sidebarTabAssistant));
  if (assistantsTab.evaluate().isNotEmpty) {
    await touchTap(tester, rec, ptr, assistantsTab);
    await rec.hold(66);
    final chatsTab = find.text(l10n.t(L10nKey.sidebarTabChat));
    if (chatsTab.evaluate().isNotEmpty) {
      await touchTap(tester, rec, ptr, chatsTab);
      await rec.hold(42);
    }
  }

  await touchTap(
    tester,
    rec,
    ptr,
    find.text('Architecture & Benchmark Report'),
  );
  await tester.pumpAndSettle();
  await scrollFeedSmoothly(tester, rec, targetFraction: 0.0, steps: 2);
  await showCaptionCue(rec, cap, kMobileDemoCaptions, 'rich_artifacts');
  await rec.hold(kSimpleDwellFrames);
  await scrollFeedWithTouch(
    tester,
    rec,
    ptr,
    targetFraction: 1.0,
    steps: 54,
    startPoint: const Offset(205, 540),
    endPoint: const Offset(190, 230),
  );
  rec.captureMidKeyframeNext();
  await rec.hold(kScreenDwellFrames);

  // Beat 6: Mobile Inline Find bar -> Global Cross-Chat Search.
  final overflowBtn = find.byKey(
    const ValueKey<String>('chat_header_overflow'),
  );
  if (overflowBtn.evaluate().isNotEmpty) {
    await touchTap(tester, rec, ptr, overflowBtn, fadeIn: true);
    await tester.pumpAndSettle();
    final searchRow = find.text(l10n.t(L10nKey.shellHeaderSearchMessages));
    if (searchRow.evaluate().isNotEmpty) {
      await touchTap(tester, rec, ptr, searchRow);
      await tester.pumpAndSettle();
      await showCaptionCue(rec, cap, kMobileDemoCaptions, 'inline_find');
      final inlineFindField = find.descendant(
        of: find.byType(InlineFindBar),
        matching: find.byType(EditableText),
      );
      if (inlineFindField.evaluate().isNotEmpty) {
        await typeGradually(tester, rec, inlineFindField, 'WAL');
        await rec.hold(48);
      }
      final allChatsBtn = find.byKey(
        const ValueKey<String>('inline_find_all_chats'),
      );
      if (allChatsBtn.evaluate().isNotEmpty) {
        await touchTap(tester, rec, ptr, allChatsBtn);
        await tester.pumpAndSettle();
        final globalSearchField = find.descendant(
          of: find.byType(GlobalSearchModal),
          matching: find.byType(EditableText),
        );
        if (globalSearchField.evaluate().isNotEmpty) {
          final editable = tester.widget<EditableText>(globalSearchField.first);
          if (editable.controller.text.trim().isEmpty) {
            await tester.tap(globalSearchField.first);
            await tester.pump(kDemoFrameStep);
            await typeGradually(tester, rec, globalSearchField.first, 'WAL');
          }
        }
        await tester.pump(const Duration(milliseconds: 200));
        await tester.pumpAndSettle();
        await rec.animate(10);
        await showCaptionCue(rec, cap, kMobileDemoCaptions, 'global_search');
        await rec.hold(kSimpleDwellFrames);
        final searchHit = find.descendant(
          of: find.byType(GlobalSearchModal),
          matching: find.text('Refactor SQLite WAL actor'),
        );
        if (searchHit.evaluate().isNotEmpty) {
          await touchTap(tester, rec, ptr, searchHit.first);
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

  // Beat 7: Spatial DAG Branch Navigator & Inline Branch Comparison.
  await showCaptionCue(rec, cap, kMobileDemoCaptions, 'branch_compare');
  await recordBranchCompareBeat(tester, ctrl, l10n, rec, ptr, isMobile: true);

  // Beat 8: Local Offline Dictation with live waveform & inline partial span.
  await showCaptionCue(rec, cap, kMobileDemoCaptions, 'dictation');
  await recordLocalDictationBeat(tester, ctrl, l10n, rec, ptr, isMobile: true);

  // Beat 9: Live Voice acoustic waveform & transcript overlay.
  await ctrl.providerCatalogController.setActiveProviderAndModel(
    'openai',
    kTestChatModel,
    forOpenChat: true,
  );
  await tester.pump(const Duration(seconds: 5));
  await tester.pumpAndSettle();
  await showCaptionCue(rec, cap, kMobileDemoCaptions, 'live_voice');
  await recordLiveVoiceBeat(tester, ctrl, gw, l10n, rec, ptr, isMobile: true);

  // Beat 10: Mobile Studio Workbench (Work & Files).
  await ctrl.refreshTodos();
  await ctrl.libraryController.ensureLibraryLoaded();
  if (overflowBtn.evaluate().isNotEmpty) {
    await touchTap(tester, rec, ptr, overflowBtn, fadeIn: true);
    await tester.pumpAndSettle();
    final studioRow = find.text(l10n.t(L10nKey.studioTitle));
    if (studioRow.evaluate().isNotEmpty) {
      await touchTap(tester, rec, ptr, studioRow);
      await rec.animate(10);
    } else {
      ctrl.openStudioPane();
      await rec.animate(10);
    }
  } else {
    ctrl.openStudioPane();
    await rec.animate(10);
  }
  await showCaptionCue(rec, cap, kMobileDemoCaptions, 'studio');
  await rec.hold(kSimpleDwellFrames);

  final filesTab = find.text(l10n.t(L10nKey.studioTabFiles));
  if (filesTab.evaluate().isNotEmpty) {
    await touchTap(tester, rec, ptr, filesTab);
    await rec.hold(kSimpleDwellFrames);
  }
  final closeStudioBtn = find.bySemanticsLabel(l10n.t(L10nKey.shellClose));
  if (closeStudioBtn.evaluate().isNotEmpty) {
    await touchTap(tester, rec, ptr, closeStudioBtn);
  } else {
    ctrl.closeWorkbench();
    await rec.animate(10);
  }

  // Beat 11: Mobile Settings (General & Appearance -> Dark mode).
  await touchTap(tester, rec, ptr, sidebarToggle);
  await tester.pumpAndSettle();

  final settingsBtn = find.text(l10n.t(L10nKey.settingsTitle));
  if (settingsBtn.evaluate().isNotEmpty) {
    await touchTap(
      tester,
      rec,
      ptr,
      settingsBtn,
      action: () async {
        await tester.tap(settingsBtn.first);
        await tester.pump(kDemoFrameStep);
      },
    );
    await tester.pumpAndSettle();

    final generalCard = find.text(l10n.t(L10nKey.settingsTabGeneral));
    if (generalCard.evaluate().isNotEmpty) {
      await touchTap(tester, rec, ptr, generalCard);
      await tester.pumpAndSettle();
      await showCaptionCue(rec, cap, kMobileDemoCaptions, 'settings_general');
      await rec.hold(kSimpleDwellFrames);
      final backToSettingsFromGen = find.text(l10n.t(L10nKey.settingsTitle));
      if (backToSettingsFromGen.evaluate().isNotEmpty) {
        await touchTap(tester, rec, ptr, backToSettingsFromGen);
        await tester.pumpAndSettle();
      }
    }

    final appearanceCard = find.text(l10n.t(L10nKey.settingsTabAppearance));
    if (appearanceCard.evaluate().isNotEmpty) {
      await showCaptionCue(
        rec,
        cap,
        kMobileDemoCaptions,
        'settings_appearance',
      );
      await rec.hold(42);
      await touchTap(tester, rec, ptr, appearanceCard);
      await tester.pumpAndSettle();
      await rec.hold(48);
    }
  } else {
    await showCaptionCue(rec, cap, kMobileDemoCaptions, 'settings_appearance');
    ctrl.openSettings(SettingsTab.appearance);
    await tester.pump(kDemoFrameStep);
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
    await touchTap(
      tester,
      rec,
      ptr,
      themeTrigger,
      action: () => switchThemeCleanly(tester, ctrl, 'night'),
    );
    expect(
      find.descendant(
        of: themeTrigger,
        matching: find.text(l10n.t(L10nKey.shellThemeNight)),
      ),
      findsOneWidget,
    );
  } else {
    await switchThemeCleanly(tester, ctrl, 'night');
  }
  await rec.hold(60);

  final colorStudioRow = find.byKey(
    const ValueKey<String>('appearance_customize_surfaces_toggle'),
  );
  if (colorStudioRow.evaluate().isNotEmpty) {
    await touchTap(tester, rec, ptr, colorStudioRow);
    await tester.pumpAndSettle();
    await rec.hold(kSimpleDwellFrames);
    final backFromColorStudio = find.text(l10n.t(L10nKey.settingsBack));
    if (backFromColorStudio.evaluate().isNotEmpty) {
      await touchTap(tester, rec, ptr, backFromColorStudio);
      await tester.pumpAndSettle();
      await rec.hold(24);
    }
  }

  final backToSettings = find.text(l10n.t(L10nKey.settingsTitle));
  if (backToSettings.evaluate().isNotEmpty) {
    await touchTap(tester, rec, ptr, backToSettings);
    await rec.hold(36);
  }
  final backToChat = find.text(l10n.t(L10nKey.settingsBackToChat));
  if (backToChat.evaluate().isNotEmpty) {
    await touchTap(tester, rec, ptr, backToChat);
  } else {
    ctrl.closeSettings();
    await rec.animate(10);
  }
  await fadeOutPointer(rec, ptr, steps: 6);
  await tester.pumpAndSettle();
  await showCaptionCue(rec, cap, kMobileDemoCaptions, 'dark_chat');
  await rec.hold(kScreenDwellFrames);

  // Beat 12: Pixel-identical loop back to Light theme Welcome.
  await hideCaption(rec, cap);
  await restoreCleanWelcomeState(
    tester,
    ctrl,
    gw,
    welcomeThreadId: welcomeThreadId,
    initialThreads: initialThreads,
  );
  await rec.hold(kFinalHeroHoldFrames);
}
