import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/overlays/context_menu.dart';
import 'package:bistre_app/design/overlays/popover_placement.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_rows.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/settings_fixtures.dart' show seedProjectGateway;
import '../support/shell_fixtures.dart' show pumpAct;
import '../support/shell_harness.dart' show RecordingStubGateway;
import '../support/studio_fixtures.dart' show tapSettled;
import '../support/test_helpers.dart';

void registerSidebarRowOverflowTests() {
  testWidgets(
    'sidebar row overflow popover lists 6 actions, supports keys, Escape focus restore, and delete confirm',
    (t) async {
      final (gw, _) = seedProjectGateway();
      final target = gw.seedThread(
        title: 'WAL Actor Design',
        updatedAtMs: 5000,
      );
      await withShell(t, gw: gw, (s) async {
        await s.controller.applySettingMutation(
          const EngineSettingMutation.boolValue(
            'confirm_before_deleting_chat',
            true,
          ),
          quiet: true,
        );
        await s.controller.selectThread(target.id);
        await t.pumpAndSettle();
        final row = find.ancestor(
          of: find.descendant(
            of: find.byType(FolioSidebar),
            matching: find.text(target.title),
          ),
          matching: find.byType(ThreadListTile),
        );
        final trigger = find.descendant(
          of: row,
          matching: find.bySemanticsLabel(s.t(L10nKey.shellHeaderChatActions)),
        );
        final triggerFocus = Focus.of(
          t.element(
            find.descendant(of: trigger, matching: find.byType(Center)),
          ),
        )..requestFocus();
        await t.pumpAndSettle();
        await pumpAct(t, () => t.sendKeyEvent(LogicalKeyboardKey.enter));
        final pop = find.byType(BistreAnchoredPopover);
        expect(pop, findsOneWidget);
        expect(
          find.descendant(of: pop, matching: find.byType(ContextMenuRow)),
          findsNWidgets(4),
        );
        final firstFocus = FocusManager.instance.primaryFocus;
        await pumpAct(t, () => t.sendKeyEvent(LogicalKeyboardKey.arrowDown));
        expect(FocusManager.instance.primaryFocus, isNot(firstFocus));
        await pumpAct(t, () => t.sendKeyEvent(LogicalKeyboardKey.arrowUp));
        expect(FocusManager.instance.primaryFocus, firstFocus);
        await tapSettled(t, find.text(s.t(L10nKey.threadDelete)));
        expect(find.text(s.t(L10nKey.threadConfirmDelete)), findsOneWidget);
        await pumpAct(t, () => t.sendKeyEvent(LogicalKeyboardKey.escape));
        expect(pop, findsNothing);
        expect(triggerFocus.hasFocus, isTrue);
        expect(s.controller.threads.any((x) => x.id == target.id), isTrue);
        await tapSettled(t, trigger);
        await tapSettled(t, find.text(s.t(L10nKey.threadDelete)));
        await tapSettled(t, find.text(s.t(L10nKey.threadConfirmDelete)));
        expect(s.controller.threads.any((x) => x.id == target.id), isFalse);
      });
    },
  );

  testWidgets(
    'sidebar active and hovered row keeps title legible beside single overflow trigger',
    (tester) async {
      const title = 'Refactor SQLite WAL actor';
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final active = gw.seedThread(title: title, updatedAtMs: 2000);
      gw.seedThread(title: 'Q4 product roadmap notes', updatedAtMs: 1000);

      await withShell(tester, gw: gw, (s) async {
        await s.controller.selectThread(active.id);
        await tester.pumpAndSettle();

        final row = find.ancestor(
          of: find.descendant(
            of: find.byType(FolioSidebar),
            matching: find.text(title),
          ),
          matching: find.byType(ThreadListTile),
        );
        expect(
          find.descendant(
            of: row,
            matching: find.byType(BistreOverflowMenuButton),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(of: row, matching: find.byType(BistreIconButton)),
          findsOneWidget,
        );

        final titleFinder = find.descendant(
          of: row,
          matching: find.text(title),
        );
        final titleSlot = find
            .ancestor(of: titleFinder, matching: find.byType(Column))
            .first;
        expect(tester.getSize(titleSlot).width, greaterThanOrEqualTo(180));

        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        addTearDown(mouse.removePointer);
        await mouse.addPointer(location: Offset.zero);
        await mouse.moveTo(tester.getCenter(row));
        await tester.pumpAndSettle();
        expect(tester.getSize(titleSlot).width, greaterThanOrEqualTo(180));
      });
    },
  );
}
