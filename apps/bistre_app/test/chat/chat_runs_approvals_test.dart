import 'dart:async';
import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/motion/folio_activity_indicators.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/composer/composer_add_control.dart';
import 'package:bistre_app/features/chat/composer/composer_notice.dart';
import 'package:bistre_app/features/chat/composer/folio_composer_parts.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/render_projection_stub.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

Finder _txt(ShellHarness s, L10nKey k) => find.text(s.t(k));
Finder _raw(ShellHarness s, String k) => find.text(s.l10n.tRawKey(k));
Finder _sem(ShellHarness s, L10nKey k) => find.bySemanticsLabel(s.t(k));
Future<void> _pump(WidgetTester t, [int n = 6]) => pumpFrames(t, n);
RunStartedEvent _start(String t, String n) =>
    RunStartedEvent(threadId: t, nodeId: n);
RunFinishedEvent _done(String t, String n) =>
    RunFinishedEvent(threadId: t, nodeId: n, cancelled: false);
DiagnosticRaisedEvent _diag(String k, [String? d]) =>
    DiagnosticRaisedEvent(key: k, detailCode: d);
DiagnosticRaisedEvent _backoff(int ms, int n) => _diag(
  'diag.run.backoff_waiting',
  'retry_in_ms=$ms;attempt=$n;reason=diag.provider.rate_limited',
);
ToolApprovalRequestedEvent _editReq(String tid, [String run = 'run-a']) =>
    ToolApprovalRequestedEvent(
      threadId: tid,
      runId: run,
      callId: 'call_0',
      toolName: 'edit',
      argumentsJson: '{"path":"note.txt"}',
      riskTier: 'tier1_reversible_edit',
    );
Future<(RecordingStubGateway, String, String)> _cutOffChat() async {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  final chat = gw.seedThread(title: 'Cut off', updatedAtMs: 1000);
  final u = gw.seedNode(threadId: chat.id, role: 'user', content: 'Notes');
  wireAgentRuns(gw, [
    makeAgentRun(chat.id, EngineRunStatus.failed, err: 'diag.run.interrupted'),
  ]);
  return (gw, chat.id, u.id);
}

Future<String> _pauseEdit(ShellHarness s) async {
  final tid = s.controller.activeThread!.id;
  s.gateway
    ..emit(_start(tid, 'reply-live'))
    ..emit(_editReq(tid, 'run-7'));
  await _pump(s.tester, 10);
  return tid;
}

void main() {
  testWidgets('multi-run isolation tracks running, unread, and approvals', (
    t,
  ) async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final runs = <EngineAgentRun>[];
    wireAgentRuns(gw, runs);
    final a = gw.seedThread(title: 'Chat A', updatedAtMs: 1000).id;
    final b = gw.seedThread(title: 'Chat B', updatedAtMs: 2000).id;
    await withShell(t, gw: gw, (s) async {
      final c = s.controller;
      Future<void> go(String id) async {
        await c.selectThread(id);
        await _pump(t);
      }

      await go(b);
      gw
        ..emit(_start(a, 'a-1'))
        ..emit(_start(b, 'b-1'));
      await _pump(t);
      expect(
        (c.isThreadStreaming(a), c.isThreadStreaming(b), c.isStreaming),
        (true, true, true),
      );
      gw
        ..emit(_done('x', 'none'))
        ..emit(_done(b, 'b-1'));
      await _pump(t);
      expect(
        (
          c.isThreadStreaming(a),
          c.isThreadStreaming(b),
          c.agentRunController.threadRunState(a),
        ),
        (true, false, ThreadRunState.running),
      );
      expect(_sem(s, L10nKey.sidebarRunRunning), findsOne);

      gw.emit(_done(a, 'a-1'));
      await _pump(t);
      expect(c.agentRunController.threadRunState(a), ThreadRunState.doneUnread);
      expect(_sem(s, L10nKey.sidebarRunDoneUnread), findsOne);
      await go(a);
      expect(c.agentRunController.threadRunState(a), ThreadRunState.idle);

      await go(b);
      gw
        ..emit(_start(a, 'a-2'))
        ..emit(_editReq(a));
      await _pump(t);
      expect(
        c.agentRunController.threadRunState(a),
        ThreadRunState.awaitingApproval,
      );
      expect(c.toolApprovalController.toolActivities, isEmpty);
      await go(a);
      expect(
        c.toolApprovalController.toolActivities.map((e) => e.status),
        contains('awaiting_approval'),
      );
    });
  });

  testWidgets('event lag reconciliation, tool output truncation, and resume', (
    t,
  ) async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final runs = <EngineAgentRun>[];
    wireAgentRuns(gw, runs);
    final a = gw.seedThread(title: 'Chat A', updatedAtMs: 1000).id;
    final b = gw.seedThread(title: 'Chat B', updatedAtMs: 2000).id;
    await withShell(t, gw: gw, (s) async {
      final c = s.controller;
      await c.selectThread(b);
      await _pump(t);

      gw.emit(_start(a, 'a-3'));
      await _pump(t);
      expect(c.isThreadStreaming(a), isTrue);
      runs
        ..clear()
        ..add(makeAgentRun(a, EngineRunStatus.completed));
      gw.emit(const EventsLaggedEvent());
      await _pump(t);
      expect(c.isThreadStreaming(a), isFalse);

      gw
        ..emit(_start(a, 'a-4'))
        ..on<List<BistreEvent>>('pendingToolApprovals', (_) => [_editReq(a)]);
      await _pump(t);
      runs
        ..clear()
        ..add(makeAgentRun(a, EngineRunStatus.waitingApproval));
      expect(
        c.agentRunController.threadRunState(a),
        isNot(ThreadRunState.awaitingApproval),
      );
      gw.emit(const EventsLaggedEvent());
      await _pump(t);
      expect(
        c.agentRunController.threadRunState(a),
        ThreadRunState.awaitingApproval,
      );

      gw
        ..emit(_start(b, 'b-2'))
        ..emit(
          ToolExecutionUpdatedEvent(
            threadId: b,
            runId: 'run-1',
            callId: 'call_old',
            toolName: 'read',
            summary: 'read a.txt',
            status: 'completed',
            riskTier: 'tier0_read_only',
            outputText: 'x' * 200000,
            durationMs: 3,
          ),
        );
      await _pump(t);
      expect(
        c.toolApprovalController.toolActivities.single.outputText.length,
        lessThan(200000),
      );
      gw
        ..emit(_done(b, 'b-2'))
        ..emit(_start(b, 'b-3'));
      await _pump(t);
      expect(c.toolApprovalController.toolActivities, isEmpty);

      gw
        ..on<List<BistreEvent>>('pendingToolApprovals', (_) => const [])
        ..emit(_done(a, 'a-4'))
        ..emit(_start(a, 'a-5'));
      await _pump(t);
      runs
        ..clear()
        ..add(makeAgentRun(a, EngineRunStatus.failed));
      const seq = [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ];
      seq.forEach(t.binding.handleAppLifecycleStateChanged);
      await _pump(t);
      expect(
        gw.callsTo('notifyPowerEvent').map((x) => x.arg(0)),
        contains('app_resumed'),
      );
      expect(c.isThreadStreaming(a), isFalse);
    });
  });

  testWidgets('tool approvals send exact run id for stop and approve', (
    t,
  ) async {
    for (final layout in ShellLayout.values) {
      await withShell(t, layout: layout, (s) async {
        final tid = await _pauseEdit(s);
        await t.tap(_txt(s, L10nKey.toolStop));
        await _pump(t, 10);
        expect(s.gateway.callsTo('respondToolApproval').single.args, {
          'threadId': tid,
          'runId': 'run-7',
          'callId': 'call_0',
          'decision': 'stop',
          'feedback': null,
          'saveAllowlist': false,
        });
      });
    }
    await withShell(t, (s) async {
      await _pauseEdit(s);
      await t.tap(find.byKey(const Key('tool_approval_scope_trigger')));
      await _pump(t, 4);
      await t.tap(_txt(s, L10nKey.toolApproveChat));
      await _pump(t, 10);
      final a = s.gateway.callsTo('respondToolApproval').single.args;
      expect((a['runId'], a['decision']), ('run-7', 'approve_for_thread'));
    });
  });

  test('an approval is titled with the tool and what it acts on', () {
    expect(
      approvalSummary('edit_file', '{"path":"wal.rs"}'),
      'edit_file wal.rs',
    );
    expect(
      approvalSummary('shell', '{"command":"cargo test\\ncargo fmt"}'),
      'shell cargo test',
    );
    expect(approvalSummary('mcp_call', '{"x":1}'), 'mcp_call');
    expect(approvalSummary('shell', 'not json'), 'shell');
  });

  testWidgets('interrupted reply offers Try again or dismiss; power switch', (
    t,
  ) async {
    for (final (layout, scale, loc) in const [
      (ShellLayout.desktop, 1.0, 'en'),
      (ShellLayout.phone, 2.0, 'en'),
      (ShellLayout.phone, 1.0, 'ar'),
    ]) {
      final (gw, cid, uid) = await _cutOffChat();
      await withShell(t, layout: layout, scale: scale, locale: loc, gw: gw, (
        s,
      ) async {
        await s.controller.selectThread(cid);
        await _pump(t);
        final notice = _raw(s, 'diag.run.interrupted');
        expect(notice, findsOne);
        expect(t.takeException(), isNull);
        await t.tap(
          find.widgetWithText(
            EngravedButton,
            s.t(L10nKey.chatActionRegenerate),
          ),
        );
        await _pump(t);
        await pumpFrames(t, 14);
        expect(gw.callsTo('regenerateReply').single.args['userNodeId'], uid);
        expect(notice, findsNothing);
      });
    }

    final (gw, cid, _) = await _cutOffChat();
    final other = gw.seedThread(title: 'Other', updatedAtMs: 900);
    await withShell(t, gw: gw, (s) async {
      final notice = _raw(s, 'diag.run.interrupted');
      await s.controller.selectThread(other.id);
      await _pump(t);
      await pumpFrames(t, 14);
      expect(notice, findsNothing);
      await s.controller.selectThread(cid);
      await _pump(t);
      expect(notice, findsOne);
      await t.tap(
        find.descendant(
          of: find.byType(ComposerNotice),
          matching: find.byType(BistreIconButton),
        ),
      );
      await _pump(t);
      await pumpFrames(t, 14);
      expect(notice, findsNothing);
      expect(gw.callsTo('regenerateReply'), isEmpty);
      s.controller.openSettingsAt(SettingsTab.agent, sectionKey: 'sleep');
      await _pump(t);
      expect(_txt(s, L10nKey.settingsSleepDaemonActive), findsNothing);
    });
    final daemonGw = RecordingStubGateway(seedConnectedOpenAi: true)
      ..on<EnginePowerGuardStatus>(
        'powerGuardStatus',
        (_) => const EnginePowerGuardStatus(daemonConnected: true),
      );
    await withShell(t, gw: daemonGw, (s) async {
      s.controller.openSettingsAt(SettingsTab.agent, sectionKey: 'sleep');
      await _pump(t);
      final active = _txt(s, L10nKey.settingsSleepDaemonActive);
      await scrollSettingsTo(t, active);
      expect(active, findsOne);
      expect(
        _txt(s, L10nKey.settingsSleepWindowsBattery),
        Platform.isWindows ? findsOne : findsNothing,
      );
    });
  });

  testWidgets('retry notice countdown, provider reason, and Continue', (
    t,
  ) async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final chat = gw.seedThread(title: 'Long', updatedAtMs: 1000);
    await gw.appendNode(threadId: chat.id, role: 'user', content: 'write');
    await withShell(t, gw: gw, (s) async {
      String msg(int sec, int n) => s.t(L10nKey.chatBackoffNoticeAttempt, {
        'duration': s.l10n.formatDuration(sec * 1000),
        'attempt': n,
      });
      gw
        ..emit(_start(chat.id, 'live'))
        ..emit(_backoff(2000, 1));
      await pumpFrames(t, 2);
      expect(find.text(msg(2, 1)), findsOne);
      expect(find.text('diag.provider.rate_limited'), findsNothing);
      expect(_raw(s, 'diag.provider.rate_limited'), findsOne);
      await t.pump(const Duration(milliseconds: 2600));
      gw.emit(_backoff(5000, 2));
      await pumpFrames(t, 2);
      expect(find.text(msg(5, 2)), findsOne);
      await t.pump(const Duration(milliseconds: 1100));
      expect(find.text(msg(4, 2)), findsOne);
      gw.emit(_done(chat.id, 'live'));

      gw.emit(
        _diag(
          'diag.provider.request_failed',
          'http_404;reason=The model `m` does not exist',
        ),
      );
      await pumpFrames(t, 2);
      expect(
        find.text(
          s.t(L10nKey.chatDiagProviderReason, {
            'reason': s.l10n.isolate('The model `m` does not exist'),
          }),
        ),
        findsOne,
      );

      gw.emit(_diag('diag.provider.reply_truncated'));
      await pumpFrames(t, 2);
      await t.tap(_txt(s, L10nKey.chatActionContinue));
      await _pump(t);
      expect(
        gw.callsTo('sendAndStreamReply').single.args['userContent'],
        s.t(L10nKey.chatFixContinueMessage),
      );
    });
  });

  testWidgets('"Allow once" allows unpriced chat and retries across layouts', (
    t,
  ) async {
    for (final layout in ShellLayout.values) {
      await withShell(t, layout: layout, (s) async {
        final gw = s.gateway;
        await t.enterText(find.byType(EditableText).last, 'hello');
        await t.sendKeyEvent(LogicalKeyboardKey.enter);
        await _pump(t);
        final tid = s.controller.activeThread!.id;
        expect(gw.callsTo('sendAndStreamReply').single.args['threadId'], tid);
        gw.emit(_diag('diag.wallet.price_unknown'));
        await _pump(t);
        expect(_raw(s, 'diag.wallet.price_unknown'), findsOne);
        await t.tap(_txt(s, L10nKey.chatFixAllowUnpricedOnce));
        await _pump(t);
        final order = gw.calls
            .map((c) => c.method)
            .where((m) => m == 'allowUnpricedOnce' || m == 'regenerateReply')
            .toList();
        expect(order, ['allowUnpricedOnce', 'regenerateReply']);
        expect(gw.callsTo('allowUnpricedOnce').single.arg(0), tid);
      });
    }
  });

  testWidgets('Esc stops only empty composer; Ctrl+. stops anywhere', (
    t,
  ) async {
    Future<void> key(LogicalKeyboardKey k) async {
      await t.sendKeyEvent(k);
      await _pump(t);
    }

    Future<void> busy(Future<void> Function(ShellHarness s) fn) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final chat = gw.seedThread(title: 'Busy', updatedAtMs: 1000);
      await withShell(t, gw: gw, (s) async {
        gw.emit(_start(chat.id, 'live'));
        await t.pump();
        expect(s.controller.isStreaming, isTrue);
        await fn(s);
      });
    }

    await busy((s) async {
      await t.tap(find.byType(EditableText).last);
      await _pump(t);
      await key(LogicalKeyboardKey.escape);
      expect(s.gateway.callsTo('cancelActiveRun'), hasLength(1));
    });
    await busy((s) async {
      final comp = find.byType(EditableText).last;
      await t.enterText(comp, 'a follow-up');
      await _pump(t);
      await key(LogicalKeyboardKey.escape);
      expect(s.gateway.callsTo('cancelActiveRun'), isEmpty);
      s.controller.toggleSearchPanel();
      await _pump(t);
      await t.enterText(find.byType(EditableText).first, 'notes');
      await _pump(t);
      await key(LogicalKeyboardKey.escape);
      expect(s.gateway.callsTo('cancelActiveRun'), isEmpty);
      await t.enterText(comp, 'typing');
      await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await key(LogicalKeyboardKey.period);
      await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect(s.gateway.callsTo('cancelActiveRun'), hasLength(1));
    });

    await withShell(t, (s) async {
      final c = s.controller;
      expect((c.isPersistentMode, c.activeThread!.mode), (true, 'act'));
      await t.tap(find.byType(ComposerAddControl));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('composer_add_tools')));
      await t.pumpAndSettle();
      final modeSwitch = find.byKey(const ValueKey('composer_mode_segmented'));
      await t.tap(
        find.descendant(
          of: modeSwitch,
          matching: find.text(s.t(L10nKey.modePlan)),
        ),
      );
      await t.pumpAndSettle();
      expect(c.activeThread!.mode, 'plan');
      await t.tap(
        find.descendant(
          of: modeSwitch,
          matching: find.text(s.t(L10nKey.modeAct)),
        ),
      );
      await t.pumpAndSettle();
      expect(c.activeThread!.mode, 'act');
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
      final tid = c.activeThread!.id;
      final g = s.gateway;
      final u = g.seedNode(threadId: tid, role: 'user', content: 'Q').id;
      final a = g
          .seedNode(
            threadId: tid,
            parentId: u,
            role: 'assistant',
            content: 'Partial...',
            interrupted: true,
          )
          .id;
      await c.selectThread(tid);
      await t.pumpAndSettle();
      await t.tap(find.text(s.t(L10nKey.chatActionContinue)));
      await _pump(t);
      expect(g.callsTo('continueTurn').single.args['assistantNodeId'], a);
    });
  });

  testWidgets(
    'IPC reconnect dedups seq/epoch, refuses dead approval resurrection, and reconciles on stream loss',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final runs = <EngineAgentRun>[];
      wireAgentRuns(gw, runs);
      final chat = gw.seedThread(title: 'Chat A', updatedAtMs: 1000);
      var subCount = 0;
      final sc1 = StreamController<BistreEvent>.broadcast();
      final sc2 = StreamController<BistreEvent>.broadcast();
      addTearDown(() async {
        await sc1.close();
        await sc2.close();
      });
      gw.onSync('subscribeEvents', (_) => (++subCount == 1 ? sc1 : sc2).stream);
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        sc1.add(
          RunStartedEvent(
            threadId: chat.id,
            nodeId: 'n1',
            eventSeq: 10,
            daemonEpoch: 1,
          ),
        );
        sc1.add(
          ToolApprovalRequestedEvent(
            threadId: chat.id,
            runId: 'run-1',
            callId: 'call-1',
            toolName: 'edit',
            argumentsJson: '{"path":"a.rs"}',
            riskTier: 'tier1_reversible_edit',
            eventSeq: 11,
            daemonEpoch: 1,
          ),
        );
        await _pump(t);
        expect(
          c.toolApprovalController.toolActivities.single.status,
          'awaiting_approval',
        );
        await c.toolApprovalController.respondToolApproval(
          'call-1',
          'approve_once',
        );
        expect(
          c.toolApprovalController.toolActivities.single.status,
          'running',
        );

        // Replayed seq <= 11 or dead approval in same epoch must not resurrect approval.
        sc1.add(
          ToolApprovalRequestedEvent(
            threadId: chat.id,
            runId: 'run-1',
            callId: 'call-1',
            toolName: 'edit',
            argumentsJson: '{"path":"a.rs"}',
            riskTier: 'tier1_reversible_edit',
            eventSeq: 11,
            daemonEpoch: 1,
          ),
        );
        gw.on<List<BistreEvent>>(
          'pendingToolApprovals',
          (_) => <BistreEvent>[
            ToolApprovalRequestedEvent(
              threadId: chat.id,
              runId: 'run-1',
              callId: 'call-1',
              toolName: 'edit',
              argumentsJson: '{"path":"a.rs"}',
              riskTier: 'tier1_reversible_edit',
            ),
          ],
        );
        // Simulate IPC stream error: backoff reconnect must reconcile live runs & approvals.
        runs.add(makeAgentRun(chat.id, EngineRunStatus.completed));
        sc1.addError(StateError('ipc_dropped'));
        await t.pump(const Duration(milliseconds: 300));
        await _pump(t);
        expect(subCount, 2);
        expect(c.isThreadStreaming(chat.id), isFalse);
        expect(
          c.toolApprovalController.toolActivities.single.status,
          'running',
        );

        // New daemon epoch resets sequence watermark cleanly.
        sc2.add(
          RunStartedEvent(
            threadId: chat.id,
            nodeId: 'n2',
            eventSeq: 1,
            daemonEpoch: 2,
          ),
        );
        await _pump(t);
        expect(c.isThreadStreaming(chat.id), isTrue);
      });
    },
  );

  testWidgets(
    'thread switch isolates attachments, backoff, diagnostics, steering, background buffer, and /skill',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final a = gw.seedThread(title: 'Chat A', updatedAtMs: 2000).id;
      final b = gw.seedThread(title: 'Chat B', updatedAtMs: 1000).id;
      final skillGate = Completer<String>();
      gw.on<List<EngineSkillIndex>>(
        'discoverSkills',
        (_) => const <EngineSkillIndex>[
          EngineSkillIndex(
            name: 'review',
            description: 'Code review',
            path: '/s/review.md',
          ),
        ],
      );
      gw.on<String>('loadSkillBody', (_) => skillGate.future);
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        c.attachmentController.attachLocalFile('/tmp/a_only.txt');
        gw.emit(
          DiagnosticRaisedEvent(
            key: 'diag.run.backoff_waiting',
            detailCode:
                'retry_in_ms=4000;attempt=1;reason=diag.provider.rate_limited',
            threadId: a,
          ),
        );
        gw.emit(
          DiagnosticRaisedEvent(key: 'diag.provider.rate_limited', threadId: a),
        );
        await _pump(t);
        expect(c.attachments.map((x) => x.name), ['a_only.txt']);
        expect(c.backoffRetryAt, isNotNull);
        expect(c.lastDiagnosticKey, 'diag.provider.rate_limited');

        // Trigger async /skill load on A, then switch to B before it resolves.
        await c.setWorkspaceRootPath('/ws');
        await c.memoryCronController.refreshMemorySkillsAndCron();
        final tc = TextEditingController();
        final fn = FocusNode();
        addTearDown(() {
          tc.dispose();
          fn.dispose();
        });
        runComposerSlashCommand(
          token: '/review',
          ctrl: c,
          textController: tc,
          focusNode: fn,
          l10n: s.l10n,
          isMounted: () => true,
        );

        await c.selectThread(b);
        await _pump(t);
        expect(c.attachments, isEmpty);
        expect(c.backoffRetryAt, isNull);
        expect(c.lastDiagnosticKey, isNull);
        skillGate.complete('Skill body from A');
        await _pump(t);
        expect(tc.text, isEmpty);

        // Background turn buffer accumulates deltas in O(T) across switches.
        gw
          ..emit(_start(a, 'bg-1'))
          ..emit(
            DeltaBatchEvent(threadId: a, nodeId: 'bg-1', textDelta: 'Hello '),
          )
          ..emit(
            DeltaBatchEvent(threadId: a, nodeId: 'bg-1', textDelta: 'world'),
          );
        await _pump(t);
        await c.selectThread(a);
        await _pump(t);
        expect(c.liveTurn.value?.text, 'Hello world');
        expect(c.attachments.map((x) => x.name), ['a_only.txt']);
      });
    },
  );

  testWidgets(
    'idle feed hides transient streaming_turn cursor after RunFinishedEvent',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final chat = gw.seedThread(title: 'Chat', updatedAtMs: 1000);
      final u = gw.seedNode(threadId: chat.id, role: 'user', content: 'hiiii');
      final a = gw.seedNode(
        threadId: chat.id,
        parentId: u.id,
        role: 'assistant',
        content: "heyyy Baros, what's up?",
      );
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        gw.emit(_start(chat.id, a.id));
        await _pump(t);
        expect(c.isStreaming, isTrue);
        expect(find.byType(FolioStreamingCursor), findsOneWidget);

        final idleGate = Completer<EngineRenderProjection>();
        gw.on<EngineRenderProjection>('getThreadRenderProjection', (call) {
          final req = call.arg(0)! as EngineRenderProjectionRequest;
          if (!req.isStreaming) return idleGate.future;
          return buildStubRenderProjection(gw, req);
        });

        gw.emit(_done(chat.id, a.id));
        await _pump(t, 2);
        expect(c.isStreaming, isFalse);
        expect(find.byType(FolioStreamingCursor), findsNothing);

        idleGate.complete(
          buildStubRenderProjection(
            gw,
            EngineRenderProjectionRequest(threadId: chat.id),
          ),
        );
        await _pump(t);
        expect(find.byType(FolioStreamingCursor), findsNothing);
        expect(
          c.renderProjection.rows.any((r) => r.kind == 'streaming_turn'),
          isFalse,
        );
      });
    },
  );
}
