import 'dart:io';

import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/motion/interactive_sidebar_host.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/settings/providers/provider_subpages.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/main.dart';
import 'package:bistre_app/platform/desktop_host.dart';
import 'package:bistre_app/platform/file_transfer_host.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/gallery_harness.dart';

/// Regression tests for mobile edge-to-edge safe areas, Android SAF file pick/save,
/// PopScope Back navigation with double-back exit guard, and 1:1 live-peek mobile sidebar.
void main() {
  testWidgets(
    'Settings, sidebar, modals, and toasts respect edge-to-edge status and nav bar padding',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      tester.view.padding = const FakeViewPadding(
        top: 44,
        bottom: 28,
        left: 0,
        right: 0,
      );
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPadding);

      final (ctrl, gw, l10n) = await bootGalleryController();
      await tester.pumpWidget(
        BistreApp(l10nController: l10n, folioController: ctrl),
      );
      await tester.pumpAndSettle();

      // 1. Settings root header clears top status bar, and last card clears bottom nav bar.
      ctrl.openSettings();
      await tester.pumpAndSettle();
      final settingsTitle = find.text(l10n.t(L10nKey.settingsTitle)).first;
      expect(
        tester.getTopLeft(settingsTitle).dy,
        greaterThanOrEqualTo(44.0),
        reason: 'Settings header must sit below the top status bar',
      );
      final updatesCard = find.text(l10n.t(L10nKey.settingsTabUpdates));
      await tester.scrollUntilVisible(
        updatesCard,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(
        tester.getBottomLeft(updatesCard).dy,
        lessThanOrEqualTo(844.0 - 28.0),
        reason: 'Scrolled Settings list must clear the bottom navigation bar',
      );

      // 2. Floating toast banner clears top status bar.
      ctrl.showToast(L10nKey.toastExported);
      await tester.pumpAndSettle();
      final toastText = find.text(l10n.t(L10nKey.toastExported));
      expect(
        tester.getTopLeft(toastText).dy,
        greaterThanOrEqualTo(44.0),
        reason: 'Floating toast pill must sit below the top status bar',
      );
      ctrl.dismissToast();
      ctrl.closeSettings();
      await tester.pumpAndSettle();

      // 3. Mobile sidebar clears top status bar and bottom navigation bar.
      await tester.tap(find.bySemanticsLabel(l10n.t(L10nKey.sidebarToggle)));
      await tester.pumpAndSettle();
      final sidebarBrand = find.descendant(
        of: find.byType(FolioSidebar),
        matching: find.text(l10n.t(L10nKey.appTitle)),
      );
      expect(
        tester.getTopLeft(sidebarBrand).dy,
        greaterThanOrEqualTo(44.0),
        reason: 'Sidebar brand header must clear the top status bar',
      );
      final sidebarSettings = find.descendant(
        of: find.byType(FolioSidebar),
        matching: find.text(l10n.t(L10nKey.sidebarSettings)),
      );
      expect(
        tester.getBottomLeft(sidebarSettings).dy,
        lessThanOrEqualTo(844.0 - 28.0),
        reason: 'Sidebar footer must clear the bottom navigation bar',
      );

      // 4. Modal backdrop clears top and bottom bars.
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      ctrl.toggleCommandPalette();
      await tester.pumpAndSettle();
      final backdrop = find.byType(FolioModalBackdrop);
      expect(backdrop, findsOneWidget);
      final modalCard = find
          .descendant(of: backdrop, matching: find.byType(ConstrainedBox))
          .first;
      expect(
        tester.getTopLeft(modalCard).dy,
        greaterThanOrEqualTo(44.0),
        reason: 'Modal content must clear the top status bar',
      );
      expect(
        tester.getBottomLeft(modalCard).dy,
        lessThanOrEqualTo(844.0 - 28.0),
        reason: 'Modal content must clear the bottom navigation bar',
      );

      ctrl.dispose();
      await gw.shutdown();
    },
  );

  testWidgets(
    'Safe-area directional insets hold in RTL with asymmetric cutouts and 200% text',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      tester.view.padding = const FakeViewPadding(
        top: 44,
        bottom: 28,
        left: 16,
        right: 32,
      );
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPadding);

      final (ctrl, gw, l10n) = await bootGalleryController();
      l10n.setLocale('ar');
      await tester.pumpWidget(
        MediaQuery(
          data: MediaQueryData.fromView(tester.view)
              .copyWith(textScaler: const TextScaler.linear(2.0)),
          child: BistreApp(l10nController: l10n, folioController: ctrl),
        ),
      );
      await tester.pumpAndSettle();

      ctrl.openSettings();
      await tester.pumpAndSettle();
      final title = find.text(l10n.t(L10nKey.settingsTitle)).first;
      expect(tester.getTopLeft(title).dy, greaterThanOrEqualTo(44.0));
      expect(
        tester.getTopRight(title).dx,
        lessThanOrEqualTo(390.0 - 32.0),
        reason: 'RTL start edge must respect physical right cutout padding',
      );
      expect(tester.takeException(), isNull);

      ctrl.dispose();
      await gw.shutdown();
    },
  );

  testWidgets(
    'Android Back steps through Settings sub-pages, sidebar, and requires double-back to exit',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      var exitCalls = 0;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (MethodCall call) async {
          if (call.method == 'SystemNavigator.pop') {
            exitCalls++;
          }
          return null;
        },
      );
      addTearDown(() {
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        );
      });

      final (ctrl, gw, l10n) = await bootGalleryController();
      await tester.pumpWidget(
        BistreApp(l10nController: l10n, folioController: ctrl),
      );
      await tester.pumpAndSettle();

      // Open Settings -> Providers list -> first provider -> Advanced sub-page.
      ctrl.openSettings();
      await tester.pumpAndSettle();
      await tester.tap(find.text(l10n.t(L10nKey.settingsTabProviders)));
      await tester.pumpAndSettle();
      await tester.tap(find.text(ctrl.providers.first.name).first);
      await tester.pumpAndSettle();
      final advBtn = find.text(l10n.t(L10nKey.settingsProviderAdvancedTitle));
      await tester.scrollUntilVisible(
        advBtn,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(advBtn);
      await tester.pumpAndSettle();
      expect(find.byType(ProviderAdvancedSubpage), findsOneWidget);

      // Back 1: Provider Advanced -> Provider detail.
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(ProviderAdvancedSubpage), findsNothing);
      expect(ctrl.settingsOpen, isTrue);
      expect(exitCalls, 0);

      // Back 2: Provider detail -> Providers list.
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text(ctrl.providers.first.name), findsWidgets);
      expect(ctrl.settingsOpen, isTrue);
      expect(exitCalls, 0);

      // Back 3: Providers list -> Settings root card list.
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text(l10n.t(L10nKey.settingsTabAppearance)), findsOneWidget);
      expect(ctrl.settingsOpen, isTrue);
      expect(exitCalls, 0);

      // Back 4: Settings root -> Chat.
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(ctrl.settingsOpen, isFalse);
      expect(exitCalls, 0);

      // Open mobile sidebar, then Back closes sidebar without exiting.
      await tester.tap(find.bySemanticsLabel(l10n.t(L10nKey.sidebarToggle)));
      await tester.pumpAndSettle();
      expect(find.byType(FolioSidebar), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(exitCalls, 0);
      expect(find.byType(FolioSidebar), findsNothing);

      // Root chat Back 1: shows "Press back again to exit" toast, does not exit.
      await tester.binding.handlePopRoute();
      await tester.pump();
      expect(exitCalls, 0);
      expect(find.text(l10n.t(L10nKey.toastBackAgainToExit)), findsOneWidget);

      // Root chat Back 2 within 2 s: exits via SystemNavigator.pop.
      await tester.binding.handlePopRoute();
      await tester.pump();
      expect(exitCalls, 1);

      ctrl.dispose();
      await gw.shutdown();
    },
  );

  testWidgets(
    'SAF saveFileWith commits staged exports, discards failed writes, and pickLocalFile imports settings',
    (WidgetTester tester) async {
      const channel = MethodChannel('bistre/desktop_host');
      final tmpDir = Directory.systemTemp.createTempSync('bistre_saf_test_');
      addTearDown(() => tmpDir.deleteSync(recursive: true));
      final stagedExport =
          '${tmpDir.path}${Platform.pathSeparator}settings.json';
      final pickedImport = '${tmpDir.path}${Platform.pathSeparator}picked.json';

      BistreFileTransferHost.requireSafCommitOverride = true;
      addTearDown(() {
        BistreFileTransferHost.requireSafCommitOverride = null;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        );
      });

      final calls = <String>[];
      var commitSucceeds = true;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        MethodCall call,
      ) async {
        calls.add(call.method);
        return switch (call.method) {
          'saveLocalFile' => stagedExport,
          'commitSavedFile' => commitSucceeds,
          'discardSavedFile' => true,
          'pickLocalFile' => pickedImport,
          _ => null,
        };
      });

      // 1. Happy path: save -> write -> commit.
      final ok = await tester.runAsync(
        () => BistreFileTransferHost.saveFileWith(
          title: 'Export settings',
          defaultName: 'bistre-settings.json',
          filterLabel: 'JSON',
          filterSpec: '*.json',
          writeToPath: (path) async {
            await File(path).writeAsString('{"ok":true}');
            return true;
          },
        ),
      );
      expect(ok, SaveFileResult.saved);
      expect(calls, <String>['saveLocalFile', 'commitSavedFile']);

      // 2. Write failure: save -> discard (never commits).
      calls.clear();
      final writeFail = await tester.runAsync(
        () => BistreFileTransferHost.saveFileWith(
          title: 'Export settings',
          defaultName: 'bistre-settings.json',
          filterLabel: 'JSON',
          filterSpec: '*.json',
          writeToPath: (_) async => false,
        ),
      );
      expect(writeFail, SaveFileResult.writeFailed);
      expect(calls, <String>['saveLocalFile', 'discardSavedFile']);

      // 3. Commit failure: reports commitFailed so UI never shows false success.
      calls.clear();
      commitSucceeds = false;
      final commitFail = await tester.runAsync(
        () => BistreFileTransferHost.saveFileWith(
          title: 'Export settings',
          defaultName: 'bistre-settings.json',
          filterLabel: 'JSON',
          filterSpec: '*.json',
          writeToPath: (_) async => true,
        ),
      );
      expect(commitFail, SaveFileResult.commitFailed);
      expect(calls, <String>['saveLocalFile', 'commitSavedFile']);

      // 4. pickLocalFile returns staged path and importSettingsFromFile applies it.
      final (ctrl, gw, _) = await bootGalleryController();
      final imported = await tester.runAsync(() async {
        final exportedJson = await gw.exportSettingsJson();
        await File(pickedImport).writeAsString(exportedJson);
        final chosen = await BistreDesktopHost.pickLocalFile(
          title: 'Import settings',
          filterLabel: 'JSON',
          filterSpec: '*.json',
        );
        expect(chosen, pickedImport);
        return ctrl.importSettingsFromFile(chosen!);
      });
      expect(imported, isTrue);

      ctrl.dispose();
      await gw.shutdown();
    },
  );

  testWidgets(
    'InteractiveSidebarHost tracks 1:1 live peek, reverses mid-drag, mirrors RTL, and obeys Reduce motion',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final theme = BistreThemeData.resolve(isDark: false);
      final ctrl = InteractiveSidebarController();
      addTearDown(ctrl.dispose);

      Future<void> pumpHost({
        TextDirection direction = TextDirection.ltr,
        bool reduceMotion = false,
      }) => tester.pumpWidget(
        Directionality(
          textDirection: direction,
          child: BistreTheme(
            data: theme,
            child: InteractiveSidebarHost(
              controller: ctrl,
              reduceMotionOverride: reduceMotion,
              sidebar: ColoredBox(
                key: const ValueKey<String>('sidebar-pane'),
                color: theme.bgSurface,
              ),
              child: ColoredBox(
                key: const ValueKey<String>('chat-pane'),
                color: theme.bgCanvas,
              ),
            ),
          ),
        ),
      );

      await pumpHost();
      expect(ctrl.progress, 0.0);
      expect(ctrl.isOpen, isFalse);

      // 0. Mid-pane drags outside the 36 dp start-edge bezel do not steal horizontal scroll.
      final midGesture = await tester.startGesture(const Offset(120, 400));
      await midGesture.moveBy(const Offset(100, 0));
      await tester.pump();
      expect(ctrl.progress, closeTo(0.0, 0.001));
      await midGesture.up();
      await tester.pump();

      // 1. Live 1:1 partial drag from the start-edge bezel peeks sidebar without snapping early,
      //    and mid-drag reversal cancels.
      final gesture = await tester.startGesture(const Offset(20, 400));
      await gesture.moveBy(const Offset(100, 0));
      await tester.pump();
      expect(ctrl.progress, closeTo(100.0 / 308.0, 0.05));
      expect(
        tester.getTopLeft(find.byKey(const ValueKey<String>('chat-pane'))).dx,
        greaterThan(80.0),
      );

      // Reverse drag back below threshold and release -> settles closed.
      await gesture.moveBy(const Offset(-70, 0));
      await tester.pump();
      expect(ctrl.progress, lessThan(0.2));
      await gesture.up();
      await tester.pumpAndSettle();
      expect(ctrl.progress, closeTo(0.0, 0.001));
      expect(ctrl.isOpen, isFalse);

      // 2. Fast fling from the start-edge bezel opens smoothly; tapping peeked chat sliver closes.
      await tester.flingFrom(const Offset(20, 400), const Offset(140, 0), 900);
      await tester.pumpAndSettle();
      expect(ctrl.isOpen, isTrue);
      expect(ctrl.progress, closeTo(1.0, 0.001));

      await tester.tapAt(const Offset(360, 400));
      await tester.pumpAndSettle();
      expect(ctrl.isOpen, isFalse);
      expect(ctrl.progress, closeTo(0.0, 0.001));

      // 3. RTL mirrors drag direction from the right start-edge bezel and translates chat pane to negative dx.
      await pumpHost(direction: TextDirection.rtl);
      final rtlDrag = await tester.startGesture(const Offset(370, 400));
      await rtlDrag.moveBy(const Offset(-170, 0));
      await tester.pump();
      expect(ctrl.progress, greaterThan(0.5));
      expect(
        tester.getTopLeft(find.byKey(const ValueKey<String>('chat-pane'))).dx,
        lessThan(-140.0),
      );
      await rtlDrag.up();
      await tester.pumpAndSettle();
      expect(ctrl.isOpen, isTrue);

      // 4. Reduce motion snaps immediately with zero spring frames.
      await pumpHost(reduceMotion: true);
      ctrl.close();
      await tester.pump();
      expect(ctrl.progress, 0.0);
      ctrl.open();
      await tester.pump();
      expect(ctrl.progress, 1.0);
    },
  );
}
