import 'dart:convert';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/features/chat/composer/composer_add_control.dart';
import 'package:bistre_app/features/chat/composer/composer_slash_commands.dart';
import 'package:bistre_app/features/chat/composer/composer_trigger_menu.dart';
import 'package:bistre_app/features/chat/timeline/committed_tool_steps.dart';
import 'package:bistre_app/features/settings/appearance/shortcuts_settings_view.dart';
import 'package:bistre_app/features/shell/chrome/shortcut_combo.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/settings_fixtures.dart' show sendKeyChord;
import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart' show tapSettled;
import '../support/test_helpers.dart';

void registerPlanModeTests() {
  test('ShortcutCombo refuses bare Tab, Shift+Tab, and Ctrl+Tab and defaults toggle_plan_mode to Ctrl+Shift+P', () {
    final parsed = ShortcutCombo.parse('Ctrl+Shift+P');
    expect(parsed, isA<SingleActivator>());
    final act = parsed!;
    expect(act.trigger, LogicalKeyboardKey.keyP);
    expect(
      (act.shift, act.control, act.meta, act.alt),
      (true, true, false, false),
    );

    final lower = ShortcutCombo.parse('ctrl+shift+p')!;
    expect(lower.trigger, LogicalKeyboardKey.keyP);
    expect((lower.control, lower.shift), (true, true));

    expect(ShortcutCombo.record(LogicalKeyboardKey.tab, shift: true), (
      combo: null,
      refusal: ShortcutRefusal.needsModifier,
    ));
    expect(ShortcutCombo.record(LogicalKeyboardKey.tab), (
      combo: null,
      refusal: ShortcutRefusal.needsModifier,
    ));
    expect(ShortcutCombo.record(LogicalKeyboardKey.tab, control: true), isNull);
    expect(
      ShortcutCombo.record(LogicalKeyboardKey.tab, control: true, shift: true),
      isNull,
    );

    final spec = ShortcutActionSpec.defaults.firstWhere(
      (s) => s.id == 'toggle_plan_mode',
    );
    expect(spec.defaultCombo, 'Ctrl+Shift+P');
    expect(spec.labelKey, L10nKey.shortcutTogglePlanMode);
  });

  testWidgets(
    'Tools popover Act/Plan switch, Ctrl+Shift+P toggle, slash Tab completion, and shortcut customization',
    (t) async {
      await withShell(t, (s) async {
        final ctrl = s.controller;
        expect(ctrl.activeThreadMode, 'act');
        expect(
          find.byKey(const ValueKey('composer_plan_mode_pill')),
          findsNothing,
        );
        String addSemantics() =>
            t.getSemantics(find.byKey(const Key('composer_add_button'))).label;
        expect(addSemantics(), isNot(contains(s.t(L10nKey.modePlan))));

        // Switching Act -> Plan inside Tools sub-panel marks the '+' button with Plan semantics.
        await tapSettled(t, find.byType(ComposerAddControl));
        await tapSettled(t, find.byKey(const Key('composer_add_tools')));
        final modeSwitch = find.byKey(
          const ValueKey('composer_mode_segmented'),
        );
        expect(modeSwitch, findsOneWidget);
        await tapSettled(
          t,
          find.descendant(
            of: modeSwitch,
            matching: find.text(s.t(L10nKey.modePlan)),
          ),
        );
        expect(ctrl.activeThreadMode, 'plan');
        expect(addSemantics(), contains(s.t(L10nKey.modePlan)));
        await t.sendKeyEvent(LogicalKeyboardKey.escape);
        await t.pumpAndSettle();

        // Shift+Tab no longer toggles Plan mode; Ctrl+Shift+P toggles Plan -> Act -> Plan.
        await sendKeyChord(t, const [
          LogicalKeyboardKey.shiftLeft,
        ], LogicalKeyboardKey.tab);
        expect(ctrl.activeThreadMode, 'plan');

        await sendKeyChord(t, const [
          LogicalKeyboardKey.controlLeft,
          LogicalKeyboardKey.shiftLeft,
        ], LogicalKeyboardKey.keyP);
        expect(ctrl.activeThreadMode, 'act');
        expect(addSemantics(), isNot(contains(s.t(L10nKey.modePlan))));

        await sendKeyChord(t, const [
          LogicalKeyboardKey.controlLeft,
          LogicalKeyboardKey.shiftLeft,
        ], LogicalKeyboardKey.keyP);
        expect(ctrl.activeThreadMode, 'plan');
        expect(addSemantics(), contains(s.t(L10nKey.modePlan)));

        // Typing `/` opens trigger menu and bare Tab completes without toggling Plan mode.
        final input = find.descendant(
          of: find.byKey(const Key('composer_input')),
          matching: find.byType(EditableText),
        );
        await t.tap(input);
        await t.enterText(input, '/comp');
        await t.pumpAndSettle();
        expect(find.byType(ComposerTriggerMenu), findsOneWidget);
        await t.sendKeyEvent(LogicalKeyboardKey.tab);
        await t.pumpAndSettle();
        expect(ctrl.activeThreadMode, 'plan');
        expect(find.byType(ComposerTriggerMenu), findsNothing);

        // ShortcutsSettingsView lists toggle_plan_mode and supports rebinding + reset.
        await ctrl.setShortcutBinding('toggle_plan_mode', 'Alt+P');
        expect(ctrl.shortcutFor('toggle_plan_mode'), 'Alt+P');
        ctrl.openSettingsAt(SettingsTab.general, sectionKey: 'shortcuts');
        await t.pumpAndSettle();
        expect(find.byType(ShortcutsSettingsView), findsOneWidget);
        expect(
          find.byKey(const Key('shortcut_row_toggle_plan_mode')),
          findsOneWidget,
        );
        await ctrl.resetShortcuts();
        expect(ctrl.shortcutFor('toggle_plan_mode'), 'Ctrl+Shift+P');
      });
    },
  );

  testWidgets(
    'Compact viewport omits Plan Mode badge and highlights ComposerToolsControl while switching via Tools popover',
    (t) async {
      await withShell(t, layout: ShellLayout.phone, (s) async {
        final ctrl = s.controller;
        String addSemantics() =>
            t.getSemantics(find.byKey(const Key('composer_add_button'))).label;

        expect(ctrl.activeThreadMode, 'act');
        expect(
          find.byKey(const ValueKey('composer_plan_mode_badge')),
          findsNothing,
        );
        expect(addSemantics(), isNot(contains(s.t(L10nKey.modePlan))));

        await ctrl.threadController.setActiveThreadMode('plan');
        await t.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('composer_plan_mode_badge')),
          findsNothing,
        );
        expect(addSemantics(), contains(s.t(L10nKey.modePlan)));

        expect(
          find.byKey(const ValueKey('composer_plan_mode_pill')),
          findsNothing,
        );
        await tapSettled(t, find.byType(ComposerAddControl));
        await tapSettled(t, find.byKey(const Key('composer_add_tools')));
        await tapSettled(
          t,
          find.descendant(
            of: find.byKey(const ValueKey('composer_mode_segmented')),
            matching: find.text(s.t(L10nKey.modeAct)),
          ),
        );
        expect(ctrl.activeThreadMode, 'act');
        await t.sendKeyEvent(LogicalKeyboardKey.escape);
        await t.pumpAndSettle();
        expect(addSemantics(), isNot(contains(s.t(L10nKey.modePlan))));
      });
    },
  );

  testWidgets(
    'exit_plan_mode renders PlanApprovalCard; Revise focuses composer and Approve switches to Act and submits',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final th = gw.seedThread(title: 'Plan session', updatedAtMs: 5000);
      final u = gw.seedNode(
        threadId: th.id,
        role: 'user',
        content: 'Draft a migration plan',
      );
      final a = gw.seedNode(
        threadId: th.id,
        parentId: u.id,
        role: 'assistant',
        content: '',
        meta: {
          'tool_calls': [
            {
              'call_id': 'plan-1',
              'name': 'exit_plan_mode',
              'arguments_json': jsonEncode({
                'title': 'Migration plan',
                'summary': '1. Read schema\n2. Add column',
              }),
            },
          ],
        },
      );
      final toolNode = gw.seedNode(
        threadId: th.id,
        parentId: a.id,
        role: 'tool',
        content: 'Plan presented to the user for approval.',
        meta: {
          'tool_result': {
            'call_id': 'plan-1',
            'name': 'exit_plan_mode',
            'is_error': false,
          },
          'risk_tier': 'tier0_read_only',
        },
      );

      // Verify flat render-row projection directly.
      final proj = await gw.getThreadRenderProjection(
        EngineRenderProjectionRequest(threadId: th.id),
      );
      final planRow = proj.rows.last;
      expect(planRow.kind, 'plan_approval');
      expect(planRow.nodeId, toolNode.id);
      expect(planRow.planTitle, 'Migration plan');
      expect(planRow.planSummary, '1. Read schema\n2. Add column');

      await withShell(t, gw: gw, (s) async {
        final ctrl = s.controller;
        await ctrl.selectThread(th.id);
        await ctrl.threadController.setActiveThreadMode('plan');
        await t.pumpAndSettle();

        expect(ctrl.activeThreadMode, 'plan');
        expect(find.byType(PlanApprovalCard), findsOneWidget);
        expect(find.text('Migration plan'), findsOneWidget);
        expect(find.text('1. Read schema\n2. Add column'), findsOneWidget);

        // Revise keeps Plan mode and focuses the composer EditableText.
        await tapSettled(t, find.byKey(const ValueKey('plan_approval_revise')));
        expect(ctrl.activeThreadMode, 'plan');
        final composerEditable = t.widget<EditableText>(
          find.descendant(
            of: find.byKey(const Key('composer_input')),
            matching: find.byType(EditableText),
          ),
        );
        expect(composerEditable.focusNode.hasFocus, isTrue);

        // Approve switches to Act and submits the execution prompt.
        await tapSettled(
          t,
          find.byKey(const ValueKey('plan_approval_approve')),
        );
        expect(ctrl.activeThreadMode, 'act');
        final sends = gw.callsTo('sendAndStreamReply');
        expect(sends, hasLength(1));
        expect(
          sends.single.named['userContent'],
          s.t(L10nKey.planApprovalExecutePrompt),
        );
      });
    },
  );

  testWidgets(
    'Tools popover owns Act/Plan toggle and trigger menus drop /plan, /act, /build, and @diff',
    (t) async {
      await withShell(t, (s) async {
        final ctrl = s.controller;
        await tapSettled(t, find.byType(ComposerAddControl));
        await tapSettled(t, find.byKey(const Key('composer_add_tools')));
        expect(find.byType(BistreSegmentedControl<String>), findsOneWidget);
        expect(find.text(s.t(L10nKey.chatModeHeading)), findsOneWidget);
        expect(
          find.text(s.t(L10nKey.settingsTrustPresetHeading)),
          findsOneWidget,
        );
        await t.sendKeyEvent(LogicalKeyboardKey.escape);
        await t.pumpAndSettle();

        final input = find.descendant(
          of: find.byKey(const Key('composer_input')),
          matching: find.byType(EditableText),
        );
        await t.tap(input);
        await t.enterText(input, '/');
        await t.pumpAndSettle();
        final slashTokens = t
            .widget<ComposerTriggerMenu>(find.byType(ComposerTriggerMenu))
            .items
            .map((i) => i.token)
            .toList();
        expect(slashTokens, contains('/diff'));
        expect(slashTokens, isNot(contains('/plan')));
        expect(slashTokens, isNot(contains('/act')));
        expect(slashTokens, isNot(contains('/build')));

        await t.enterText(input, '@');
        await t.pumpAndSettle();
        final mentionTokens = t
            .widget<ComposerTriggerMenu>(find.byType(ComposerTriggerMenu))
            .items
            .map((i) => i.token.trim())
            .toList();
        expect(mentionTokens, contains('@mount'));
        for (final realMention in const [
          '@diff',
          '@file:',
          '@memory',
          '@thread:',
          '@mcp:',
        ]) {
          expect(mentionTokens, contains(realMention));
        }

        final tc = TextEditingController();
        addTearDown(tc.dispose);
        for (final cmd in const ['/plan', '/act', '/build']) {
          final handled = await runComposerArgumentCommand(
            text: cmd,
            ctrl: ctrl,
            textController: tc,
            l10n: s.l10n,
            clearSentText: (_) {},
            isMounted: () => true,
          );
          expect(handled, isFalse);
        }
        expect(ctrl.activeThreadMode, 'act');
      });
    },
  );
}
