import 'dart:async';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

void registerEventStreamReconnectTests() {
  testWidgets(
    'exhausted event resubscribes set diag.daemon.disconnected and reconnect restores',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Resilience');
      final controllers = <StreamController<BistreEvent>>[];
      gw.onSync('subscribeEvents', (_) {
        final ctrl = StreamController<BistreEvent>.broadcast();
        controllers.add(ctrl);
        return ctrl.stream;
      });
      await withShell(t, gw: gw, (s) async {
        final ctrl = s.controller;
        await ctrl.selectThread(thread.id);
        await t.pump();
        for (var i = 0; i < SessionStore.kMaxEventResubscribes; i++) {
          await controllers.last.close();
          await t.pump(Duration(milliseconds: (250 << i) + 50));
        }
        await controllers.last.close();
        await t.pump();
        expect(ctrl.session.eventStreamDisconnected, isTrue);
        expect(ctrl.lastDiagnosticKey, 'diag.daemon.disconnected');
        expect(ctrl.lastDiagnosticKey, isNot('diag.runtime.not_initialized'));
        ctrl.session.upsertStartedRun(thread.id, 'stale-node', 100);
        final subsBefore = controllers.length;
        await ctrl.engineEventController.reconnectEventStream();
        await t.pump();
        expect(gw.callsTo('reconnectEventStream'), hasLength(1));
        expect(controllers.length, greaterThan(subsBefore));
        expect(ctrl.session.eventStreamDisconnected, isFalse);
        expect(ctrl.lastDiagnosticKey, isNull);
        expect(ctrl.isThreadStreaming(thread.id), isFalse);
      });
    },
  );

  testWidgets(
    'event stream error then close uses one retry per drop and marks disconnect',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final controllers = <StreamController<BistreEvent>>[];
      gw.onSync('subscribeEvents', (_) {
        final ctrl = StreamController<BistreEvent>.broadcast();
        controllers.add(ctrl);
        return ctrl.stream;
      });
      await withShell(t, gw: gw, (s) async {
        final ctrl = s.controller;
        for (var i = 0; i < SessionStore.kMaxEventResubscribes; i++) {
          final subsBefore = controllers.length;
          controllers.last.addError(StateError('stream drop $i'));
          await controllers.last.close();
          await t.pump();
          expect(
            ctrl.session.eventResubscribesLeft,
            SessionStore.kMaxEventResubscribes - 1 - i,
          );
          expect(controllers.length, subsBefore);
          await t.pump(Duration(milliseconds: (250 << i) + 50));
          expect(controllers.length, subsBefore + 1);
        }
        final finalSubs = controllers.length;
        controllers.last.addError(
          StateError('diag.daemon.disconnected: final drop'),
        );
        await controllers.last.close();
        await t.pump();
        expect(ctrl.session.eventStreamDisconnected, isTrue);
        expect(ctrl.lastDiagnosticKey, 'diag.daemon.disconnected');
        expect(controllers.length, finalSubs);
      });
    },
  );

  testWidgets(
    'disposing or shutting down mid-backoff cancels pending reconnect timer',
    (t) async {
      mockHostChannel(t, (_) => null);
      final shutdownGw = RecordingStubGateway(seedConnectedOpenAi: true);
      final shutdownCtrls = <StreamController<BistreEvent>>[];
      shutdownGw.onSync('subscribeEvents', (_) {
        final ctrl = StreamController<BistreEvent>.broadcast();
        shutdownCtrls.add(ctrl);
        return ctrl.stream;
      });
      await withShell(t, gw: shutdownGw, (s) async {
        final subsOnShutdown = shutdownCtrls.length;
        shutdownCtrls.last.addError(StateError('shutdown drop'));
        await shutdownCtrls.last.close();
        await t.pump();
        await s.controller.lifecycleController.shutdownEngine();
        await t.pump(const Duration(milliseconds: 500));
        expect(shutdownCtrls.length, subsOnShutdown);
      });

      final disposeGw = RecordingStubGateway(seedConnectedOpenAi: true);
      final disposeCtrls = <StreamController<BistreEvent>>[];
      disposeGw.onSync('subscribeEvents', (_) {
        final ctrl = StreamController<BistreEvent>.broadcast();
        disposeCtrls.add(ctrl);
        return ctrl.stream;
      });
      late int subsOnDispose;
      await withShell(t, gw: disposeGw, (s) async {
        subsOnDispose = disposeCtrls.length;
        disposeCtrls.last.addError(StateError('mid-backoff drop'));
        await disposeCtrls.last.close();
        await t.pump();
      });
      expect(disposeCtrls.length, subsOnDispose);
    },
  );

  EngineAgentRun activeRun({
    required String id,
    required String threadId,
    String rootNodeId = 'run-node-1',
    EngineRunStatus status = EngineRunStatus.running,
    String partialText = '',
    String partialThinking = '',
    int updatedAtMs = 500,
  }) => EngineAgentRun(
    id: id,
    threadId: threadId,
    rootNodeId: rootNodeId,
    mode: 'act',
    status: status,
    stepIndex: 1,
    maxSteps: 10,
    unattendedPolicy: 'pause_and_notify',
    lastHeartbeatMs: updatedAtMs,
    costMicros: 0,
    partialTextBuffer: partialText,
    partialThinkingBuffer: partialThinking,
    createdAtMs: updatedAtMs - 10,
    updatedAtMs: updatedAtMs,
  );

  testWidgets(
    'cold boot with active Rust run hydrates liveTurn, routes submit to steering, and accepts deltas',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Cold Boot Run');
      gw.agentRuns.add(
        activeRun(
          id: 'run-boot',
          threadId: thread.id,
          rootNodeId: 'boot-node',
          partialText: 'Hello ',
          partialThinking: 'Plan: ',
        ),
      );
      await withShell(t, gw: gw, settle: false, (s) async {
        final ctrl = s.controller;
        await t.pump();
        await t.pump();
        expect(ctrl.isThreadStreaming(thread.id), isTrue);
        expect(ctrl.hasAnyActiveRun, isTrue);
        expect(
          ctrl.agentRunController.threadRunState(thread.id),
          ThreadRunState.running,
        );
        expect(ctrl.liveTurn.value?.text, 'Hello ');
        expect(ctrl.liveTurn.value?.thinking, 'Plan: ');

        gw.emit(
          DeltaBatchEvent(
            threadId: thread.id,
            nodeId: 'boot-node',
            textDelta: 'world',
          ),
        );
        gw.emit(
          ThinkingDeltaEvent(
            threadId: thread.id,
            nodeId: 'boot-node',
            delta: 'done',
          ),
        );
        await t.pump();
        ctrl.liveTurn.flush();
        await t.pump();
        expect(ctrl.liveTurn.value?.text, 'Hello world');
        expect(ctrl.liveTurn.value?.thinking, 'Plan: done');

        await ctrl.submitPassage('steer this');
        expect(gw.callsTo('enqueueSteering'), hasLength(1));
        expect(gw.callsTo('sendAndStreamReply'), isEmpty);
      });
    },
  );

  test('reconnect and onAppResumed hydrate active Rust runs and clear finished runs without prior map', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final t1 = gw.seedThread(title: 'Primary', updatedAtMs: 20);
    final t2 = gw.seedThread(title: 'Background', updatedAtMs: 10);
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });
    await ctrl.lifecycleController.bootstrap('/tmp/test');
    expect(ctrl.isThreadStreaming(t1.id), isFalse);
    expect(ctrl.hasAnyActiveRun, isFalse);

    gw.agentRuns
      ..add(
        activeRun(
          id: 'r-1',
          threadId: t1.id,
          rootNodeId: 'n-1',
          partialText: 'Reconnected ',
        ),
      )
      ..add(
        activeRun(
          id: 'r-2',
          threadId: t2.id,
          rootNodeId: 'n-2',
          partialText: 'Bg text',
        ),
      );
    await ctrl.engineEventController.reconcileAfterReconnect();
    expect(ctrl.isThreadStreaming(t1.id), isTrue);
    expect(ctrl.isThreadStreaming(t2.id), isTrue);
    expect(ctrl.hasAnyActiveRun, isTrue);
    expect(ctrl.backgroundStreamingCount, 1);
    expect(ctrl.liveTurn.value?.text, 'Reconnected ');
    expect(ctrl.session.backgroundTurns[t2.id]?.text, 'Bg text');

    await ctrl.selectThread(t2.id);
    expect(ctrl.liveTurn.value?.text, 'Bg text');
    expect(ctrl.session.backgroundTurns[t1.id]?.text, 'Reconnected ');

    gw.agentRuns.clear();
    await ctrl.lifecycleController.onAppResumed();
    expect(ctrl.isThreadStreaming(t1.id), isFalse);
    expect(ctrl.isThreadStreaming(t2.id), isFalse);
    expect(ctrl.hasAnyActiveRun, isFalse);
    expect(ctrl.liveTurn.value, isNull);
    expect(ctrl.session.backgroundTurns, isEmpty);
  });

  test('deltas without RunStartedEvent auto-seed turn buffers for known active runs', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final t1 = gw.seedThread(title: 'Active', updatedAtMs: 20);
    final t2 = gw.seedThread(title: 'Other', updatedAtMs: 10);
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });
    await ctrl.lifecycleController.bootstrap('/tmp/test');

    ctrl.session.agentRuns = <EngineAgentRun>[
      activeRun(id: 'ra', threadId: t1.id, rootNodeId: ''),
      activeRun(id: 'rb', threadId: t2.id, rootNodeId: 'nb'),
    ];
    ctrl.agentRunController.onTextDelta(t1.id, 'chunk-a', 'na');
    ctrl.agentRunController.onThinkingDelta(t1.id, 'think-a', 'na');
    ctrl.liveTurn.flush();
    ctrl.agentRunController.onTextDelta(t2.id, 'chunk-b', 'nb');
    expect(ctrl.liveTurn.value?.text, 'chunk-a');
    expect(ctrl.liveTurn.value?.thinking, 'think-a');
    expect(ctrl.session.backgroundTurns[t2.id]?.text, 'chunk-b');
  });

  test('missed RunStartedEvent followed by empty snapshot clears pending start and unlocks actions', () async {
    var fakeNow = DateTime(2026, 1, 1, 12);
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final thread = gw.seedThread(title: 'Missed Start');
    final u1 = gw.seedNode(threadId: thread.id, role: 'user', content: 'hi');
    final a1 = gw.seedNode(
      threadId: thread.id,
      parentId: u1.id,
      role: 'assistant',
      content: 'hello',
    );
    final ctrl = FolioController(
      gateway: gw,
      defaultThreadTitle: 'New chat',
      clock: () => fakeNow,
    );
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });
    await ctrl.lifecycleController.bootstrap('/tmp/test');

    await ctrl.submitPassage('follow up');
    expect(ctrl.isThreadStreaming(thread.id), isTrue);
    expect(ctrl.hasAnyActiveRun, isTrue);

    await ctrl.lifecycleController.onAppResumed();
    expect(ctrl.isThreadStreaming(thread.id), isFalse);
    expect(ctrl.hasAnyActiveRun, isFalse);

    gw.calls.clear();
    await ctrl.messageMutationController.continueTurn(a1);
    expect(gw.callsTo('continueTurn'), hasLength(1));
    await ctrl.lifecycleController.onAppResumed();

    await ctrl.messageMutationController.regenerateFromUserNode(u1);
    expect(gw.callsTo('regenerateReply'), hasLength(1));
    await ctrl.lifecycleController.onAppResumed();

    await ctrl.threadBranchController.compactActiveThread();
    expect(gw.callsTo('pruneThreadContext'), hasLength(1));

    ctrl.session.beginPendingRunStart(thread.id, fakeNow);
    expect(ctrl.isThreadStreaming(thread.id), isTrue);
    fakeNow = fakeNow.add(SessionStore.kPendingRunStartTimeout);
    expect(ctrl.isThreadStreaming(thread.id), isFalse);
    expect(ctrl.hasAnyActiveRun, isFalse);
  });

  test(
    'active subagent run alone does not stream main thread or hydrate liveTurn',
    () async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Subagent');
      gw.agentRuns.add(
        EngineAgentRun(
          id: 'sub-1',
          threadId: thread.id,
          parentRunId: 'run-parent',
          subRunId: 'sub-1',
          mode: 'worker',
          status: EngineRunStatus.running,
          stepIndex: 1,
          maxSteps: 5,
          unattendedPolicy: 'ask',
          lastHeartbeatMs: 2000,
          costMicros: 0,
          spawnDepth: 1,
          createdAtMs: 1000,
          updatedAtMs: 2000,
        ),
      );
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.lifecycleController.bootstrap('/tmp/test');
      await ctrl.refreshAgentRuns();

      expect(ctrl.isThreadStreaming(thread.id), isFalse);
      expect(ctrl.liveTurn.value, isNull);
      expect(ctrl.hasAnyActiveRun, isTrue);

      ctrl.session.upsertStartedRun(thread.id, 'root-node', 3000);
      expect(ctrl.isThreadStreaming(thread.id), isTrue);
      ctrl.session.endLiveRun(thread.id);
      expect(ctrl.isThreadStreaming(thread.id), isFalse);
      expect(ctrl.session.agentRuns.any((r) => r.id == 'sub-1'), isTrue);
    },
  );
}
