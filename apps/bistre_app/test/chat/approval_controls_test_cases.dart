import 'dart:convert';
import 'dart:ui' show Tristate;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_interactive.dart';
import 'package:bistre_app/design/primitives/bistre_live_status.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/timeline/activity_timeline_rows.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/ota_fixtures.dart';
import '../support/settings_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

/// Interactive tool approval card tests (prefix allowlist, focus traversal,
/// scoped modifier shortcuts, and accessibility semantics).
void registerApprovalControlsTests() {
  Future<String> emitShell(
    ShellHarness s, {
    String callId = 'call_shell_1',
    String command = 'cargo test --workspace',
    String? prefix,
  }) async {
    final tid = s.controller.activeThread!.id;
    s.gateway
      ..emit(RunStartedEvent(threadId: tid, nodeId: 'reply-live'))
      ..emit(
        ToolApprovalRequestedEvent(
          threadId: tid,
          runId: 'run-9',
          callId: callId,
          toolName: 'shell',
          argumentsJson: jsonEncode({'command': command}),
          riskTier: 'tier2_destructive',
          allowlistPrefix: prefix,
        ),
      );
    await pumpFrames(s.tester, 4);
    return tid;
  }

  Finder buttonByLabel(String label) {
    final engraved = find.widgetWithText(EngravedButton, label);
    if (engraved.evaluate().isNotEmpty) return engraved;
    return find.widgetWithText(BistreInteractive, label);
  }

  Finder scopeToggle() => find.byKey(const Key('tool_approval_scope_trigger'));

  FocusNode focusNodeOfFinder(WidgetTester t, Finder root) {
    final focusable = find.descendant(
      of: root,
      matching: find.byType(FocusableActionDetector),
    );
    return Focus.of(
      t.element(
        find.descendant(
          of: focusable.first,
          matching: find.byType(GestureDetector),
        ),
      ),
    );
  }

  FocusNode focusNodeOfButton(WidgetTester t, String label) =>
      focusNodeOfFinder(t, buttonByLabel(label));

  SemanticsNode buttonSemanticsOf(WidgetTester t, Finder btn) {
    final matches = find.descendant(
      of: btn,
      matching: find.byWidgetPredicate(
        (w) => w is Semantics && (w.properties.button ?? false),
      ),
      matchRoot: true,
    );
    return t.getSemantics(matches.first);
  }

  testWidgets('Always allow prefix button renders only for eligible shell', (
    t,
  ) async {
    await withShell(t, (s) async {
      final tid = await emitShell(s, prefix: 'cargo test');
      final lbl = s.l10n.t(L10nKey.toolAlwaysAllowPrefix, {
        'prefix': 'cargo test',
      });
      await t.tap(scopeToggle());
      await pumpFrames(t, 4);
      expect(find.text(lbl), findsOneWidget);
      await t.tap(find.text(lbl));
      await pumpFrames(t, 4);
      expect(s.gateway.callsTo('respondToolApproval').single.args, {
        'threadId': tid,
        'runId': 'run-9',
        'callId': 'call_shell_1',
        'decision': 'approve_once',
        'feedback': null,
        'saveAllowlist': true,
      });
    });
    await withShell(t, (s) async {
      await emitShell(s, callId: 'call_pipe', command: 'cargo test | tee out');
      await t.tap(scopeToggle());
      await pumpFrames(t, 4);
      expect(find.textContaining('Always allow'), findsNothing);
    });
  });

  testWidgets('Tab and Shift+Tab traverse approval buttons without hijacking', (
    t,
  ) async {
    await withShell(t, (s) async {
      await emitShell(s, prefix: 'cargo test');
      final approveOnceNode = focusNodeOfButton(
        t,
        s.t(L10nKey.toolApproveOnce),
      );
      final scopeToggleNode = focusNodeOfFinder(t, scopeToggle());
      approveOnceNode.requestFocus();
      await pumpFrames(t, 2);
      expect(approveOnceNode.hasFocus, isTrue);

      await t.sendKeyEvent(LogicalKeyboardKey.tab);
      await pumpFrames(t, 2);
      expect(scopeToggleNode.hasFocus, isTrue);
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is QuillInput &&
              w.placeholder == s.t(L10nKey.toolFeedbackPlaceholder),
        ),
        findsNothing,
      );

      await t.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await t.sendKeyEvent(LogicalKeyboardKey.tab);
      await t.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await pumpFrames(t, 2);
      expect(approveOnceNode.hasFocus, isTrue);
      expect(s.gateway.callsTo('respondToolApproval'), isEmpty);
    });
  });

  testWidgets('Enter activates focused Deny or Stop without approving', (
    t,
  ) async {
    for (final (key, want) in [
      (L10nKey.toolDeny, 'deny'),
      (L10nKey.toolStop, 'stop'),
    ]) {
      await withShell(t, (s) async {
        await emitShell(s, prefix: 'cargo test');
        final node = focusNodeOfButton(t, s.t(key));
        node.requestFocus();
        await pumpFrames(t, 2);
        expect(node.hasFocus, isTrue);
        await t.sendKeyEvent(LogicalKeyboardKey.enter);
        await pumpFrames(t, 4);
        expect(
          s.gateway.callsTo('respondToolApproval').single.args['decision'],
          want,
        );
      });
    }
  });

  testWidgets('Comment toggle exposes expanded state and sends feedback', (
    t,
  ) async {
    final handle = t.ensureSemantics();
    try {
      await withShell(t, (s) async {
        final tid = await emitShell(s, prefix: 'cargo test');
        final commentBtn = buttonByLabel(s.t(L10nKey.toolComment));
        expect(
          buttonSemanticsOf(
            t,
            commentBtn,
          ).getSemanticsData().flagsCollection.isExpanded,
          Tristate.isFalse,
        );

        await t.tap(commentBtn);
        await pumpFrames(t, 6);
        expect(
          buttonSemanticsOf(
            t,
            commentBtn,
          ).getSemanticsData().flagsCollection.isExpanded,
          Tristate.isTrue,
        );
        final input = find.byWidgetPredicate(
          (w) =>
              w is QuillInput &&
              w.placeholder == s.t(L10nKey.toolFeedbackPlaceholder),
        );
        expect(input, findsOneWidget);
        await t.enterText(input, 'Use --lib only');
        await t.sendKeyEvent(LogicalKeyboardKey.escape);
        await pumpFrames(t, 4);
        expect(s.gateway.callsTo('respondToolApproval'), isEmpty);

        await t.tap(find.text(s.t(L10nKey.toolDenyWithNote)));
        await pumpFrames(t, 4);
        expect(s.gateway.callsTo('respondToolApproval').single.args, {
          'threadId': tid,
          'runId': 'run-9',
          'callId': 'call_shell_1',
          'decision': 'deny',
          'feedback': 'Use --lib only',
          'saveAllowlist': false,
        });
      });
    } finally {
      handle.dispose();
    }
  });

  testWidgets(
    'Approval shortcuts live in tooltips and pending row is liveRegion',
    (t) async {
      final handle = t.ensureSemantics();
      try {
        await withShell(t, (s) async {
          await emitShell(s, prefix: 'cargo test');
          final onceBtn = buttonByLabel(s.t(L10nKey.toolApproveOnce));
          expect(find.text('Ctrl+Enter'), findsNothing);
          expect(find.text('Ctrl+Shift+Enter'), findsNothing);
          final onceLabel = buttonSemanticsOf(t, onceBtn).label;
          expect(onceLabel, contains(s.t(L10nKey.toolApproveOnce)));
          expect(onceLabel, isNot(contains('Ctrl+Enter')));

          await t.tap(scopeToggle());
          await pumpFrames(t, 4);
          final chatBtn = buttonByLabel(s.t(L10nKey.toolApproveChat));
          final chatLabel = buttonSemanticsOf(t, chatBtn).label;
          expect(chatLabel, contains(s.t(L10nKey.toolApproveChat)));
          expect(chatLabel, isNot(contains('Ctrl+Shift+Enter')));

          final liveFinder = find.descendant(
            of: find.byType(ToolTimelineRow),
            matching: find.byType(BistreLiveStatus),
          );
          expect(liveFinder, findsOneWidget);
          final liveData = t.getSemantics(liveFinder).getSemanticsData();
          expect(liveData.flagsCollection.isLiveRegion, isTrue);
          expect(
            liveData.label,
            contains(s.t(L10nKey.subagentStatusAwaitingApproval)),
          );
        });
      } finally {
        handle.dispose();
      }
    },
  );

  testWidgets('Focus-scoped Ctrl+Enter shortcuts ignore composer input', (
    t,
  ) async {
    for (final (shift, want) in [
      (false, 'approve_once'),
      (true, 'approve_for_thread'),
    ]) {
      await withShell(t, (s) async {
        await emitShell(s, prefix: 'cargo test');
        focusNodeOfButton(t, s.t(L10nKey.toolApproveOnce)).requestFocus();
        await pumpFrames(t, 2);
        await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        if (shift) await t.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await t.sendKeyEvent(LogicalKeyboardKey.enter);
        if (shift) await t.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await pumpFrames(t, 4);
        expect(
          s.gateway.callsTo('respondToolApproval').single.args['decision'],
          want,
        );
      });
    }

    await withShell(t, (s) async {
      await emitShell(s, prefix: 'cargo test');
      await t.tap(find.byType(EditableText).first);
      await pumpFrames(t, 4);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await t.sendKeyEvent(LogicalKeyboardKey.tab);
      await pumpFrames(t, 6);
      expect(s.gateway.callsTo('respondToolApproval'), isEmpty);
    });
  });

  testWidgets(
    'Steering note updates labels, Enter does not deny, and all decisions forward feedback',
    (t) async {
      final cases = <(L10nKey?, String?, bool, String, bool)>[
        (L10nKey.toolApproveWithNote, null, false, 'approve_once', false),
        (L10nKey.toolApproveChat, null, true, 'approve_for_thread', false),
        (null, 'cargo test', true, 'approve_once', true),
        (L10nKey.toolStopWithNote, null, false, 'stop', false),
      ];
      for (final (key, prefixLbl, inMenu, wantDecision, wantAllow) in cases) {
        await withShell(t, (s) async {
          final tid = await emitShell(s, prefix: 'cargo test');
          await t.tap(find.text(s.t(L10nKey.toolComment)));
          await pumpFrames(t, 4);
          final input = find.byWidgetPredicate(
            (w) =>
                w is QuillInput &&
                w.placeholder == s.t(L10nKey.toolFeedbackPlaceholder),
          );
          await t.enterText(input, '  Check edge cases next  ');
          await pumpFrames(t, 4);
          expect(find.text(s.t(L10nKey.toolApproveWithNote)), findsOneWidget);
          expect(find.text(s.t(L10nKey.toolDenyWithNote)), findsOneWidget);
          expect(find.text(s.t(L10nKey.toolStopWithNote)), findsOneWidget);
          await t.sendKeyEvent(LogicalKeyboardKey.enter);
          await pumpFrames(t, 4);
          expect(s.gateway.callsTo('respondToolApproval'), isEmpty);
          if (inMenu) {
            await t.tap(scopeToggle());
            await pumpFrames(t, 4);
          }
          final label = key != null
              ? s.t(key)
              : s.l10n.t(L10nKey.toolAlwaysAllowPrefix, {'prefix': prefixLbl});
          await t.tap(find.text(label));
          await pumpFrames(t, 4);
          expect(s.gateway.callsTo('respondToolApproval').single.args, {
            'threadId': tid,
            'runId': 'run-9',
            'callId': 'call_shell_1',
            'decision': wantDecision,
            'feedback': 'Check edge cases next',
            'saveAllowlist': wantAllow,
          });
        });
      }
    },
  );

  testWidgets(
    'Ctrl/Cmd+Enter and Ctrl/Cmd+Shift+Enter submit steering comments while plain Enter keeps editing',
    (t) async {
      final cases =
          <(LogicalKeyboardKey, bool, String, String, double, String)>[
            (
              LogicalKeyboardKey.controlLeft,
              false,
              'approve_once',
              'en',
              1.0,
              'light',
            ),
            (
              LogicalKeyboardKey.metaLeft,
              false,
              'approve_once',
              'en',
              2.0,
              'light',
            ),
            (
              LogicalKeyboardKey.controlLeft,
              true,
              'approve_for_thread',
              'ar',
              2.0,
              'dark',
            ),
            (
              LogicalKeyboardKey.metaLeft,
              true,
              'approve_for_thread',
              'en',
              1.0,
              'dark',
            ),
          ];
      for (final (mod, shift, wantDecision, locale, scale, theme) in cases) {
        await withShell(t, locale: locale, scale: scale, (s) async {
          if (theme == 'dark') {
            await s.controller.applySettingMutation(
              const EngineSettingMutation.textValue('theme', 'dark'),
              quiet: true,
            );
            await pumpFrames(t, 4);
          }
          final tid = await emitShell(s, prefix: 'cargo test');
          await t.tap(buttonByLabel(s.t(L10nKey.toolComment)));
          await pumpFrames(t, 4);
          final input = find.byWidgetPredicate(
            (w) =>
                w is QuillInput &&
                w.placeholder == s.t(L10nKey.toolFeedbackPlaceholder),
          );
          final editable = t.widget<EditableText>(
            find.descendant(of: input, matching: find.byType(EditableText)),
          );
          expect(editable.focusNode.hasFocus, isTrue);

          await t.enterText(input, '  Run unit tests only  ');
          await pumpFrames(t, 4);
          await t.sendKeyEvent(LogicalKeyboardKey.enter);
          await pumpFrames(t, 4);
          expect(s.gateway.callsTo('respondToolApproval'), isEmpty);

          await t.sendKeyDownEvent(mod);
          if (shift) await t.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
          await t.sendKeyEvent(LogicalKeyboardKey.enter);
          if (shift) await t.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
          await t.sendKeyUpEvent(mod);
          await pumpFrames(t, 4);
          expect(s.gateway.callsTo('respondToolApproval').single.args, {
            'threadId': tid,
            'runId': 'run-9',
            'callId': 'call_shell_1',
            'decision': wantDecision,
            'feedback': 'Run unit tests only',
            'saveAllowlist': false,
          });
          expect(t.takeException(), isNull);
        });
      }
    },
  );

  testWidgets(
    'ShellPrefixAllowlistCard lists, removes, and clears saved prefixes',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..kvMeta['agent.shell_prefix_allowlist'] = jsonEncode({
          '/repo/one': ['cargo test', 'git status'],
          '/repo/two': ['npm test'],
        });
      await withShell(t, gw: gw, (s) async {
        await openSettingsTab(
          t,
          s.controller,
          SettingsTab.agent,
          sectionKey: 'agent',
        );
        await scrollSettingsTo(t, find.text('cargo test'));
        for (final p in const ['cargo test', 'git status', 'npm test']) {
          expect(find.text(p), findsOneWidget);
        }
        final rm = s.t(L10nKey.settingsAgentShellAllowlistRemove, {
          'prefix': 'cargo test',
        });
        await tapScrolled(t, find.bySemanticsLabel(rm));
        await pumpFrames(t, 6);
        expect(find.text('cargo test'), findsNothing);
        final after = jsonDecode(gw.kvMeta['agent.shell_prefix_allowlist']!);
        expect((after as Map)['/repo/one'], ['git status']);
        final clr = s.t(L10nKey.settingsAgentShellAllowlistClear);
        final clrConfirm = s.t(L10nKey.settingsAgentShellAllowlistClearConfirm);
        await tapScrolled(t, find.text(clr));
        await pumpFrames(t, 4);
        expect(gw.kvMeta['agent.shell_prefix_allowlist'], isNot('{}'));
        await tapScrolled(t, find.text(clrConfirm));
        await pumpFrames(t, 8);
        expect(gw.kvMeta['agent.shell_prefix_allowlist'], '{}');
        final emp = s.t(L10nKey.settingsAgentShellAllowlistEmpty);
        expect(find.text(emp, skipOffstage: false), findsOneWidget);
      });
    },
  );
}
