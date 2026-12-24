import 'dart:convert';

import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/features/chat/composer/composer_phone_controls.dart';
import 'package:bistre_app/features/chat/composer/composer_slash_commands.dart';
import 'package:bistre_app/features/chat/composer/composer_tools_control.dart';
import 'package:bistre_app/features/chat/composer/composer_trigger_menu.dart';
import 'package:bistre_app/features/chat/timeline/committed_tool_steps.dart';
import 'package:bistre_app/features/chat/timeline/turn_timeline.dart';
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
  test('ShortcutCombo supports Shift+Tab, refuses bare Tab and Ctrl+Tab', () {
    final parsed = ShortcutCombo.parse('Shift+Tab');
    expect(parsed, isA<SingleActivator>());
    final act = parsed!;
    expect(act.trigger, LogicalKeyboardKey.tab);
    expect(
      (act.shift, act.control, act.meta, act.alt),
      (true, false, false, false),
    );

    final lower = ShortcutCombo.parse('shift+tab')!;
    expect(lower.trigger, LogicalKeyboardKey.tab);
    expect(lower.shift, isTrue);

    expect(ShortcutCombo.record(LogicalKeyboardKey.tab, shift: true), (
      combo: 'Shift+Tab',
      refusal: null,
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
    expect(spec.defaultCombo, 'Shift+Tab');
    expect(spec.labelKey, L10nKey.shortcutTogglePlanMode);
  });

  testWidgets(
    'Desktop Plan Mode pill, Shift+Tab toggle, slash Tab completion, and shortcut customization',
    (t) async {
      await withShell(t, (s) async {
        final ctrl = s.controller;
        expect(ctrl.activeThreadMode, 'act');

        final pillFinder = find.byKey(
          const ValueKey('composer_plan_mode_pill'),
        );
        expect(pillFinder, findsOneWidget);
        ComposerGhostChip toolsChip() => t.widget<ComposerGhostChip>(
          find.descendant(
            of: find.byType(ComposerToolsControl),
            matching: find.byType(ComposerGhostChip),
          ),
        );
        expect(toolsChip().active, isFalse);

        // Clicking pill toggles Act -> Plan without lighting up Tools dot.
        await tapSettled(t, pillFinder);
        expect(ctrl.activeThreadMode, 'plan');
        expect(toolsChip().active, isFalse);
        expect(
          find.descendant(
            of: pillFinder,
            matching: find.text(s.t(L10nKey.modePlan)),
          ),
          findsOneWidget,
        );

        // Shift+Tab toggles Plan -> Act -> Plan.
        await sendKeyChord(t, const [
          LogicalKeyboardKey.shiftLeft,
        ], LogicalKeyboardKey.tab);
        expect(ctrl.activeThreadMode, 'act');

        await sendKeyChord(t, const [
          LogicalKeyboardKey.shiftLeft,
        ], LogicalKeyboardKey.tab);
        expect(ctrl.activeThreadMode, 'plan');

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
        await ctrl.setShortcutBinding('toggle_plan_mode', 'Ctrl+Shift+P');
        expect(ctrl.shortcutFor('toggle_plan_mode'), 'Ctrl+Shift+P');
        ctrl.openSettingsAt(SettingsTab.general, sectionKey: 'shortcuts');
        await t.pumpAndSettle();
        expect(find.byType(ShortcutsSettingsView), findsOneWidget);
        expect(
          find.byKey(const Key('shortcut_row_toggle_plan_mode')),
          findsOneWidget,
        );
        await ctrl.resetShortcuts();
        expect(ctrl.shortcutFor('toggle_plan_mode'), 'Shift+Tab');
      });
    },
  );

  testWidgets(
    'Compact viewport renders distinct Plan Mode badge without marking ComposerTrayToggle',
    (t) async {
      await withShell(t, layout: ShellLayout.phone, (s) async {
        final ctrl = s.controller;
        final badge = find.byKey(const ValueKey('composer_plan_mode_badge'));
        ComposerTrayToggle toggle() =>
            t.widget<ComposerTrayToggle>(find.byType(ComposerTrayToggle));

        expect(ctrl.activeThreadMode, 'act');
        expect(badge, findsNothing);
        expect(toggle().marked, isFalse);

        await ctrl.setActiveThreadMode('plan');
        await t.pumpAndSettle();
        expect(badge, findsOneWidget);
        expect(
          find.descendant(
            of: badge,
            matching: find.text(s.t(L10nKey.modePlan)),
          ),
          findsOneWidget,
        );
        expect(toggle().marked, isFalse);

        // Tapping the compact Plan badge toggles back to Act and hides the badge.
        await tapSettled(t, badge);
        expect(ctrl.activeThreadMode, 'act');
        expect(badge, findsNothing);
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

      // Verify timeline parser & grouping directly.
      final nodes = [u, a, toolNode];
      final parsed = planApprovalOf(nodes, 2);
      expect(parsed?.title, 'Migration plan');
      expect(parsed?.summary, '1. Read schema\n2. Add column');
      expect(isStandaloneToolCard(nodes, 2), isTrue);
      final grouped = groupVisibleNodes(
        nodes,
        isStreaming: false,
        showThinkingCards: true,
        showToolCards: true,
      );
      expect(grouped.entries.last, isA<SingleNodeFeedEntry>());
      expect(
        (grouped.entries.last as SingleNodeFeedEntry).node.id,
        toolNode.id,
      );

      await withShell(t, gw: gw, (s) async {
        final ctrl = s.controller;
        await ctrl.selectThread(th.id);
        await ctrl.setActiveThreadMode('plan');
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
    'Tools popover omits Act/Plan toggle and trigger menus drop /plan, /act, /build, and @diff',
    (t) async {
      await withShell(t, (s) async {
        final ctrl = s.controller;
        await tapSettled(t, find.byType(ComposerToolsControl));
        expect(find.byType(BistreSegmentedControl<String>), findsNothing);
        expect(find.text(s.t(L10nKey.chatPersistentMode)), findsNothing);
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
        for (final dead in const [
          '@diff',
          '@file',
          '@memory',
          '@thread',
          '@mcp',
        ]) {
          expect(mentionTokens, isNot(contains(dead)));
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
