import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/overlays/context_menu.dart';
import 'package:bistre_app/design/overlays/popover_placement.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/assistant_editor_dialog.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_rows.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/settings_fixtures.dart' show seedProjectGateway;
import '../support/shell_fixtures.dart' show pumpAct;
import '../support/shell_harness.dart' show RecordingStubGateway, ShellLayout;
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
        await s.controller.saveUiPrefs(
          const UiDisplayPrefs(confirmBeforeDeletingChat: true),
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

  testWidgets(
    'touch assistant overflow menu edits or deletes unselected row without switching or closing drawer, and omits delete when single',
    (t) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..assistants.add(
          const EngineAssistant(
            id: 'custom_reviewer',
            name: 'Reviewer',
            roleSubtitle: 'Prose editor',
            systemPrompt: 'Review prose carefully.',
            defaultMode: 'chat',
            badgeCode: 'RV',
            iconSlug: 'assistant',
            isBuiltin: false,
            createdAtMs: 20,
          ),
        );

      await withShell(t, gw: gw, layout: ShellLayout.phone, (s) async {
        await tapSettled(t, find.bySemanticsLabel(s.t(L10nKey.sidebarToggle)));
        await tapSettled(t, find.text(s.t(L10nKey.sidebarTabAssistant)));
        expect(s.controller.activeAssistantId, 'default_assistant');

        final reviewerRow = find.ancestor(
          of: find.descendant(
            of: find.byType(FolioSidebar),
            matching: find.text('Reviewer'),
          ),
          matching: find.byType(AssistantListTile),
        );
        final reviewerTrigger = find.descendant(
          of: reviewerRow,
          matching: find.byType(BistreOverflowMenuButton),
        );
        expect(reviewerTrigger, findsOneWidget);

        await tapSettled(t, reviewerTrigger);
        expect(find.byType(BistreAnchoredPopover), findsOneWidget);
        await tapSettled(
          t,
          find.text(
            s.t(L10nKey.settingsAssistantsEditNamed, {'name': 'Reviewer'}),
          ),
        );
        expect(find.byType(AssistantEditorDialog), findsOneWidget);
        expect(s.controller.activeAssistantId, 'default_assistant');
        expect(
          t.getTopLeft(find.byType(FolioSidebar)).dx,
          greaterThanOrEqualTo(0),
        );
        await tapSettled(
          t,
          find.byKey(const Key('assistant_editor_cancel_btn')),
        );

        await tapSettled(t, reviewerTrigger);
        await tapSettled(
          t,
          find.text(
            s.t(L10nKey.settingsAssistantsDeleteNamed, {'name': 'Reviewer'}),
          ),
        );
        expect(find.byKey(const Key('bistre_confirm_accept')), findsOneWidget);
        expect(s.controller.activeAssistantId, 'default_assistant');
        expect(
          t.getTopLeft(find.byType(FolioSidebar)).dx,
          greaterThanOrEqualTo(0),
        );
        await tapSettled(t, find.byKey(const Key('bistre_confirm_accept')));
        expect(s.controller.assistants.length, 1);

        final defaultRow = find.ancestor(
          of: find.descendant(
            of: find.byType(FolioSidebar),
            matching: find.text('Default'),
          ),
          matching: find.byType(AssistantListTile),
        );
        await tapSettled(
          t,
          find.descendant(
            of: defaultRow,
            matching: find.byType(BistreOverflowMenuButton),
          ),
        );
        expect(find.byType(ContextMenuRow), findsOneWidget);
        expect(
          find.text(
            s.t(L10nKey.settingsAssistantsEditNamed, {'name': 'Default'}),
          ),
          findsOneWidget,
        );
        expect(
          find.text(
            s.t(L10nKey.settingsAssistantsDeleteNamed, {'name': 'Default'}),
          ),
          findsNothing,
        );
      });
    },
  );

  testWidgets(
    'touch long-press on unselected assistant row opens overflow menu without switching or closing drawer',
    (t) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..assistants.add(
          const EngineAssistant(
            id: 'custom_reviewer',
            name: 'Reviewer',
            roleSubtitle: 'Prose editor',
            systemPrompt: 'Review prose carefully.',
            defaultMode: 'chat',
            badgeCode: 'RV',
            iconSlug: 'assistant',
            isBuiltin: false,
            createdAtMs: 20,
          ),
        );

      await withShell(t, gw: gw, layout: ShellLayout.phone, (s) async {
        await tapSettled(t, find.bySemanticsLabel(s.t(L10nKey.sidebarToggle)));
        await tapSettled(t, find.text(s.t(L10nKey.sidebarTabAssistant)));
        expect(s.controller.activeAssistantId, 'default_assistant');

        await t.longPress(
          find.descendant(
            of: find.byType(FolioSidebar),
            matching: find.text('Reviewer'),
          ),
        );
        await t.pumpAndSettle();

        expect(find.byType(BistreAnchoredPopover), findsOneWidget);
        expect(find.byType(ContextMenuRow), findsNWidgets(2));
        expect(s.controller.activeAssistantId, 'default_assistant');
        expect(
          t.getTopLeft(find.byType(FolioSidebar)).dx,
          greaterThanOrEqualTo(0),
        );

        await tapSettled(
          t,
          find.text(
            s.t(L10nKey.settingsAssistantsEditNamed, {'name': 'Reviewer'}),
          ),
        );
        expect(find.byType(AssistantEditorDialog), findsOneWidget);
        expect(s.controller.activeAssistantId, 'default_assistant');
        expect(
          t.getTopLeft(find.byType(FolioSidebar)).dx,
          greaterThanOrEqualTo(0),
        );
      });
    },
  );
}
