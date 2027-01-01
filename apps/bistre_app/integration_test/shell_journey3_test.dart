@Tags(<String>['ffi'])
library;

import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/theme/lazy_font_gate.dart';
import 'package:bistre_app/features/settings/shell/settings_workspace.dart';
import 'package:bistre_app/features/shell/chrome/command_palette.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/features/studio/runs_dock_panel.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/main.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../test/support/test_helpers.dart';
import 'ffi_journey_harness.dart';

Future<void> _settle(WidgetTester tester, {int frames = 12}) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 40));
  }
}

void _configureDesktopView(
  WidgetTester tester, {
  Size size = const Size(1440, 900),
  double dpr = 1.0,
}) {
  debugDefaultTargetPlatformOverride = TargetPlatform.linux;
  addTearDown(() => debugDefaultTargetPlatformOverride = null);
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = dpr;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<(FrbBistreEngineGateway, FolioController, BistreLocalizationController)>
_bootRealShell(
  WidgetTester tester, {
  required String prefix,
  String? providerBaseUrl,
}) async {
  final libPath = locateFfiLibrary();
  expect(
    libPath,
    isNotNull,
    reason: 'Build libbistre_ffi with `cargo build -p bistre-ffi` first.',
  );

  final gateway = FrbBistreEngineGateway(libraryPath: libPath);
  final tmpDir = openIsolatedFfiDir(gateway, prefix: prefix);
  await gateway.init(tmpDir.path);
  if (providerBaseUrl != null) {
    final provider = await gateway.createProvider(
      name: 'Shell Loopback',
      dialect: 'custom_openai',
      baseUrl: providerBaseUrl,
      defaultModel: 'shell-j3-model',
      iconSlug: 'ollama',
      customIconPath: '',
    );
    await gateway.applySettingMutation(
      EngineSettingMutation.textValue('active_provider_id', provider.id),
    );
    await gateway.applySettingMutation(
      const EngineSettingMutation.textValue(
        'active_model_id',
        'shell-j3-model',
      ),
    );
  }

  final l10n = BistreLocalizationController();
  final ctrl = FolioController(
    gateway: gateway,
    defaultThreadTitle: 'Shell Chat',
    onLocaleSynced: l10n.setLocale,
    onClockFormatSynced: l10n.setClockFormat,
    isDevEnvironment: true,
  );
  addTearDown(ctrl.dispose);
  await ctrl.lifecycleController.bootstrap(tmpDir.path);
  l10n.setLocale('en');

  await tester.pumpWidget(
    BistreApp(l10nController: l10n, folioController: ctrl),
  );
  await _settle(tester);
  return (gateway, ctrl, l10n);
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await LazyFontGate.arabic.ensureLoaded();
    await LazyFontGate.mono.ensureLoaded();
  });

  testWidgets(
    'Journey 3: empty workspace renders across desktop/mobile, handles',
    (tester) async {
      _configureDesktopView(tester);
      final (gateway, ctrl, _) = await _bootRealShell(
        tester,
        prefix: 'bistre_j3_cold_',
      );
      expect(await gateway.listNodes(ctrl.activeThread!.id), isEmpty);
      expect(find.byType(FolioSidebar), findsOneWidget);

      ctrl.settingsController.toggleCommandPalette();
      await _settle(tester);
      expect(find.byType(CommandPalette), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await _settle(tester);
      expect(ctrl.commandPaletteOpen, isFalse);

      tester.view.physicalSize = const Size(390, 844);
      await _settle(tester);
      expect(find.byType(FolioSidebar), findsNothing);

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(FocusManager.instance.primaryFocus, isNotNull);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Journey 3: sidebar, studio, settings, palette, viewport/DPR sweep',
    (tester) async {
      _configureDesktopView(tester);
      final (gateway, ctrl, l10n) = await _bootRealShell(
        tester,
        prefix: 'bistre_j3_happy_',
      );
      await gateway.appendNode(
        threadId: ctrl.activeThread!.id,
        role: 'user',
        content: 'Seeded real FFI message for Journey 3',
      );
      await ctrl.reloadActiveNodes(ctrl.activeThread!.id);
      await _settle(tester);

      ctrl.settingsController.toggleWorkbench();
      await _settle(tester);
      expect(find.byType(RunsDockPanel), findsOneWidget);

      ctrl.settingsController.toggleCommandPalette();
      await _settle(tester);
      expect(find.byType(CommandPalette), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await _settle(tester);
      expect(ctrl.commandPaletteOpen, isFalse);

      ctrl.settingsController.openSettings();
      await _settle(tester);
      expect(find.byType(SettingsWorkspace), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await _settle(tester);
      expect(ctrl.settingsOpen, isFalse);

      // Sweep desktop -> compact overlay -> mobile -> DPR 2.0 -> desktop.
      for (final size in const <Size>[Size(820, 900), Size(390, 844)]) {
        tester.view.physicalSize = size;
        await _settle(tester);
      }
      expect(find.byType(FolioSidebar), findsNothing);

      tester.view.physicalSize = const Size(2880, 1800);
      tester.view.devicePixelRatio = 2.0;
      await _settle(tester);
      expect(find.byType(FolioSidebar), findsOneWidget);

      // 200% text scale + Arabic RTL + keyboard Tab traversal.
      tester.platformDispatcher.textScaleFactorTestValue = 2.0;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      l10n.setLocale('ar');
      await _settle(tester);
      expect(
        Directionality.of(tester.element(find.byType(EditableText).first)),
        TextDirection.rtl,
      );

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(FocusManager.instance.primaryFocus, isNotNull);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('Journey 3: mid-flight sidebar spring, 0ms reduced-motion snap', (
    tester,
  ) async {
    _configureDesktopView(tester);
    final (_, ctrl, _) = await _bootRealShell(tester, prefix: 'bistre_j3_int_');

    // Interrupt sidebar spring mid-flight three times.
    for (var i = 0; i < 3; i++) {
      ctrl.settingsController.toggleSidebar();
      await tester.pump(const Duration(milliseconds: 32));
    }
    await _settle(tester);
    expect(ctrl.sidebarOpen, isFalse);

    // Re-open sidebar under disableAnimations and verify 0ms snap.
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    ctrl.settingsController.toggleSidebar();
    await tester.pump();
    expect(find.byType(FolioSidebar), findsOneWidget);
    tester.platformDispatcher.clearAccessibilityFeaturesTestValue();

    // Open mobile drawer and resize back to desktop mid-drawer-open.
    tester.view.physicalSize = const Size(390, 844);
    await _settle(tester);
    final toggleBtn = find.descendant(
      of: find.byKey(const ValueKey<String>('shell.titlebar_band')),
      matching: iconButtonByIcon(BistreUiIcon.sidebar),
    );
    await tester.tap(toggleBtn);
    await tester.pump(const Duration(milliseconds: 32));
    tester.view.physicalSize = const Size(1440, 900);
    await _settle(tester);
    expect(find.byType(FolioSidebar), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'Journey 3: shell overlays stay responsive under provider error',
    (tester) async {
      _configureDesktopView(tester);
      final server = LoopbackProviderServer()
        ..failNextChatStatus = HttpStatus.badRequest;
      await server.start();

      final (gateway, ctrl, _) = await _bootRealShell(
        tester,
        prefix: 'bistre_j3_off_',
        providerBaseUrl: server.baseUrl,
      );

      await ctrl.composerDraftController.submitPassage(
        'Trigger shell error banner',
      );
      await waitUntil(
        () => !ctrl.isStreaming && ctrl.session.lastDiagnosticKey != null,
        tester: tester,
      );
      expect(ctrl.session.lastDiagnosticKey, isNotNull);

      // Verify settings and command palette still open and dismiss cleanly during error state.
      ctrl.settingsController.openSettings();
      await _settle(tester);
      expect(find.byType(SettingsWorkspace), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await _settle(tester);
      expect(ctrl.settingsOpen, isFalse);

      // Recover endpoint and verify next turn succeeds cleanly inside the live shell.
      server
        ..failNextChatStatus = null
        ..nextChunks = const <String>['Shell recovered cleanly.'];
      await ctrl.composerDraftController.submitPassage('Recover after error');
      await waitUntil(() => !ctrl.isStreaming, tester: tester);
      final nodes = await gateway.listNodes(ctrl.activeThread!.id);
      expect(
        nodes.any((n) => n.content.contains('Shell recovered cleanly.')),
        isTrue,
      );
      expect(tester.takeException(), isNull);
    },
  );
}
