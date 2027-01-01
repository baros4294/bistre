import 'package:bistre_app/app/listenable_selector.dart';
import 'package:bistre_app/design/motion/sidebar_drawer_host.dart';
import 'package:bistre_app/design/primitives/bistre_icon_button.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/shell/chrome/chat_header_actions.dart';
import 'package:bistre_app/features/shell/chrome/command_palette.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/screen/shell_layout_state.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_controls.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';

void main() {
  group('Shell Escape priority', () {
    test('resolveShellEscapeAction dismisses modal before mobile drawer', () {
      expect(
        resolveShellEscapeAction(
          hasAnchoredPopover: false,
          settingsOpen: false,
          hasSettingsSubpage: false,
          hasActiveModal: true,
          mobileDrawerOpen: true,
        ),
        ShellBackAction.dismissModal,
      );
      expect(
        resolveShellEscapeAction(
          hasAnchoredPopover: false,
          settingsOpen: false,
          hasSettingsSubpage: false,
          hasActiveModal: false,
          mobileDrawerOpen: true,
        ),
        ShellBackAction.closeMobileDrawer,
      );
    });

    test('SidebarDeleteConfirmMode transitions to browse on Escape', () {
      const mode = SidebarDeleteConfirmMode('thread-1');
      final (next, handled) = mode.handleEscape();
      expect(handled, isTrue);
      expect(next, isA<SidebarBrowseMode>());
    });

    test('ShellTrailingWorkbench implements value equality', () {
      var docked = true;
      final a = ShellTrailingWorkbench(docked: docked);
      final b = ShellTrailingWorkbench(docked: docked);
      docked = false;
      final c = ShellTrailingWorkbench(docked: docked);
      expect(identical(a, b), isFalse);
      expect(a == b, isTrue);
      expect(a.hashCode, b.hashCode);
      expect(a == c, isFalse);
      expect(const ShellTrailingNone() == const ShellTrailingNone(), isTrue);
    });
  });

  group('Shell Escape widgets', () {
    testWidgets('compact viewport Escape closes modal before mobile drawer', (
      tester,
    ) async {
      final h = await ShellHarness.pump(tester, layout: ShellLayout.phone);
      addTearDown(h.dispose);
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(find.byType(InteractiveSidebarHost), findsOneWidget);

      final toggleBtn = find.byWidgetPredicate(
        (w) =>
            w is BistreIconButton &&
            w.semanticsLabel == h.t(L10nKey.sidebarToggle),
      );
      await tester.tap(toggleBtn.first);
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(find.byType(FolioSidebar), findsOneWidget);

      h.controller.settingsController.toggleCommandPalette();
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(h.controller.commandPaletteOpen, isTrue);
      expect(find.byType(CommandPalette), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(h.controller.commandPaletteOpen, isFalse);
      expect(find.byType(FolioSidebar), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(find.byType(FolioSidebar), findsNothing);

      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
    });

    testWidgets('ListenableSelector skips unrelated panes notifications', (
      tester,
    ) async {
      final h = await ShellHarness.pump(tester);
      addTearDown(h.dispose);
      h.controller.settingsController.toggleWorkbench();
      await tester.pumpAndSettle(const Duration(milliseconds: 250));

      var builds = 0;
      await pumpThemed(
        tester,
        ListenableSelector<(ShellTrailingPanel, bool)>(
          listenable: h.controller.stores.panes,
          selector: () {
            final snap = ShellLayoutSnapshot.resolve(
              controller: h.controller,
              isWide: true,
              canDockInspector: true,
            );
            return (snap.trailingPanel, snap.reduceMotion);
          },
          builder: (_, state, _) {
            builds++;
            return SizedBox(width: state.$1.isDocked ? 10 : 5);
          },
        ),
      );
      expect(builds, 1);

      h.controller.settingsController.setWorkbenchTab(WorkbenchTab.files);
      await tester.pump();
      expect(builds, 1);

      h.controller.settingsController.toggleWorkbench();
      await tester.pump();
      expect(builds, 2);

      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
    });

    testWidgets('desktop tooltips reflect custom or unbound shortcuts', (
      tester,
    ) async {
      final h = await ShellHarness.pump(tester);
      addTearDown(h.dispose);

      await h.controller.settingsController.setShortcutBinding(
        'sidebar',
        'Alt+Shift+B',
      );
      await h.controller.settingsController.setShortcutBinding(
        'new_chat',
        'Alt+Shift+N',
      );
      await tester.pumpAndSettle(const Duration(milliseconds: 250));

      BistreIconButton findButton(String label) =>
          tester.widget<BistreIconButton>(
            find
                .byWidgetPredicate(
                  (w) => w is BistreIconButton && w.semanticsLabel == label,
                )
                .first,
          );

      final toggleLabel = h.t(L10nKey.sidebarToggle);
      final newChatLabel = h.t(L10nKey.sidebarNewFolio);
      expect(findButton(toggleLabel).tooltip, contains('Alt+Shift+B'));
      expect(findButton(newChatLabel).tooltip, contains('Alt+Shift+N'));
      expect(formatHeaderTooltip(h.l10n, toggleLabel, ''), toggleLabel);

      await pumpThemed(
        tester,
        Builder(
          builder: (ctx) => buildSidebarBrandHeader(
            ctx,
            BistreTheme.of(ctx),
            BistreLocalizations.of(ctx),
            onNewChat: () {},
          ),
        ),
      );
      expect(findButton(newChatLabel).tooltip, newChatLabel);

      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
    });
  });
}
