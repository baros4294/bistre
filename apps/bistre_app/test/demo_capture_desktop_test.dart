/// Deterministic 60 fps end-to-end Desktop showcase capture (`1920x1080`, `1.5` DPR).
///
/// Regenerate cleanly from the repository root with `just demo-mp4`, or run:
///   cd apps/bistre_app && BISTRE_CAPTURE_DEMO=1 flutter test --no-pub --timeout=none test/demo_capture_desktop_test.dart
///   python3 tools/assemble_demo_mp4.py --desktop --audit-only
library;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/shell/chrome/global_search_modal.dart';
import 'package:bistre_app/features/shell/chrome/inline_find_bar.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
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
    'demo: deterministic 60 fps end-to-end Bistre showcase',
    (tester) => runDemoShowcaseTest(
      tester,
      physicalSize: kDesktopPhysicalSize,
      devicePixelRatio: kDesktopDevicePixelRatio,
      initialPointerPosition: const Offset(760, 460),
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
) async {
  // Beat 1: Clean launch / Light theme Welcome.
  await ctrl.threadController.createNewFolio();
  await tester.pumpAndSettle();
  final welcomeThreadId = ctrl.threadStore.activeThread!.id;
  final initialThreads = List<EngineThread>.of(gw.threads);
  await rec.hold(kCleanLaunchHoldFrames);

  await showCaptionCue(rec, cap, kDesktopDemoCaptions, 'welcome');
  await rec.hold(kWelcomeOrientationHoldFrames);

  // Beat 2: Multi-thread sidebar organization & Assistant Directory persona selection.
  await showCaptionCue(rec, cap, kDesktopDemoCaptions, 'assistants');
  final assistantsTab = find.text(l10n.t(L10nKey.sidebarTabAssistant));
  if (assistantsTab.evaluate().isNotEmpty) {
    await glideAndTap(tester, rec, ptr, assistantsTab, fadeIn: true);
    await rec.hold(kSimpleDwellFrames);

    final rustArchitect = find.text('Rust Architect');
    if (rustArchitect.evaluate().isNotEmpty) {
      await glideAndTap(tester, rec, ptr, rustArchitect);
      await rec.hold(54);
    }

    final chatsTab = find.text(l10n.t(L10nKey.sidebarTabChat));
    if (chatsTab.evaluate().isNotEmpty) {
      await glideAndTap(tester, rec, ptr, chatsTab);
      await rec.hold(48);
    }
  }

  // Record desktop Ctrl+B sidebar dock close & open across Frame 0..N.
  for (var step = 0; step < 2; step++) {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyB);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyB);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await rec.animate(30);
    await rec.hold(24);
  }

  // Beat 3: Choose a model from the vertical searchable model and provider selector.
  await showCaptionCue(rec, cap, kDesktopDemoCaptions, 'model_picker');
  final modelSwitcher = find.byKey(const Key('composer_model_switcher'));
  if (modelSwitcher.evaluate().isNotEmpty) {
    await glideAndTap(tester, rec, ptr, modelSwitcher, fadeIn: true);
    await rec.hold(kSimpleDwellFrames);

    final proModelRow = find.text(kTestProModel);
    if (proModelRow.evaluate().isNotEmpty) {
      await glideAndTap(tester, rec, ptr, proModelRow);
      await rec.hold(42);
    }
  }

  // Beat 4: Compose and send a real prompt at ~55-65 WPM human typing speed.
  await showCaptionCue(rec, cap, kDesktopDemoCaptions, 'compose_send');
  final composerField = find.descendant(
    of: find.byType(FolioComposer),
    matching: find.byType(EditableText),
  );
  await glideAndTap(
    tester,
    rec,
    ptr,
    composerField,
    fadeIn: true,
    hoverVariant: DemoPointerVariant.ibeam,
  );
  await typeGradually(tester, rec, composerField, kDemoPrompt);
  await rec.hold(36);

  final sendBtn = find.bySemanticsLabel(l10n.t(L10nKey.shellComposerSend));
  if (sendBtn.evaluate().isNotEmpty) {
    await glideAndTap(tester, rec, ptr, sendBtn);
  }
  await rec.animate(10);

  await glidePointer(
    rec,
    ptr,
    const Offset(1120, 420),
    steps: fittsTravelFrames((const Offset(1120, 420) - ptr.position).distance),
  );

  // Beat 5: Watch thinking, tool execution, and 60 fps streamed reply.
  await showCaptionCue(rec, cap, kDesktopDemoCaptions, 'live_stream');
  final liveThreadId = ctrl.threadStore.activeThread?.id ?? welcomeThreadId;
  final liveUserNodeId = gw.nodesOf(liveThreadId).lastOrNull?.id;
  await recordLiveStreamingBeat(
    tester,
    gw,
    rec,
    threadId: liveThreadId,
    parentUserId: liveUserNodeId,
  );

  // Beat 6: Inspect saved history & rich technical artifacts (LaTeX, GFM Table, Mermaid).
  await glideAndTap(
    tester,
    rec,
    ptr,
    find.text('Architecture & Benchmark Report'),
  );
  await showCaptionCue(rec, cap, kDesktopDemoCaptions, 'rich_artifacts');
  await scrollFeedSmoothly(tester, rec, targetFraction: 0.0, steps: 2);
  await rec.hold(kSimpleDwellFrames);
  await scrollFeedSmoothly(tester, rec, targetFraction: 1.0, steps: 66);
  rec.captureMidKeyframeNext();
  await rec.hold(kScreenDwellFrames);

  // Beat 7: Inline Find bar escalating into Global Cross-Chat Search.
  await showCaptionCue(rec, cap, kDesktopDemoCaptions, 'search');
  final searchOverflowBtn = find.byKey(
    const ValueKey<String>('chat_header_overflow'),
  );
  if (searchOverflowBtn.evaluate().isNotEmpty) {
    await glideAndTap(tester, rec, ptr, searchOverflowBtn);
    await tester.pumpAndSettle();
    final searchMenuRow = find.text(l10n.t(L10nKey.shellHeaderSearchMessages));
    if (searchMenuRow.evaluate().isNotEmpty) {
      await glideAndTap(tester, rec, ptr, searchMenuRow.first);
      await rec.animate(10);
    }
  }
  if (ctrl.searchPanelOpen) {
    final inlineFindField = find.descendant(
      of: find.byType(InlineFindBar),
      matching: find.byType(EditableText),
    );
    if (inlineFindField.evaluate().isNotEmpty) {
      await typeGradually(tester, rec, inlineFindField, 'WAL');
      await rec.hold(54);
    }
    final allChatsBtn = find.byKey(
      const ValueKey<String>('inline_find_all_chats'),
    );
    if (allChatsBtn.evaluate().isNotEmpty) {
      await glideAndTap(tester, rec, ptr, allChatsBtn);
      await rec.animate(12);
      final globalSearchField = find.descendant(
        of: find.byType(GlobalSearchModal),
        matching: find.byType(EditableText),
      );
      if (globalSearchField.evaluate().isNotEmpty) {
        final editable = tester.widget<EditableText>(globalSearchField.first);
        if (editable.controller.text.trim().isEmpty) {
          await typeGradually(tester, rec, globalSearchField.first, 'WAL');
        }
      }
      await tester.pump(const Duration(milliseconds: 160));
      await rec.animate(12);
      await rec.hold(kSimpleDwellFrames);
      final searchHit = find.descendant(
        of: find.byType(GlobalSearchModal),
        matching: find.text('Refactor SQLite WAL actor'),
      );
      if (searchHit.evaluate().isNotEmpty) {
        await glideAndTap(tester, rec, ptr, searchHit.first);
        await tester.pumpAndSettle();
      } else {
        ctrl.settingsController.closeGlobalSearch();
      }
    }
  }
  if (ctrl.searchPanelOpen) {
    ctrl.settingsController.toggleSearchPanel();
    await rec.animate(8);
  }

  // Beat 8: Spatial DAG Branch Navigator & Inline Branch Comparison.
  await showCaptionCue(rec, cap, kDesktopDemoCaptions, 'branch_compare');
  await recordBranchCompareBeat(tester, ctrl, l10n, rec, ptr, isMobile: false);

  // Beat 9: Local Offline Dictation with live waveform & inline partial span.
  await showCaptionCue(rec, cap, kDesktopDemoCaptions, 'dictation');
  await recordLocalDictationBeat(tester, ctrl, l10n, rec, ptr, isMobile: false);

  // Beat 10: Live Voice acoustic waveform & streaming transcript overlay.
  await ctrl.providerCatalogController.setActiveProviderAndModel(
    'openai',
    kTestChatModel,
    forOpenChat: true,
  );
  await tester.pump(const Duration(seconds: 5));
  await tester.pumpAndSettle();
  await showCaptionCue(rec, cap, kDesktopDemoCaptions, 'live_voice');
  await recordLiveVoiceBeat(tester, ctrl, gw, l10n, rec, ptr, isMobile: false);

  // Beat 11: Studio Workbench (Work & Files).
  await ctrl.threadBranchController.refreshTodos();
  await ctrl.libraryController.ensureLibraryLoaded();
  await rec.animate(6);
  await showCaptionCue(rec, cap, kDesktopDemoCaptions, 'studio');
  final studioBtn = find.byKey(
    const ValueKey<String>('chat_header_studio_btn'),
  );
  if (studioBtn.evaluate().isNotEmpty) {
    await glideAndTap(tester, rec, ptr, studioBtn);
  } else {
    ctrl.settingsController.openStudioPane();
    await rec.animate(12);
  }
  await rec.hold(kSimpleDwellFrames);

  final promptSection = find.text(l10n.t(L10nKey.studioTabPrompt));
  if (promptSection.evaluate().isNotEmpty) {
    await glideAndTap(tester, rec, ptr, promptSection);
    await rec.hold(kSimpleDwellFrames);
  }

  final filesTab = find.text(l10n.t(L10nKey.studioTabFiles));
  if (filesTab.evaluate().isNotEmpty) {
    await glideAndTap(tester, rec, ptr, filesTab);
  } else {
    ctrl.settingsController.setWorkbenchTab(WorkbenchTab.files);
    await rec.animate(8);
  }
  await rec.hold(kSimpleDwellFrames);

  if (studioBtn.evaluate().isNotEmpty) {
    await glideAndTap(tester, rec, ptr, studioBtn);
  } else {
    ctrl.settingsController.toggleWorkbench();
    await rec.animate(10);
  }

  // Beat 12: Command Palette -> Settings (General, Appearance, Dark mode).
  await showCaptionCue(rec, cap, kDesktopDemoCaptions, 'command_menu');
  final overflowBtn = find.byKey(
    const ValueKey<String>('chat_header_overflow'),
  );
  if (overflowBtn.evaluate().isNotEmpty) {
    await glideAndTap(tester, rec, ptr, overflowBtn);
    await rec.hold(30);
    final paletteRow = find.text(l10n.t(L10nKey.shortcutPalette));
    if (paletteRow.evaluate().isNotEmpty) {
      await glideAndTap(tester, rec, ptr, paletteRow);
    } else {
      ctrl.settingsController.toggleCommandPalette();
      await rec.animate(10);
    }
  } else {
    ctrl.settingsController.toggleCommandPalette();
    await rec.animate(10);
  }
  await rec.hold(kSimpleDwellFrames);

  final paletteSettings = find.text(l10n.t(L10nKey.shortcutSettings));
  if (paletteSettings.evaluate().isNotEmpty) {
    await glideAndTap(tester, rec, ptr, paletteSettings);
  } else {
    ctrl.settingsController.closeCommandPalette();
    ctrl.settingsController.openSettings(SettingsTab.general);
    await rec.animate(14);
  }

  await showCaptionCue(rec, cap, kDesktopDemoCaptions, 'settings_general');
  final generalTab = find.text(l10n.t(L10nKey.settingsTabGeneral));
  if (generalTab.evaluate().isNotEmpty) {
    await glideAndTap(tester, rec, ptr, generalTab);
  } else {
    ctrl.settingsController.openSettings(SettingsTab.general);
    await rec.animate(10);
  }
  await rec.hold(48);

  final generalSwitch = find.byType(BistreSwitch);
  if (generalSwitch.evaluate().isNotEmpty) {
    await glideAndTap(tester, rec, ptr, generalSwitch.first);
    await rec.hold(42);
  }

  final previewSoundBtn = find.text(
    l10n.t(L10nKey.settingsDesktopNotifyPreview),
  );
  if (previewSoundBtn.evaluate().isNotEmpty) {
    await tester.ensureVisible(previewSoundBtn.first);
    await tester.pumpAndSettle();
    await glideAndTap(tester, rec, ptr, previewSoundBtn);
    await rec.hold(42);
  }

  final shortcutsRow = find.byKey(
    const ValueKey<String>('general_shortcuts_row'),
  );
  if (shortcutsRow.evaluate().isNotEmpty) {
    await tester.ensureVisible(shortcutsRow.first);
    await tester.pumpAndSettle();
    await glideAndTap(tester, rec, ptr, shortcutsRow);
    await rec.hold(kSimpleDwellFrames);
  }

  await showCaptionCue(rec, cap, kDesktopDemoCaptions, 'settings_appearance');
  final appearanceTab = find.text(l10n.t(L10nKey.settingsTabAppearance));
  if (appearanceTab.evaluate().isNotEmpty) {
    await glideAndTap(tester, rec, ptr, appearanceTab);
  } else {
    ctrl.settingsController.openSettings(SettingsTab.appearance);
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
    await glideAndTap(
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
    await glideAndTap(tester, rec, ptr, colorStudioRow);
    await rec.hold(kSimpleDwellFrames);
  }

  final backToChat = find.text(l10n.t(L10nKey.settingsBackToChat));
  if (backToChat.evaluate().isNotEmpty) {
    await glideAndTap(tester, rec, ptr, backToChat);
  } else {
    ctrl.settingsController.closeSettings();
    await rec.animate(10);
  }
  await showCaptionCue(rec, cap, kDesktopDemoCaptions, 'dark_chat');
  await rec.hold(kScreenDwellFrames);

  // Beat 13: Pixel-identical loop back to Light theme Welcome.
  await hideCaption(rec, cap);
  await fadeOutPointer(rec, ptr, steps: 6);
  await restoreCleanWelcomeState(
    tester,
    ctrl,
    gw,
    welcomeThreadId: welcomeThreadId,
    initialThreads: initialThreads,
  );
  await rec.hold(kFinalHeroHoldFrames);
}
