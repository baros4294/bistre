import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/features/settings/shell/settings_workspace.dart';
import 'package:bistre_app/features/shell/chrome/command_palette.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/features/studio/runs_dock_panel.dart';
import 'package:bistre_app/main.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/gallery_harness.dart';
import '../test/support/gallery_scenes.dart';
import '../test/support/test_helpers.dart';

Future<void> _settle(WidgetTester tester, {int frames = 12}) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 40));
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await loadBundledFonts();
  });

  testWidgets(
    'Journey 3: rapid sidebar, studio, settings, and palette toggling with mid-transition interruption',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      resetGalleryView(tester);
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;

      final (ctrl, _, l10n) = await bootGalleryController(clock: galleryClock);
      addTearDown(ctrl.dispose);
      l10n.setLocale('en');
      await tester.pumpWidget(
        BistreApp(l10nController: l10n, folioController: ctrl),
      );
      await _settle(tester);

      // Interrupt sidebar spring mid-flight three times.
      for (var i = 0; i < 3; i++) {
        ctrl.toggleSidebar();
        await tester.pump(const Duration(milliseconds: 32));
      }
      await _settle(tester);
      expect(ctrl.sidebarOpen, isFalse);

      // Re-open sidebar under disableAnimations and verify 0ms snap.
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      ctrl.toggleSidebar();
      await tester.pump();
      expect(find.byType(FolioSidebar), findsOneWidget);
      tester.platformDispatcher.clearAccessibilityFeaturesTestValue();

      // Rapid studio workbench -> command palette -> Escape -> settings -> Escape.
      ctrl.toggleWorkbench();
      await _settle(tester);
      expect(find.byType(RunsDockPanel), findsOneWidget);

      ctrl.toggleCommandPalette();
      await _settle(tester);
      expect(find.byType(CommandPalette), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await _settle(tester);
      expect(ctrl.commandPaletteOpen, isFalse);

      ctrl.openSettings();
      await _settle(tester);
      expect(find.byType(SettingsWorkspace), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await _settle(tester);
      expect(ctrl.settingsOpen, isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Journey 3: viewport resize sweep, 200% text scale, RTL, and keyboard traversal',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      resetGalleryView(tester);
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;

      final (ctrl, _, l10n) = await bootGalleryController(clock: galleryClock);
      addTearDown(ctrl.dispose);
      l10n.setLocale('en');
      await tester.pumpWidget(
        BistreApp(l10nController: l10n, folioController: ctrl),
      );
      await _settle(tester);

      // Sweep desktop -> compact overlay -> mobile -> desktop.
      for (final size in const [Size(820, 900), Size(390, 844)]) {
        tester.view.physicalSize = size;
        await _settle(tester);
      }
      expect(find.byType(FolioSidebar), findsNothing);

      // Open mobile drawer, then resize back to desktop and verify clean reset.
      final toggleBtn = find.descendant(
        of: find.byKey(const ValueKey<String>('shell.titlebar_band')),
        matching: iconButtonByIcon(BistreUiIcon.sidebar),
      );
      await tester.tap(toggleBtn);
      await _settle(tester);
      expect(find.byType(FolioSidebar), findsOneWidget);

      tester.view.physicalSize = const Size(1440, 900);
      await _settle(tester);
      expect(find.byType(FolioSidebar), findsOneWidget);

      // Switch to 200% text scale + Arabic RTL and exercise keyboard Tab traversal.
      tester.platformDispatcher.textScaleFactorTestValue = 2.0;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      l10n.setLocale('ar');
      await _settle(tester);

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(FocusManager.instance.primaryFocus, isNotNull);
      expect(tester.takeException(), isNull);
    },
  );
}
