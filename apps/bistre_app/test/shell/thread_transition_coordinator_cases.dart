import 'dart:async';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/recording_stub_gateway.dart';
import '../support/stub_defaults.dart';

Future<void> _drainMicrotasks() async {
  for (var i = 0; i < 8; i++) {
    await Future<void>.microtask(() {});
  }
}

void registerThreadTransitionCoordinatorTests() {
  test('rapid double switch with pending draft commits only newest thread even if older resumes last', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final threadA = gw.seedThread(title: 'Thread A', updatedAtMs: 300);
    final threadB = gw.seedThread(title: 'Thread B', updatedAtMs: 200);
    final threadC = gw.seedThread(title: 'Thread C', updatedAtMs: 100);
    gw
      ..seedNode(threadId: threadA.id, role: 'user', content: 'Message A')
      ..seedNode(threadId: threadB.id, role: 'user', content: 'Message B')
      ..seedNode(threadId: threadC.id, role: 'user', content: 'Message C');
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    await ctrl.lifecycleController.bootstrap('/tmp/test');
    await _drainMicrotasks();
    expect(ctrl.activeThread?.id, threadA.id);

    final snapGates = <String, Completer<void>>{
      threadB.id: Completer<void>(),
      threadC.id: Completer<void>(),
    };
    gw.on<EngineThreadSnapshot>('loadThreadSnapshot', (call) async {
      final req = call.arg(0)! as EngineThreadSnapshotRequest;
      final gate = snapGates[req.threadId];
      if (gate != null) await gate.future;
      return buildStubThreadSnapshot(gw, req);
    });
    gw.gate('saveDraft');

    ctrl.composerDraftController.scheduleDraftSave('draft from A');
    final switchB = ctrl.selectThread(threadB.id);
    await _drainMicrotasks();
    expect(ctrl.isSwitchingThread, isTrue);
    expect(
      gw
          .callsTo('loadThreadSnapshot')
          .any(
            (call) =>
                (call.arg(0)! as EngineThreadSnapshotRequest).threadId ==
                threadB.id,
          ),
      isTrue,
    );

    final switchC = ctrl.selectThread(threadC.id);
    await _drainMicrotasks();
    snapGates[threadC.id]!.complete();
    await switchC;
    expect(ctrl.activeThread?.id, threadC.id);

    snapGates[threadB.id]!.complete();
    await switchB;
    gw.release('saveDraft');
    await ctrl.threadStore.transitions.awaitAllDraftSaves();

    expect(ctrl.activeThread?.id, threadC.id);
    expect(ctrl.nodes.single.content, 'Message C');
    expect(ctrl.isSwitchingThread, isFalse);
    expect(gw.drafts[threadA.id], 'draft from A');

    ctrl.dispose();
    await gw.shutdown();
  });

  test('submitPassage returns false immediately after activateThread starts while departing draft write is pending', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final threadA = gw.seedThread(title: 'Thread A', updatedAtMs: 200);
    final threadB = gw.seedThread(title: 'Thread B', updatedAtMs: 100);
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    await ctrl.lifecycleController.bootstrap('/tmp/test');
    await _drainMicrotasks();
    expect(ctrl.activeThread?.id, threadA.id);

    ctrl.composerDraftController.scheduleDraftSave('unsaved departing draft');
    gw
      ..gate('saveDraft')
      ..gate('loadThreadSnapshot');

    final switchFuture = ctrl.threadActivationController.activateThread(
      threadB,
    );
    expect(ctrl.isSwitchingThread, isTrue);
    final sent = await ctrl.submitPassage('should be blocked');
    expect(sent, isFalse);
    expect(gw.callsTo('sendAndStreamReply'), isEmpty);

    gw
      ..release('loadThreadSnapshot')
      ..release('saveDraft');
    await switchFuture;
    await ctrl.threadStore.transitions.awaitAllDraftSaves();

    expect(ctrl.activeThread?.id, threadB.id);
    expect(ctrl.isSwitchingThread, isFalse);
    expect(gw.drafts[threadA.id], 'unsaved departing draft');

    ctrl.dispose();
    await gw.shutdown();
  });

  test('deleteThread during suspended activateThread prevents deleted thread from committing', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final threadA = gw.seedThread(title: 'Thread A', updatedAtMs: 200);
    final threadB = gw.seedThread(title: 'Thread B', updatedAtMs: 100);
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    await ctrl.lifecycleController.bootstrap('/tmp/test');
    await _drainMicrotasks();
    expect(ctrl.activeThread?.id, threadA.id);

    gw.gate('loadThreadSnapshot');
    final switchB = ctrl.threadActivationController.activateThread(threadB);
    await _drainMicrotasks();
    expect(ctrl.isSwitchingThread, isTrue);

    await ctrl.threadController.deleteThread(threadB.id);
    gw.release('loadThreadSnapshot');
    await switchB;

    expect(ctrl.activeThread?.id, threadA.id);
    expect(ctrl.isSwitchingThread, isFalse);
    expect(ctrl.threads.any((t) => t.id == threadB.id), isFalse);

    ctrl.dispose();
    await gw.shutdown();
  });

  test('clearAllThreads during suspended activateThread prevents cleared thread from committing', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final threadA = gw.seedThread(title: 'Thread A', updatedAtMs: 200);
    final threadB = gw.seedThread(title: 'Thread B', updatedAtMs: 100);
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    await ctrl.lifecycleController.bootstrap('/tmp/test');
    await _drainMicrotasks();
    expect(ctrl.activeThread?.id, threadA.id);

    final gateB = Completer<void>();
    gw.on<EngineThreadSnapshot>('loadThreadSnapshot', (call) async {
      final req = call.arg(0)! as EngineThreadSnapshotRequest;
      if (req.threadId == threadB.id) await gateB.future;
      return buildStubThreadSnapshot(gw, req);
    });

    final switchB = ctrl.threadActivationController.activateThread(threadB);
    await _drainMicrotasks();
    expect(ctrl.isSwitchingThread, isTrue);

    await ctrl.threadController.clearAllThreads();
    final freshId = ctrl.activeThread?.id;
    expect(freshId, isNotNull);
    expect(freshId, isNot(threadB.id));

    gateB.complete();
    await switchB;

    expect(ctrl.activeThread?.id, freshId);
    expect(ctrl.isSwitchingThread, isFalse);

    ctrl.dispose();
    await gw.shutdown();
  });

  test('switching A to B and back to A awaits in-flight saveDraft and loads latest draft', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final threadA = gw.seedThread(title: 'Thread A', updatedAtMs: 200);
    final threadB = gw.seedThread(title: 'Thread B', updatedAtMs: 100);
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    await ctrl.lifecycleController.bootstrap('/tmp/test');
    await _drainMicrotasks();
    gw.calls.clear();

    ctrl.composerDraftController.scheduleDraftSave('latest draft A');
    gw.gate('saveDraft');

    final switchB = ctrl.selectThread(threadB.id);
    await _drainMicrotasks();
    final switchBackA = ctrl.selectThread(threadA.id);
    await _drainMicrotasks();

    expect(
      gw
          .callsTo('loadThreadSnapshot')
          .any(
            (call) =>
                (call.arg(0)! as EngineThreadSnapshotRequest).threadId ==
                threadA.id,
          ),
      isFalse,
    );

    gw.release('saveDraft');
    await Future.wait<void>(<Future<void>>[switchB, switchBackA]);

    expect(ctrl.activeThread?.id, threadA.id);
    expect(ctrl.threadStore.restoredDraft, 'latest draft A');

    ctrl.dispose();
    await gw.shutdown();
  });

  test('shutdownEngine waits for keyed background draft writes before calling shutdown', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final threadA = gw.seedThread(title: 'Thread A', updatedAtMs: 200);
    final threadB = gw.seedThread(title: 'Thread B', updatedAtMs: 100);
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    await ctrl.lifecycleController.bootstrap('/tmp/test');
    await _drainMicrotasks();

    final timeline = <String>[];
    final saveGate = Completer<void>();
    gw
      ..on<void>('saveDraft', (call) async {
        await saveGate.future;
        gw.drafts[call.arg(0)! as String] = call.arg(1)! as String;
        timeline.add('saveDraft:${call.arg(0)}');
      })
      ..on<void>('shutdown', (_) {
        timeline.add('shutdown');
      });

    ctrl.composerDraftController.scheduleDraftSave('background draft A');
    final switchB = ctrl.selectThread(threadB.id);
    await _drainMicrotasks();

    final shutdownFuture = ctrl.lifecycleController.shutdownEngine();
    await _drainMicrotasks();
    expect(timeline, isEmpty);

    saveGate.complete();
    await Future.wait<void>(<Future<void>>[switchB, shutdownFuture]);

    expect(timeline, <String>['saveDraft:${threadA.id}', 'shutdown']);
    expect(gw.drafts[threadA.id], 'background draft A');

    ctrl.dispose();
  });
}
