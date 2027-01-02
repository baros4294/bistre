import 'package:bistre_app/design/primitives/folio_overlay.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';

void main() {
  testWidgets('openSettings dismisses global search so back button responds', (
    tester,
  ) async {
    final h = await ShellHarness.pump(tester);
    addTearDown(h.dispose);

    h.controller.settingsController.openGlobalSearch();
    await tester.pumpAndSettle();
    expect(h.controller.prefs.globalSearchOpen, isTrue);

    h.controller.settingsController.openSettings();
    await tester.pumpAndSettle();
    expect(h.controller.settingsOpen, isTrue);
    expect(h.controller.prefs.globalSearchOpen, isFalse);

    await tester.tap(find.text(h.l10n.t(L10nKey.settingsBackToChat)));
    await tester.pumpAndSettle();
    expect(h.controller.settingsOpen, isFalse);
  });

  testWidgets('openSettings dismisses pinned panel so back button responds', (
    tester,
  ) async {
    final h = await ShellHarness.pump(tester);
    addTearDown(h.dispose);

    h.controller.settingsController.togglePinnedPanel();
    await tester.pumpAndSettle();
    expect(h.controller.pinnedPanelOpen, isTrue);

    h.controller.settingsController.openSettings();
    await tester.pumpAndSettle();
    expect(h.controller.settingsOpen, isTrue);
    expect(h.controller.pinnedPanelOpen, isFalse);

    await tester.tap(find.text(h.l10n.t(L10nKey.settingsBackToChat)));
    await tester.pumpAndSettle();
    expect(h.controller.settingsOpen, isFalse);
  });

  testWidgets('openSettings dismisses rewind menu so back button responds', (
    tester,
  ) async {
    final h = await ShellHarness.pump(tester);
    addTearDown(h.dispose);

    h.controller.settingsController.openRewindMenu();
    await tester.pumpAndSettle();
    expect(h.controller.settingsController.rewindMenuOpen, isTrue);

    h.controller.settingsController.openSettings();
    await tester.pumpAndSettle();
    expect(h.controller.settingsOpen, isTrue);
    expect(h.controller.settingsController.rewindMenuOpen, isFalse);

    await tester.tap(find.text(h.l10n.t(L10nKey.settingsBackToChat)));
    await tester.pumpAndSettle();
    expect(h.controller.settingsOpen, isFalse);
  });

  testWidgets('FolioOverlayFade completes hide when TickerMode disables', (
    tester,
  ) async {
    final ctrl = FolioOverlayController();
    addTearDown(ctrl.dispose);
    final tickers = ValueNotifier<bool>(true);
    addTearDown(tickers.dispose);

    await tester.pumpWidget(
      BistreTheme(
        data: BistreThemeData.warmDark,
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: Overlay(
            initialEntries: [
              OverlayEntry(
                builder: (_) => ValueListenableBuilder<bool>(
                  valueListenable: tickers,
                  builder: (_, enabled, _) => TickerMode(
                    enabled: enabled,
                    child: FolioOverlay(
                      controller: ctrl,
                      overlayBuilder: (_) => const Text('overlay_body'),
                      child: const Text('anchor_body'),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );

    ctrl.show();
    await tester.pumpAndSettle();
    expect(ctrl.isShowing, isTrue);
    expect(find.text('overlay_body'), findsOneWidget);

    ctrl.hide();
    tickers.value = false;
    await tester.pump();
    await tester.pump();

    expect(ctrl.isShowing, isFalse);
    expect(ctrl.mountedListenable.value, isFalse);
    expect(find.text('overlay_body'), findsNothing);
  });
}
