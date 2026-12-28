import 'dart:async';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_context.dart';
import '../support/recording_stub_gateway.dart';
import '../support/render_projection_stub.dart';
import '../support/stub_defaults.dart';

Future<void> _drainMicrotasks() async {
  for (var i = 0; i < 8; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('thread switch executes <= 2 thread-load/viewed RPCs and 0 redundant projections', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final t1 = gw.seedThread(title: 'First', updatedAtMs: 20);
    final t2 = gw.seedThread(title: 'Second', updatedAtMs: 10);
    final u1 = gw.seedNode(threadId: t1.id, role: 'user', content: 'hi 1');
    gw.seedNode(
      threadId: t1.id,
      parentId: u1.id,
      role: 'assistant',
      content: 'reply 1',
    );
    final u2 = gw.seedNode(threadId: t2.id, role: 'user', content: 'hi 2');
    gw.seedNode(
      threadId: t2.id,
      parentId: u2.id,
      role: 'assistant',
      content: 'reply 2',
    );

    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(ctrl.dispose);
    await ctrl.lifecycleController.bootstrap('/tmp/test');
    await _drainMicrotasks();
    expect(ctrl.activeThread?.id, t1.id);

    gw.calls.clear();
    await ctrl.selectThread(t2.id);
    await _drainMicrotasks();

    final switchCalls = gw.calls
        .where((c) => c.method != 'contextBreakdown')
        .map((c) => c.method)
        .toList(growable: false);
    expect(switchCalls.length, lessThanOrEqualTo(2));
    expect(gw.callsTo('loadThreadSnapshot'), hasLength(1));
    expect(gw.callsTo('setKvMeta'), hasLength(1));
    expect(gw.callsTo('threadHistoryRev'), isEmpty);
    expect(gw.callsTo('getThreadRenderProjection'), isEmpty);
    for (final legacy in const <String>[
      'listNodesWindow',
      'listPendingSteering',
      'getContextStartPin',
      'listCheckpoints',
      'loadDraft',
      'getKvMeta',
      'listPinnedNodes',
      'listThreadGrounding',
      'listTodosForBranch',
      'listExcludedNodes',
      'getThreadGoal',
      'listChatFiles',
      'listBackgroundTasks',
    ]) {
      expect(gw.callsTo(legacy), isEmpty, reason: 'unexpected $legacy RPC');
    }
    expect(ctrl.renderProjection.threadId, t2.id);
    expect(ctrl.renderProjection.rows, isNotEmpty);

    // Toggling display prefs still triggers a fresh render projection.
    gw.calls.clear();
    await ctrl.applySettingMutation(
      const EngineSettingMutation.textValue('chat_density', 'compact'),
      quiet: true,
    );
    await _drainMicrotasks();
    expect(gw.callsTo('getThreadRenderProjection'), hasLength(1));
  });

  test('boot with BootSnapshot.activeRenderProjection skips redundant projection RPC', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final t1 = gw.seedThread(title: 'Booted', updatedAtMs: 30);
    final u1 = gw.seedNode(threadId: t1.id, role: 'user', content: 'hello');
    gw.seedNode(
      threadId: t1.id,
      parentId: u1.id,
      role: 'assistant',
      content: 'world',
    );
    final proj = buildStubRenderProjection(
      gw,
      EngineRenderProjectionRequest(threadId: t1.id),
    );
    gw.on<EngineBootSnapshot>(
      'initAndLoadBootSnapshot',
      (_) => EngineBootSnapshot(
        health: testHealth(gw),
        settings: gw.settings,
        providers: gw.providers,
        assistants: gw.assistants,
        threads: gw.threads,
        activeThreadId: t1.id,
        activeNodes: gw.nodesOf(t1.id),
        activeRenderProjection: proj,
        activeHistoryRev: 2,
      ),
    );

    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(ctrl.dispose);
    await ctrl.lifecycleController.bootstrap('/tmp/test');
    await _drainMicrotasks();

    expect(ctrl.activeThread?.id, t1.id);
    expect(ctrl.renderProjection.threadId, t1.id);
    expect(ctrl.renderProjection.rows, isNotEmpty);
    expect(gw.callsTo('getThreadRenderProjection'), isEmpty);
    expect(gw.callsTo('threadHistoryRev'), isEmpty);
  });

  test('RunFinishedEvent refreshes active thread via loadThreadSnapshot without legacy fanout', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final t1 = gw.seedThread(title: 'Streaming', updatedAtMs: 40);
    final u1 = gw.seedNode(threadId: t1.id, role: 'user', content: 'run');
    final a1 = gw.seedNode(
      threadId: t1.id,
      parentId: u1.id,
      role: 'assistant',
      content: 'done',
    );

    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(ctrl.dispose);
    await ctrl.lifecycleController.bootstrap('/tmp/test');
    await _drainMicrotasks();

    ctrl.session.upsertStartedRun(t1.id, a1.id, 100);
    gw.calls.clear();
    gw.emit(RunFinishedEvent(threadId: t1.id, nodeId: a1.id, cancelled: false));
    await _drainMicrotasks();

    expect(gw.callsTo('loadThreadSnapshot'), hasLength(1));
    expect(gw.callsTo('getThreadRenderProjection'), isEmpty);
    for (final legacy in const <String>[
      'listThreadGrounding',
      'listTodosForBranch',
      'listExcludedNodes',
      'getThreadGoal',
      'listChatFiles',
      'listCheckpoints',
      'listNodesWindow',
      'listPendingSteering',
    ]) {
      expect(gw.callsTo(legacy), isEmpty, reason: 'unexpected $legacy RPC');
    }
  });

  test('MarkdownFolioView parse cache enforces 4 MiB byte cap and clears on thread switch', () async {
    MarkdownFolioView.debugClearParseCache();
    addTearDown(MarkdownFolioView.debugClearParseCache);

    // Each ~24 KB Markdown doc (<= 32768 chars) produces ~100+ KB estimated bytes
    // across UTF-16 source + DisplayFrame blocks, hitting the 4 MiB cap well
    // before the 128-entry count cap.
    const blockLine = 'Lorem ipsum dolor sit amet **bold** and `code` line.\n';
    for (var i = 0; i < 90; i++) {
      final doc = '# Doc $i\n\n${blockLine * 420}';
      expect(doc.length, lessThanOrEqualTo(32768));
      MarkdownFolioView.parseBlocks(doc);
      expect(
        MarkdownFolioView.debugParseCacheBytes,
        lessThanOrEqualTo(MarkdownFolioView.kMaxCacheBytes),
      );
    }
    expect(MarkdownFolioView.debugParseCacheBytes, greaterThan(0));
    expect(MarkdownFolioView.debugParseCacheEntries, lessThan(90));

    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final t1 = gw.seedThread(title: 'First', updatedAtMs: 20);
    final t2 = gw.seedThread(title: 'Second', updatedAtMs: 10);
    gw.seedNode(threadId: t1.id, role: 'user', content: 'a');
    gw.seedNode(threadId: t2.id, role: 'user', content: 'b');

    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(ctrl.dispose);
    await ctrl.lifecycleController.bootstrap('/tmp/test');
    await _drainMicrotasks();

    MarkdownFolioView.parseBlocks('# Cached on thread 1\n\nHello world.');
    expect(MarkdownFolioView.debugParseCacheEntries, greaterThan(0));
    expect(MarkdownFolioView.debugParseCacheBytes, greaterThan(0));

    await ctrl.selectThread(t2.id);
    await _drainMicrotasks();
    expect(MarkdownFolioView.debugParseCacheEntries, 0);
    expect(MarkdownFolioView.debugParseCacheBytes, 0);
  });

  test('ThreadStore spend and leaf queries work without visibleNodes cache and idle eviction clears caches', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final t1 = gw.seedThread(title: 'Budget', updatedAtMs: 50);
    final u1 = gw.seedNode(threadId: t1.id, role: 'user', content: 'hi');
    final a1 = gw.seedNode(
      threadId: t1.id,
      parentId: u1.id,
      role: 'assistant',
      content: 'reply',
      meta: const <String, Object?>{
        'input_tokens': 10,
        'output_tokens': 20,
        'cost_micros': 1250,
      },
    );

    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(ctrl.dispose);
    await ctrl.lifecycleController.bootstrap('/tmp/test');
    await _drainMicrotasks();

    expect(ctrl.threadStore.lastVisibleNodeId, a1.id);
    expect(ctrl.threadStore.computeLoadedNodesSpendMicros(), 1250);

    final materializedBefore = ctrl.threadStore.visibleBranchNodes;
    expect(materializedBefore, hasLength(2));
    MarkdownFolioView.parseBlocks('# Idle check\n\nCached markdown.');
    expect(MarkdownFolioView.debugParseCacheEntries, greaterThan(0));

    evictTransientCachesForIdle();
    ctrl.threadStore.clearTransientCaches();
    expect(MarkdownFolioView.debugParseCacheEntries, 0);
    expect(
      identical(ctrl.threadStore.visibleBranchNodes, materializedBefore),
      isFalse,
    );
    expect(ctrl.threadStore.computeLoadedNodesSpendMicros(), 1250);
  });

  test('stale streaming refreshAfterRun resolving after RunFinishedEvent does not leave streaming_turn row', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final t1 = gw.seedThread(title: 'Chat', updatedAtMs: 60);
    final u1 = gw.seedNode(threadId: t1.id, role: 'user', content: 'hiiii');
    final a1 = gw.seedNode(
      threadId: t1.id,
      parentId: u1.id,
      role: 'assistant',
      content: "heyyy Baros, what's up?",
    );

    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(ctrl.dispose);
    await ctrl.lifecycleController.bootstrap('/tmp/test');
    await _drainMicrotasks();

    ctrl.session.upsertStartedRun(t1.id, a1.id, 100);
    expect(ctrl.isStreaming, isTrue);

    final staleGate = Completer<EngineThreadSnapshot>();
    var snapCalls = 0;
    gw.on<EngineThreadSnapshot>('loadThreadSnapshot', (call) async {
      final req = call.arg(0)! as EngineThreadSnapshotRequest;
      snapCalls++;
      if (snapCalls == 1) {
        expect(req.isStreaming, isTrue);
        return staleGate.future;
      }
      return buildStubThreadSnapshot(gw, req);
    });

    final staleRefresh = ctrl.threadActivationController.refreshAfterRun(t1.id);
    await _drainMicrotasks();

    gw.emit(RunFinishedEvent(threadId: t1.id, nodeId: a1.id, cancelled: false));
    await _drainMicrotasks();
    expect(ctrl.isStreaming, isFalse);

    staleGate.complete(
      buildStubThreadSnapshot(
        gw,
        EngineThreadSnapshotRequest(threadId: t1.id, isStreaming: true),
      ),
    );
    await staleRefresh;
    await _drainMicrotasks();

    expect(ctrl.isStreaming, isFalse);
    expect(
      ctrl.renderProjection.rows.any((r) => r.kind == 'streaming_turn'),
      isFalse,
    );
    expect(ctrl.renderProjection.rows, hasLength(2));
    expect(ctrl.renderProjection.rows.last.style.showBottomDivider, isFalse);
  });

  test('streaming refreshAfterRun whose runs snapshot clears active run re-projects without streaming_turn', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final t1 = gw.seedThread(title: 'Chat', updatedAtMs: 70);
    final u1 = gw.seedNode(threadId: t1.id, role: 'user', content: 'hiiii');
    final a1 = gw.seedNode(
      threadId: t1.id,
      parentId: u1.id,
      role: 'assistant',
      content: "heyyy Baros, what's up?",
    );

    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(ctrl.dispose);
    await ctrl.lifecycleController.bootstrap('/tmp/test');
    await _drainMicrotasks();

    ctrl.session.agentRuns = <EngineAgentRun>[
      EngineAgentRun(
        id: 'run-1',
        threadId: t1.id,
        rootNodeId: a1.id,
        status: EngineRunStatus.running,
        mode: 'act',
        stepIndex: 0,
        maxSteps: 8,
        unattendedPolicy: 'ask',
        lastHeartbeatMs: 100,
        costMicros: 0,
        createdAtMs: 100,
        updatedAtMs: 100,
      ),
    ];
    expect(ctrl.isStreaming, isTrue);

    await ctrl.threadActivationController.refreshAfterRun(t1.id);
    await _drainMicrotasks();

    expect(ctrl.isStreaming, isFalse);
    expect(
      ctrl.renderProjection.rows.any((r) => r.kind == 'streaming_turn'),
      isFalse,
    );
    expect(ctrl.renderProjection.rows, hasLength(2));
    expect(ctrl.renderProjection.rows.last.style.showBottomDivider, isFalse);
  });
}
