import 'package:bistre_app/design/motion/folio_top_banner.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/shell/chrome/command_palette.dart';
import 'package:bistre_app/features/shell/chrome/inline_find_bar.dart';
import 'package:bistre_app/features/shell/chrome/inline_title_editor.dart';
import 'package:bistre_app/features/shell/chrome/shortcuts_overlay.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/screen/folio_shell_banners.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

void main() {
  testWidgets(
    'Idle FolioShellScreen mounts zero hidden banners or inline find bars and releases them on dismiss',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Idle Memory Check');
      gw.seedNode(
        threadId: thread.id,
        role: 'assistant',
        content: 'Quiet shell baseline',
      );

      await withShell(t, gw: gw, (s) async {
        expect(find.byType(FolioTopBanner), findsNothing);
        expect(find.byType(FolioConnectivityBanner), findsNothing);
        expect(find.byType(InlineFindBarHost), findsNothing);
        expect(find.byType(InlineFindBar), findsNothing);

        // Open inline find bar, verify mount, then dismiss and verify unmount.
        s.controller.toggleSearchPanel();
        await t.pumpAndSettle();
        expect(find.byType(InlineFindBarHost), findsOneWidget);
        expect(find.byType(InlineFindBar), findsOneWidget);

        s.controller.toggleSearchPanel();
        await t.pumpAndSettle();
        expect(find.byType(InlineFindBarHost), findsNothing);
        expect(find.byType(InlineFindBar), findsNothing);

        // Reduced-motion toggle snaps inline find bar open/closed in 0 ms.
        s.controller.prefs
          ..settings = s.controller.prefs.settings.copyWith(
            reduceMotionOverride: true,
          )
          ..notify();
        s.controller.toggleSearchPanel();
        await t.pump();
        expect(find.byType(InlineFindBar), findsOneWidget);

        s.controller.toggleSearchPanel();
        await t.pump();
        await t.pump();
        expect(find.byType(InlineFindBar), findsNothing);
      });
    },
  );

  testWidgets(
    'Desktop sidebar unmounts when closed and mounts lazily on reopen',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.seedThread(title: 'Lazy Sidebar Check');

      await withShell(t, gw: gw, (s) async {
        expect(find.byType(FolioSidebar), findsOneWidget);
        s.controller.toggleSidebar();
        await t.pumpAndSettle();
        expect(find.byType(FolioSidebar), findsNothing);

        s.controller.toggleSidebar();
        await t.pumpAndSettle();
        expect(find.byType(FolioSidebar), findsOneWidget);
      });
    },
  );

  testWidgets(
    'CommandPaletteHost, ShortcutsOverlayHost, and modal store bindings ignore feed/run streaming ticks',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(ctrl.dispose);
      await ctrl.lifecycleController.bootstrap('/tmp/bistre_shell_narrow_sub');

      var panesListenerTicks = 0;
      var modalListenerTicks = 0;
      void onPanes() => panesListenerTicks++;
      void onModal() => modalListenerTicks++;
      ctrl.stores.panes.addListener(onPanes);
      ctrl.stores.modal.addListener(onModal);
      addTearDown(() {
        ctrl.stores.panes.removeListener(onPanes);
        ctrl.stores.modal.removeListener(onModal);
      });

      await pumpFresh(
        t,
        Stack(
          children: [
            CommandPaletteHost(
              controller: ctrl,
              onTriggerFindInChat: () {},
              onTriggerSearch: () {},
              onToggleSidebar: () {},
            ),
            ShortcutsOverlayHost(
              controller: ctrl,
              onTriggerFindInChat: () {},
              onTriggerSearch: () {},
              onToggleSidebar: () {},
            ),
          ],
        ),
        size: const Size(1280, 800),
      );

      // Simulate streaming token delta notifications on feed and sidebarRun.
      for (var i = 0; i < 20; i++) {
        ctrl.session.notifyFeed();
        ctrl.session.notifySidebarRun();
      }
      await t.pump();
      expect(panesListenerTicks, 0);
      expect(modalListenerTicks, 0);

      // Opening the command palette notifies panes and modal stores.
      ctrl.toggleCommandPalette();
      await t.pumpAndSettle();
      expect(panesListenerTicks, greaterThan(0));
      expect(find.byType(CommandPalette), findsOneWidget);

      ctrl.closeCommandPalette();
      await t.pumpAndSettle();
      expect(find.byType(CommandPalette), findsNothing);
    },
  );

  testWidgets(
    'InlineTitleEditor lazily allocates and cleanly disposes controllers on blur and escape',
    (t) async {
      String? renamed;
      final outsideFocus = FocusNode(debugLabel: 'outside');
      addTearDown(outsideFocus.dispose);

      await pumpFresh(
        t,
        Column(
          children: [
            InlineTitleEditor(
              title: 'Initial Title',
              placeholder: 'Rename chat',
              onRename: (v) => renamed = v,
              displayBuilder: (_, start, focusNode) => GestureDetector(
                onTap: start,
                child: Focus(
                  focusNode: focusNode,
                  child: const InkText.label('Initial Title'),
                ),
              ),
            ),
            Focus(focusNode: outsideFocus, child: const SizedBox(height: 20)),
          ],
        ),
        size: const Size(640, 240),
      );

      expect(find.byType(QuillInput), findsNothing);

      // Enter edit mode, modify title, blur to commit cleanly without errors.
      await t.tap(find.text('Initial Title'));
      await t.pumpAndSettle();
      expect(find.byType(QuillInput), findsOneWidget);
      await t.enterText(find.byType(QuillInput), 'Updated Title');
      outsideFocus.requestFocus();
      await t.pumpAndSettle();

      expect(t.takeException(), isNull);
      expect(renamed, 'Updated Title');
      expect(find.byType(QuillInput), findsNothing);

      // Enter edit mode again and cancel with Escape.
      await t.tap(find.text('Initial Title'));
      await t.pumpAndSettle();
      expect(find.byType(QuillInput), findsOneWidget);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();

      expect(t.takeException(), isNull);
      expect(find.byType(QuillInput), findsNothing);
    },
  );
}
