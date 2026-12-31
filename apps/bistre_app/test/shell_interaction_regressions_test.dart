import 'dart:ui' show PointerDeviceKind;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_interactive.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/theme/lazy_font_gate.dart';
import 'package:bistre_app/features/settings/shell/settings_workspace.dart';
import 'package:bistre_app/features/shell/chrome/command_palette.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_thread_tile.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';

/// Simulates a real human mouse click held across frame boundaries (~50 ms).
Future<void> _sustainedMouseClick(WidgetTester tester, Finder finder) async {
  expect(finder, findsOneWidget);
  final gesture = await tester.startGesture(
    tester.getCenter(finder),
    kind: PointerDeviceKind.mouse,
  );
  await tester.pump(const Duration(milliseconds: 50));
  await gesture.up();
  await tester.pumpAndSettle(const Duration(milliseconds: 250));
}

Future<void> _sendCtrlK(WidgetTester tester) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyDownEvent(LogicalKeyboardKey.keyK);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.keyK);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await tester.pumpAndSettle(const Duration(milliseconds: 250));
}

class _InitCounter extends StatefulWidget {
  const _InitCounter({required this.onInit});

  final VoidCallback onInit;

  @override
  State<_InitCounter> createState() => _InitCounterState();
}

class _InitCounterState extends State<_InitCounter> {
  @override
  void initState() {
    super.initState();
    widget.onInit();
  }

  @override
  Widget build(BuildContext context) => const SizedBox(width: 80, height: 40);
}

void main() {
  testWidgets('sustained mouse clicks navigate Settings or return to chat', (
    tester,
  ) async {
    final h = await ShellHarness.pump(tester);
    addTearDown(h.dispose);

    await _sustainedMouseClick(tester, find.text(h.t(L10nKey.sidebarSettings)));
    expect(h.controller.settingsOpen, isTrue);
    expect(find.byType(SettingsWorkspace), findsOneWidget);

    await _sustainedMouseClick(
      tester,
      find.text(h.t(L10nKey.settingsTabGeneral)),
    );
    expect(h.controller.settingsTab, SettingsTab.general);

    await _sustainedMouseClick(tester, find.text(h.t(L10nKey.settingsTabData)));
    expect(h.controller.settingsTab, SettingsTab.data);

    await _sustainedMouseClick(
      tester,
      find.text(h.t(L10nKey.settingsBackToChat)),
    );
    expect(h.controller.settingsOpen, isFalse);
    expect(find.byType(SettingsWorkspace), findsNothing);
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pumpAndSettle(const Duration(milliseconds: 250));
  });

  testWidgets('sustained mouse click checks for updates in Settings', (
    tester,
  ) async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true)
      ..on<EngineUpdateCheck>(
        'checkForUpdates',
        (_) => const EngineUpdateCheck(
          currentVersion: kTestCoreVersion,
          latestVersion: kTestCoreVersion,
          updateAvailable: false,
          track: 'stable',
          ownershipMode: 'self_managed',
          signatureVerified: true,
          activeRunsBlocking: false,
          releaseNotes: '',
          downloadUrl: '',
          sha256Hex: '',
          downloadSizeBytes: 0,
          checkedAtMs: 1000,
        ),
      );
    final h = await ShellHarness.pump(tester, gateway: gw);
    addTearDown(h.dispose);

    h.controller.openSettingsAt(SettingsTab.data, sectionKey: 'updates');
    await tester.pumpAndSettle(const Duration(milliseconds: 250));

    final checkBtn = find.text(h.t(L10nKey.settingsOtaCheckButton));
    await scrollSettingsTo(tester, checkBtn);
    await _sustainedMouseClick(tester, checkBtn);

    expect(gw.callsTo('checkForUpdates'), hasLength(1));
    expect(
      find.text(
        h.t(L10nKey.settingsOtaUpToDate, {'version': kTestCoreVersion}),
      ),
      findsOneWidget,
    );
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pumpAndSettle(const Duration(milliseconds: 250));
  });

  testWidgets('Ctrl+K opens command palette even while boot gate is deferred', (
    tester,
  ) async {
    addTearDown(CodeHighlightGate.releaseAfterBoot);
    final h = await ShellHarness.pumpPreBoot(tester);
    addTearDown(h.dispose);

    await h.controller.lifecycleController.bootstrap(
      'memory',
      deferPostBoot: true,
    );
    await tester.pump();
    expect(CodeHighlightGate.isReady, isFalse);

    await _sendCtrlK(tester);
    expect(h.controller.commandPaletteOpen, isTrue);
    expect(find.byType(CommandPalette), findsOneWidget);
  });

  testWidgets('cold async boot mounts modal overlays for Ctrl+K', (
    tester,
  ) async {
    addTearDown(CodeHighlightGate.releaseAfterBoot);
    final h = await ShellHarness.pumpPreBoot(tester);
    addTearDown(h.dispose);

    await h.controller.lifecycleController.bootstrap(
      'memory',
      deferPostBoot: true,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pumpAndSettle(const Duration(milliseconds: 250));
    expect(CodeHighlightGate.isReady, isTrue);

    await _sendCtrlK(tester);
    expect(h.controller.commandPaletteOpen, isTrue);
    expect(find.byType(CommandPalette), findsOneWidget);

    h.controller.closeCommandPalette();
    await tester.pumpAndSettle(const Duration(milliseconds: 250));
    expect(find.byType(CommandPalette), findsNothing);

    await _sustainedMouseClick(
      tester,
      find.byKey(const ValueKey<String>('chat_header_overflow')),
    );
    await _sustainedMouseClick(tester, find.text(h.t(L10nKey.shortcutPalette)));
    expect(h.controller.commandPaletteOpen, isTrue);
    expect(find.byType(CommandPalette), findsOneWidget);
  });

  testWidgets(
    'motion wrappers preserve descendant State across press or settle',
    (tester) async {
      var interactiveInits = 0,
          fadeInits = 0,
          switchInits = 0,
          surfaceInits = 0;
      var taps = 0;
      final switchKey = ValueNotifier<int>(0);
      final surfaceVisible = ValueNotifier<bool>(true);
      addTearDown(switchKey.dispose);
      addTearDown(surfaceVisible.dispose);

      await pumpThemed(
        tester,
        Column(
          children: [
            BistreInteractive(
              onTap: () => taps++,
              builder: (_, _, _) =>
                  _InitCounter(onInit: () => interactiveInits++),
            ),
            FolioFadeSlide(
              fade: true,
              child: _InitCounter(onInit: () => fadeInits++),
            ),
            ValueListenableBuilder<int>(
              valueListenable: switchKey,
              builder: (_, k, _) => FolioSwitchTransition(
                transitionKey: k,
                child: _InitCounter(onInit: () => switchInits++),
              ),
            ),
            ValueListenableBuilder<bool>(
              valueListenable: surfaceVisible,
              builder: (_, vis, _) => FolioPresence(
                visible: vis,
                onExitComplete: () {},
                child: _InitCounter(onInit: () => surfaceInits++),
              ),
            ),
          ],
        ),
      );
      await tester.pumpAndSettle(const Duration(milliseconds: 250));

      await _sustainedMouseClick(tester, find.byType(BistreInteractive));
      switchKey.value = 1;
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      surfaceVisible.value = false;
      await tester.pump(const Duration(milliseconds: 32));
      await tester.pumpAndSettle(const Duration(milliseconds: 250));

      expect(taps, 1);
      expect(interactiveInits, 1);
      expect(fadeInits, 1);
      expect(switchInits, 1);
      expect(surfaceInits, 1);
    },
  );

  testWidgets('narrow split desktop keeps Settings open over overlay sidebar', (
    tester,
  ) async {
    final h = await ShellHarness.pump(tester);
    addTearDown(h.dispose);
    configureTestView(tester, const Size(760, 820));
    await tester.pumpAndSettle(const Duration(milliseconds: 250));

    h.controller.openSettings(SettingsTab.providers);
    await tester.pumpAndSettle(const Duration(milliseconds: 250));

    expect(h.controller.settingsOpen, isTrue);
    expect(find.byType(SettingsWorkspace), findsOneWidget);

    await _sustainedMouseClick(
      tester,
      find.text(h.t(L10nKey.settingsBackToChat)),
    );
    expect(h.controller.settingsOpen, isFalse);
    expect(find.byType(SettingsWorkspace), findsNothing);
  });

  testWidgets(
    'desktop closed sidebar defers during boot, prewarms offstage, and keeps tiles laid out across toggles',
    (tester) async {
      addTearDown(CodeHighlightGate.releaseAfterBoot);
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      await gw.applySettingMutation(
        const EngineSettingMutation.boolValue('sidebar_open', false),
      );
      for (var i = 0; i < 6; i++) {
        await gw.createThread('Thread $i', 'act');
      }
      final h = await ShellHarness.pumpPreBoot(tester, gateway: gw);
      addTearDown(h.dispose);

      await h.controller.lifecycleController.bootstrap(
        'memory',
        deferPostBoot: true,
      );
      await tester.pump();
      expect(CodeHighlightGate.isReady, isFalse);
      expect(h.controller.sidebarOpen, isFalse);
      expect(find.byType(FolioSidebar, skipOffstage: false), findsNothing);

      await tester.pump(const Duration(milliseconds: 50));
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(CodeHighlightGate.isReady, isTrue);
      expect(find.byType(FolioSidebar), findsNothing);
      final offstageSidebar = find.byType(FolioSidebar, skipOffstage: false);
      expect(offstageSidebar, findsOneWidget);
      expect(find.byType(ThreadListTile, skipOffstage: false), findsWidgets);
      final prewarmedState = tester.state(offstageSidebar);

      final toggleBtn = find.bySemanticsLabel(h.t(L10nKey.sidebarToggle));
      await _sustainedMouseClick(tester, toggleBtn);
      expect(h.controller.sidebarOpen, isTrue);
      expect(find.byType(FolioSidebar), findsOneWidget);
      expect(
        identical(tester.state(find.byType(FolioSidebar)), prewarmedState),
        isTrue,
      );

      await _sustainedMouseClick(tester, toggleBtn);
      expect(h.controller.sidebarOpen, isFalse);
      expect(find.byType(FolioSidebar), findsNothing);
      expect(find.byType(ThreadListTile, skipOffstage: false), findsWidgets);

      await _sustainedMouseClick(tester, toggleBtn);
      expect(h.controller.sidebarOpen, isTrue);
      expect(
        identical(tester.state(find.byType(FolioSidebar)), prewarmedState),
        isTrue,
      );
    },
  );

  testWidgets(
    'phone drawer defers during boot, prewarms offstage, and preserves sidebar state across toggles',
    (tester) async {
      addTearDown(CodeHighlightGate.releaseAfterBoot);
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      for (var i = 0; i < 6; i++) {
        await gw.createThread('Mobile thread $i', 'act');
      }
      final h = await ShellHarness.pumpPreBoot(
        tester,
        gateway: gw,
        layout: ShellLayout.phone,
      );
      addTearDown(h.dispose);

      await h.controller.lifecycleController.bootstrap(
        'memory',
        deferPostBoot: true,
      );
      await tester.pump();
      expect(CodeHighlightGate.isReady, isFalse);
      expect(find.byType(FolioSidebar, skipOffstage: false), findsNothing);

      await tester.pump(const Duration(milliseconds: 50));
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(CodeHighlightGate.isReady, isTrue);
      expect(find.byType(FolioSidebar), findsNothing);
      final offstageSidebar = find.byType(FolioSidebar, skipOffstage: false);
      expect(offstageSidebar, findsOneWidget);
      expect(find.byType(ThreadListTile, skipOffstage: false), findsWidgets);
      final prewarmedState = tester.state(offstageSidebar);

      final toggleBtn = find.bySemanticsLabel(h.t(L10nKey.sidebarToggle));
      await tester.tap(toggleBtn);
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(find.byType(FolioSidebar), findsOneWidget);
      expect(
        identical(tester.state(find.byType(FolioSidebar)), prewarmedState),
        isTrue,
      );

      await tester.tapAt(const Offset(360, 400));
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(find.byType(FolioSidebar), findsNothing);
      expect(find.byType(FolioSidebar, skipOffstage: false), findsOneWidget);

      await tester.tap(toggleBtn);
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(find.byType(FolioSidebar), findsOneWidget);
      expect(
        identical(tester.state(find.byType(FolioSidebar)), prewarmedState),
        isTrue,
      );
    },
  );
}
