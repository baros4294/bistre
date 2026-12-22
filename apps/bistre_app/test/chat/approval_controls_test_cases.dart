import 'dart:convert';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/ota_fixtures.dart';
import '../support/settings_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

/// Interactive tool approval card tests (prefix allowlist, feedback comment, scoped shortcuts).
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

  testWidgets('Always allow prefix button renders only for eligible shell', (
    t,
  ) async {
    await withShell(t, (s) async {
      final tid = await emitShell(s, prefix: 'cargo test');
      final lbl = s.l10n.t(L10nKey.toolAlwaysAllowPrefix, {
        'prefix': 'cargo test',
      });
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
      expect(find.textContaining('Always allow'), findsNothing);
    });
  });

  testWidgets('Tab opens comment box, Deny sends feedback, shortcuts scoped', (
    t,
  ) async {
    await withShell(t, (s) async {
      final tid = await emitShell(s, prefix: 'cargo test');
      FocusManager.instance.primaryFocus?.unfocus();
      await pumpFrames(t, 4);
      await t.sendKeyEvent(LogicalKeyboardKey.tab);
      await pumpFrames(t, 6);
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

    for (final (keys, want) in [
      ([LogicalKeyboardKey.enter], 'approve_once'),
      (
        [LogicalKeyboardKey.shiftLeft, LogicalKeyboardKey.tab],
        'approve_for_thread',
      ),
      ([LogicalKeyboardKey.escape], 'deny'),
    ]) {
      await withShell(t, (s) async {
        await emitShell(s, prefix: 'cargo test');
        FocusManager.instance.primaryFocus?.unfocus();
        await pumpFrames(t, 4);
        if (keys.length == 2) {
          await t.sendKeyDownEvent(keys.first);
          await t.sendKeyEvent(keys.last);
          await t.sendKeyUpEvent(keys.first);
        } else {
          await t.sendKeyEvent(keys.first);
        }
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
      final cases = <(L10nKey?, String?, String, bool)>[
        (L10nKey.toolApproveWithNote, null, 'approve_once', false),
        (L10nKey.toolApproveChat, null, 'approve_for_thread', false),
        (null, 'cargo test', 'approve_once', true),
        (L10nKey.toolStopWithNote, null, 'stop', false),
      ];
      for (final (key, prefixLbl, wantDecision, wantAllow) in cases) {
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
    'ShellPrefixAllowlistCard lists, removes, and clears saved prefixes',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..kvMeta['agent.shell_prefix_allowlist'] = jsonEncode({
          '/repo/one': ['cargo test', 'git status'],
          '/repo/two': ['npm test'],
        });
      await withShell(t, gw: gw, (s) async {
        await openSettingsTab(t, s.controller, SettingsTab.agent);
        await scrollSettingsTo(t, find.text('cargo test'));
        for (final p in const ['cargo test', 'git status', 'npm test']) {
          expect(find.text(p), findsOneWidget);
        }
        final rm = s.t(L10nKey.settingsAgentShellAllowlistRemove);
        await tapScrolled(t, find.bySemanticsLabel(rm).first);
        await pumpFrames(t, 6);
        expect(find.text('cargo test'), findsNothing);
        final after = jsonDecode(gw.kvMeta['agent.shell_prefix_allowlist']!);
        expect((after as Map)['/repo/one'], ['git status']);
        final clr = s.t(L10nKey.settingsAgentShellAllowlistClear);
        await tapScrolled(t, find.text(clr));
        await pumpFrames(t, 8);
        expect(gw.kvMeta['agent.shell_prefix_allowlist'], '{}');
        final emp = s.t(L10nKey.settingsAgentShellAllowlistEmpty);
        expect(find.text(emp, skipOffstage: false), findsOneWidget);
      });
    },
  );
}
