import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

Future<void> _drainMicrotasks() async {
  for (var i = 0; i < 8; i++) {
    await Future<void>.microtask(() {});
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('handleEngineEvent dispatches run lifecycle events across stream and completion', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final thread = gw.seedThread(title: 'Lifecycle');
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });
    await ctrl.lifecycleController.bootstrap('memory');
    await _drainMicrotasks();

    final initialRev = ctrl.threadStore.threadLiveRevision.value.rev;
    gw.calls.clear();

    ctrl.engineEventController.handleEngineEvent(
      RunStartedEvent(threadId: thread.id, nodeId: 'node-run-1'),
    );
    expect(ctrl.isThreadStreaming(thread.id), isTrue);

    ctrl.engineEventController.handleEngineEvent(
      DeltaBatchEvent(
        threadId: thread.id,
        nodeId: 'node-run-1',
        textDelta: 'Hello ',
      ),
    );
    ctrl.engineEventController.handleEngineEvent(
      ThinkingDeltaEvent(
        threadId: thread.id,
        nodeId: 'node-run-1',
        delta: 'plan',
      ),
    );
    ctrl.liveTurn.flush();
    expect(ctrl.liveTurn.value?.text, 'Hello ');
    expect(ctrl.liveTurn.value?.thinking, 'plan');

    ctrl.engineEventController.handleEngineEvent(
      RunStateChangedEvent(threadId: thread.id, payloadJson: '{}'),
    );
    ctrl.engineEventController.handleEngineEvent(
      const PowerStatusChangedEvent(payloadJson: '{}'),
    );
    ctrl.engineEventController.handleEngineEvent(
      RunFinishedEvent(
        threadId: thread.id,
        nodeId: 'node-run-1',
        cancelled: false,
      ),
    );
    await _drainMicrotasks();

    expect(ctrl.isThreadStreaming(thread.id), isFalse);
    expect(
      ctrl.threadStore.threadLiveRevision.value.rev,
      greaterThan(initialRev),
    );
    expect(gw.callsTo('listAgentRuns'), isNotEmpty);
  });

  test(
    'handleEngineEvent dispatches auxiliary, diagnostic, and subagent events',
    () async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Auxiliary');
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.lifecycleController.bootstrap('memory');
      await _drainMicrotasks();

      const progress = UpdateDownloadProgress(
        version: '2.9.0',
        downloadedBytes: 512,
        totalBytes: 1024,
        phase: 'downloading',
      );
      ctrl.engineEventController.handleEngineEvent(
        const UpdateDownloadProgressEvent(progress),
      );
      expect(ctrl.updateDownloadProgress.value?.downloadedBytes, 512);

      ctrl.engineEventController.handleEngineEvent(
        BackgroundTaskUpdatedEvent(
          EngineBackgroundTask(
            id: 'bg-1',
            threadId: thread.id,
            label: 'Build',
            command: 'cargo test',
            status: 'running',
            startedAtMs: 100,
          ),
        ),
      );
      expect(ctrl.backgroundTasks.single.id, 'bg-1');

      ctrl.engineEventController.handleEngineEvent(
        GoalUpdatedEvent(
          threadId: thread.id,
          objective: 'Ship check',
          status: 'active',
          completed: false,
          summary: 'In progress',
          verification: 'Run suite',
          checkCount: 1,
          maxChecks: 3,
        ),
      );
      expect(ctrl.session.chatState.goal?.objective, 'Ship check');

      final subRevBefore = ctrl.session.subagentTranscriptRevision.value.rev;
      ctrl.engineEventController.handleEngineEvent(
        SubagentTranscriptUpdatedEvent(
          threadId: thread.id,
          parentRunId: 'run-parent',
          subRunId: 'sub-1',
          role: 'assistant',
          content: 'Done',
          stepIndex: 0,
        ),
      );
      ctrl.engineEventController.handleEngineEvent(
        SubagentMailboxUpdatedEvent(
          threadId: thread.id,
          subRunId: 'sub-1',
          seq: 1,
          sender: 'worker',
          deliveryMode: 'direct',
          consumed: false,
        ),
      );
      expect(
        ctrl.session.subagentTranscriptRevision.value.rev,
        subRevBefore + 2,
      );

      ctrl.engineEventController.handleEngineEvent(
        DiagnosticRaisedEvent(
          key: 'diag.test.notice',
          detailCode: 'detail_code',
          threadId: thread.id,
        ),
      );
      expect(ctrl.lastDiagnosticKey, 'diag.test.notice');

      ctrl.engineEventController.handleEngineEvent(
        DraftSavedEvent(threadId: thread.id, updatedAtMs: 200),
      );
      ctrl.engineEventController.handleEngineEvent(
        ContextStateInvalidatedEvent(threadId: thread.id, domain: 'context'),
      );
      ctrl.engineEventController.handleEngineEvent(
        const EventStreamRestoredEvent(),
      );
      await _drainMicrotasks();
      expect(ctrl.session.eventStreamDisconnected, isFalse);
    },
  );

  test('handleEngineEvent tolerates UnknownEngineEvent and respects watermark and dispose guards', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final thread = gw.seedThread(title: 'Guards');
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(() async {
      if (!ctrl.session.disposed) ctrl.dispose();
      await gw.shutdown();
    });
    await ctrl.lifecycleController.bootstrap('memory');
    await _drainMicrotasks();

    expect(
      () => ctrl.engineEventController.handleEngineEvent(
        const UnknownEngineEvent('future_event_v99'),
      ),
      returnsNormally,
    );
    expect(ctrl.lastDiagnosticKey, isNull);

    ctrl.engineEventController.handleEngineEvent(
      RunStartedEvent(
        threadId: thread.id,
        nodeId: 'n-seq',
        eventSeq: 10,
        daemonEpoch: 1,
      ),
    );
    expect(ctrl.isThreadStreaming(thread.id), isTrue);

    ctrl.engineEventController.handleEngineEvent(
      RunFinishedEvent(
        threadId: thread.id,
        nodeId: 'n-seq',
        cancelled: false,
        eventSeq: 9,
        daemonEpoch: 1,
      ),
    );
    expect(ctrl.isThreadStreaming(thread.id), isTrue);

    ctrl.dispose();
    expect(
      () => ctrl.engineEventController.handleEngineEvent(
        const UnknownEngineEvent('after_dispose'),
      ),
      returnsNormally,
    );
  });
}
