import 'dart:async';
import 'dart:convert';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/features/chat/composer/composer_notice.dart';
import 'package:bistre_app/features/chat/feed/content_direction.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/settings_fixtures.dart' show sendKeyChord;
import '../support/shell_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart' show tapVisible;
import '../support/test_helpers.dart';

Future<void> _drainMicrotasks() async {
  for (var i = 0; i < 8; i++) {
    await Future<void>.microtask(() {});
  }
}

void _wireTitleAndForkStubs(RecordingStubGateway gw) {
  gw.on<EngineThread>('generateThreadTitle', (c) {
    final tid = c.arg(0)! as String;
    final i = gw.threads.indexWhere((t) => t.id == tid);
    final o = gw.threads[i];
    return gw.threads[i] = EngineThread(
      id: o.id,
      workspaceId: o.workspaceId,
      title: 'Generated title',
      mode: o.mode,
      assistantId: o.assistantId,
      isPinned: o.isPinned,
      createdAtMs: o.createdAtMs,
      updatedAtMs: ++gw.clock,
    );
  });
  gw.on<EngineThread>('forkThread', (c) {
    final ts = ++gw.clock;
    final fork = EngineThread(
      id: 'thread-fork-${gw.threads.length + 1}',
      workspaceId: 'ws-default',
      title: 'Branched chat',
      mode: 'act',
      createdAtMs: ts,
      updatedAtMs: ts,
    );
    gw.threads.add(fork);
    return fork;
  });
}

void main() {
  testWidgets(
    'unseen completed reply stays marked unread after restart until opened',
    (t) async {
      final (gw, unseen, never, seen) = await seedUnreadRunsGateway();
      await withShell(t, gw: gw, (s) async {
        final c = s.controller, rs = c.threadRunState;
        const idle = ThreadRunState.idle;
        expect(
          (c.activeThread?.id, rs(unseen.id), rs(seen.id), rs(never.id)),
          (seen.id, ThreadRunState.doneUnread, idle, idle),
        );
        await pumpAct(t, () => c.selectThread(unseen.id), false);
        expect(
          (
            rs(unseen.id),
            await gw.getKvMeta('thread.last_viewed_rev:${unseen.id}'),
          ),
          (idle, '1'),
        );
      });
    },
  );

  testWidgets(
    'title generation dispatches, surfaces failures, follows direction, and uses locale',
    (t) async {
      const det = FolioController.extractDiagnosticDetail;
      const p = 'diag.provider.request_failed:http_400;reason=';
      expect(
        det(StateError('AnyhowException(${p}Step list required)')),
        'http_400;reason=Step list required',
      );
      expect(
        FolioController.extractDiagnosticReason(
          det('Exception: ${p}Field (x) invalid'),
        ),
        'Field (x) invalid',
      );
      expect(
        det('AnyhowException(diag.ota.verify_failed:sig_mismatch)'),
        'sig_mismatch',
      );

      final gw1 = seedTitleGen(
        title: 'Freshly Generated Title',
        msgs: const [
          'Tell me about Rust traits',
          'Traits define shared behavior.',
        ],
      );
      await withShell(t, gw: gw1, (s) async {
        final regen = iconButtonByLabel(s.t(L10nKey.threadRegenerateTitle));
        expect(regen, findsAtLeastNWidgets(1));
        await tapVisible(t, regen.first);
        expect(gw1.callsTo('generateThreadTitle'), hasLength(1));
        expect(s.controller.activeThread?.title, 'Freshly Generated Title');
        expect(find.text('Freshly Generated Title'), findsWidgets);
      });
      final gw2 = seedTitleGen(title: 'Auto First Turn Title');
      await withShell(t, gw: gw2, (s) async {
        final ok = await s.controller.submitPassage(
          'How does Rust ownership prevent data races?',
        );
        await t.pumpAndSettle();
        expect(
          (ok, s.controller.activeThread?.title),
          (true, 'Auto First Turn Title'),
        );
        expect(gw2.callsTo('generateThreadTitle'), hasLength(1));
      });
      const why = 'Model rejected title request';
      final gw3 = seedTitleGen(
        err: 'AnyhowException($p$why)',
        msgs: const ['Explain Raft consensus'],
      );
      await withShell(t, gw: gw3, (s) async {
        await tapVisible(
          t,
          iconButtonByLabel(s.t(L10nKey.threadRegenerateTitle)).first,
        );
        expect(find.byType(ComposerNotice), findsOne);
        expect(s.controller.lastDiagnosticReason, why);
        expect(find.textContaining(why), findsOne);
      });
      const ar = 'مرحبا بالعالم';
      await pumpThemed(
        t,
        const OwnDirection(text: ar, child: Text(ar)),
        withOverlay: false,
      );
      final dir = find
          .ancestor(
            of: find.byType(Text),
            matching: find.byType(Directionality),
          )
          .first;
      expect(t.widget<Directionality>(dir).textDirection, TextDirection.rtl);
      await withShell(t, (s) async {
        s.controller.defaultThreadTitle = 'محادثة جديدة';
        await pumpAct(t, s.controller.createNewFolio);
        expect(s.controller.activeThread?.title, 'محادثة جديدة');
      });
    },
  );

  testWidgets(
    'BistreApp CTA, Settings, provider CRUD, streaming DAG, Unlimited budget, OTA, and RTL',
    (t) async {
      final gw = seedTitleGen(
        title: 'Bistre Chat',
        connected: false,
        thread: false,
      );
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        void has(List<String> xs) {
          for (final x in xs) expect(find.text(x), findsOne);
        }

        Future<void> tapAll(List<String> xs) async {
          for (final x in xs) await tapVisible(t, find.text(x));
        }

        Finder edIn(String k) => find.descendant(
          of: find.byKey(Key(k)),
          matching: find.byType(EditableText),
        );

        expect(find.bySemanticsLabel('Send'), findsOne);
        has(const ['Connect an AI provider', 'Add API Key']);
        await tapVisible(t, find.text('Add API Key'));
        expect(find.text('Back to chat'), findsOne);
        for (final n in 'OpenAI,Google Gemini,Anthropic,OpenRouter'.split(','))
          expect(find.text(n), findsWidgets);
        await t.enterText(
          edIn('provider_api_key_input'),
          'sk-test-demo-key-9988',
        );
        await tapAll(const ['Save key', 'Load models', kTestChatModel]);
        await pumpAct(t, c.dismissToast);
        await tapVisible(t, find.text('Anthropic').first);
        await tapAll(const ['Delete provider', 'Click again to delete']);
        expect(find.text('Anthropic'), findsNothing);
        await pumpAct(t, () => c.setSettingsTab(SettingsTab.trust));
        final sw = find.byType(BistreSwitch).first;
        await tapVisible(t, sw);
        expect(t.widget<BistreSwitch>(sw).value, isTrue);
        await pumpAct(t, () => c.setSettingsTab(SettingsTab.updates));
        await tapVisible(t, find.text('Check for updates'));
        has(const ['Update available: v2.6.0', 'Verified']);
        await pumpAct(t, () => t.sendKeyEvent(LogicalKeyboardKey.escape));
        await t.enterText(edIn('composer_input'), 'Xin chào từ Bistre: مرحبا');
        await t.pump();
        await tapVisible(t, find.bySemanticsLabel('Send'));
        has(const ['Reply draft #1', 'fn main() {}']);
        await tapVisible(t, find.bySemanticsLabel('Try again').last);
        has(const ['Reply draft #2', '2 / 2']);
        await tapVisible(t, find.bySemanticsLabel('Previous version'));
        has(const ['Reply draft #1', '1 / 2']);
        await pumpAct(t, c.toggleInspector);
        expect(find.text('Export Markdown'), findsOne);
        await pumpAct(t, c.toggleInspector);
        const mods = [LogicalKeyboardKey.controlLeft];
        await sendKeyChord(t, mods, LogicalKeyboardKey.keyK);
        expect(find.text('Quick actions'), findsOne);
        await pumpAct(t, () => t.sendKeyEvent(LogicalKeyboardKey.escape));
        c.dismissToast();
        await openSettingsOn(s, SettingsTab.appearance);
        await scrollSettingsTo(t, find.text('Tiếng Việt'));
        await tapVisible(t, find.text('Tiếng Việt'));
        expect(find.text('Quay lại trò chuyện'), findsOne);
        await scrollSettingsTo(t, find.text('العربية'));
        await tapVisible(t, find.text('العربية'));
        final ar = find.text('العودة إلى المحادثة');
        expect(ar, findsOne);
        expect(Directionality.of(t.element(ar)), TextDirection.rtl);
        c.closeSettings();
      });
    },
  );

  testWidgets(
    'branch mutations guard stale switches, regen undo cancels target thread, and delete cleans split pane',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final a = gw.seedThread(title: 'Alpha', updatedAtMs: 2000);
      final b = gw.seedThread(title: 'Beta', updatedAtMs: 1000);
      final uA = gw.seedNode(threadId: a.id, role: 'user', content: 'Q-A');
      final rA = gw.seedNode(
        threadId: a.id,
        parentId: uA.id,
        role: 'assistant',
        content: 'R-A',
      );
      gw.seedNode(threadId: b.id, role: 'user', content: 'Q-B');
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        expect(c.activeThread?.id, a.id);

        // Stale edit completing after switching to Beta must not overwrite Beta's nodes.
        gw.gate('editUserNodeAndStream');
        final editFut = c.editUserMessageAndResend(uA.id, 'Edited Q-A');
        await c.selectThread(b.id);
        await pumpFrames(t);
        gw.release('editUserNodeAndStream');
        await editFut;
        await pumpFrames(t);
        expect(c.activeThread?.id, b.id);
        expect(c.visibleBranchNodes.single.content, 'Q-B');

        // Regenerate on Alpha, switch to Beta, tap Undo toast: cancels Alpha, never Beta.
        await c.selectThread(a.id);
        await pumpFrames(t);
        await c.regenerateFromAssistantNode(rA);
        gw.emit(RunStartedEvent(threadId: a.id, nodeId: 'r-new'));
        gw.emit(RunStartedEvent(threadId: b.id, nodeId: 'b-live'));
        await c.selectThread(b.id);
        await pumpFrames(t);
        c.toast.value?.onAction?.call();
        await pumpFrames(t);
        expect(
          gw.callsTo('cancelActiveRun').map((x) => x.arg(0)),
          contains(a.id),
        );
        expect(
          gw.callsTo('cancelActiveRun').map((x) => x.arg(0)),
          isNot(contains(b.id)),
        );

        // Deleting a thread open in SplitSecondaryPane clears its maps and closes split view.
        c.toggleSplitView(secondaryThreadId: a.id);
        c.attachLocalFile('/tmp/alpha.txt', threadId: a.id);
        expect((c.splitViewOpen, c.splitSecondaryThreadId), (true, a.id));
        await c.deleteThread(a.id);
        await pumpFrames(t);
        expect((c.splitViewOpen, c.splitSecondaryThreadId), (false, null));
        expect(c.isThreadStreaming(a.id), isFalse);
      });
    },
  );

  test('loadAgentWorkspaceConfig and loadThreadKvExtras batch KV reads concurrently', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final t1 = gw.seedThread(title: 'First', updatedAtMs: 100);
    final n1 = gw.seedNode(threadId: t1.id, role: 'user', content: 'Pinned');
    final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    await c.bootstrap('/tmp/test');
    await _drainMicrotasks();

    final wsPending = <String, Completer<String?>>{};
    gw.on<String?>('getKvMeta', (call) {
      final key = call.arg(0)! as String;
      return wsPending.putIfAbsent(key, Completer<String?>.new).future;
    });
    final wsFuture = c.loadAgentWorkspaceConfig();
    await _drainMicrotasks();
    expect(wsPending.keys.toSet(), <String>{
      'agent.workspace_root',
      'agent.web_search',
      'agent.tool_permissions',
      'agent.mcp_servers',
    });
    wsPending['agent.workspace_root']!.complete('/tmp/ws');
    wsPending['agent.web_search']!.complete('https://search.example.invalid');
    wsPending['agent.tool_permissions']!.complete('{"bash":"allow"}');
    wsPending['agent.mcp_servers']!.complete(
      jsonEncode(<Map<String, Object?>>[
        <String, Object?>{
          'id': 'mcp-1',
          'name': 'Docs',
          'endpoint': 'https://mcp.example.invalid',
          'enabled': true,
        },
      ]),
    );
    await wsFuture;
    expect(
      (c.appWorkspaceRootPath, c.webSearchEndpoint, c.mcpServers.single.id),
      ('/tmp/ws', 'https://search.example.invalid', 'mcp-1'),
    );

    wsPending.clear();
    gw.calls.clear();
    final gen = c.threadStore.threadGeneration;
    final emptyExtras = c.loadThreadKvExtras(t1.id, gen);
    await _drainMicrotasks();
    expect(wsPending.keys.toSet(), <String>{
      'thread_pinned_nodes:${t1.id}',
      'thread_spend_limit:${t1.id}',
      'thread_reply_prefill:${t1.id}',
    });
    wsPending['thread_pinned_nodes:${t1.id}']!.complete('[]');
    wsPending['thread_spend_limit:${t1.id}']!.complete('250000');
    wsPending['thread_reply_prefill:${t1.id}']!.complete('draft prefill');
    await emptyExtras;
    expect(gw.callsTo('listPinnedNodes'), isEmpty);
    expect(
      (c.threadStore.replyPrefill, c.threadStore.activeChatSpendLimitMicros),
      ('draft prefill', 250000),
    );

    wsPending.clear();
    gw.calls.clear();
    final pinnedExtras = c.loadThreadKvExtras(t1.id, gen);
    await _drainMicrotasks();
    wsPending['thread_pinned_nodes:${t1.id}']!.complete(
      jsonEncode(<String>[n1.id]),
    );
    wsPending['thread_spend_limit:${t1.id}']!.complete('');
    wsPending['thread_reply_prefill:${t1.id}']!.complete('with pin');
    await pinnedExtras;
    expect(gw.callsTo('listPinnedNodes').length, 1);
    expect(c.threadStore.pinnedNodeIds, <String>{n1.id});

    wsPending.clear();
    final staleExtras = c.loadThreadKvExtras(t1.id, gen);
    await _drainMicrotasks();
    c.threadStore.threadGeneration++;
    wsPending['thread_pinned_nodes:${t1.id}']!.complete('[]');
    wsPending['thread_spend_limit:${t1.id}']!.complete('999');
    wsPending['thread_reply_prefill:${t1.id}']!.complete('stale');
    await staleExtras;
    expect(c.threadStore.replyPrefill, 'with pin');

    c.dispose();
    await gw.shutdown();
  });

  test(
    'createNewFolio and onAppResumed dispatch independent reads concurrently',
    () async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..seedThread(title: 'Older', updatedAtMs: 5);
      final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      await c.bootstrap('/tmp/test');
      await _drainMicrotasks();
      gw.calls.clear();

      gw
        ..gate('listNodesWindow')
        ..gate('getHealth')
        ..gate('getStorageStats');
      final createFuture = c.createNewFolio(title: 'Fresh folio');
      await _drainMicrotasks();
      expect(gw.callsTo('listThreads'), isEmpty);
      expect(
        (
          gw.callsTo('listNodesWindow').length,
          gw.callsTo('getHealth').length,
          gw.callsTo('getStorageStats').length,
        ),
        (1, 1, 1),
      );
      gw
        ..release('listNodesWindow')
        ..release('getHealth')
        ..release('getStorageStats');
      await createFuture;
      expect(c.activeThread?.title, 'Fresh folio');

      final tid = c.activeThread!.id;
      c.session.liveRuns[tid] = 'live-node-1';
      gw.calls.clear();
      gw
        ..gate('notifyPowerEvent')
        ..gate('listAgentRuns')
        ..gate('pendingToolApprovals');
      final resumeFuture = c.onAppResumed();
      await _drainMicrotasks();
      expect(
        (
          gw.callsTo('notifyPowerEvent').length,
          gw.callsTo('listAgentRuns').length,
          gw.callsTo('pendingToolApprovals').length,
        ),
        (1, 1, 1),
      );
      gw
        ..release('notifyPowerEvent')
        ..release('listAgentRuns')
        ..release('pendingToolApprovals');
      await resumeFuture;
      expect(c.session.liveRuns, isEmpty);

      c.session.liveRuns[tid] = 'live-node-2';
      gw.calls.clear();
      gw.on<int>(
        'notifyPowerEvent',
        (_) => throw StateError('diag.power.unavailable'),
      );
      await c.onAppResumed();
      expect(
        (
          gw.callsTo('listAgentRuns').length,
          gw.callsTo('pendingToolApprovals').length,
        ),
        (1, 1),
      );
      expect(c.session.liveRuns, isEmpty);

      c.dispose();
      await gw.shutdown();
    },
  );

  test('all eight single-thread mutations update in place with zero listThreads calls', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    gw.assistants.add(
      const EngineAssistant(
        id: 'assistant-2',
        name: 'Reviewer',
        roleSubtitle: 'Code review',
        systemPrompt: 'Be concise.',
        defaultMode: 'act',
        badgeCode: 'RV',
        isBuiltin: false,
        createdAtMs: 1,
      ),
    );
    _wireTitleAndForkStubs(gw);
    gw.on<EngineNode>(
      'sendAndStreamReply',
      (call) => gw.seedNode(
        threadId: call.named['threadId']! as String,
        parentId: call.named['parentId'] as String?,
        role: 'user',
        content: call.named['userContent']! as String,
      ),
    );
    gw
      ..seedThread(title: 'First', updatedAtMs: 20)
      ..seedThread(title: 'Second', updatedAtMs: 10)
      ..clock = 100;
    final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    await c.bootstrap('/tmp/test');
    await _drainMicrotasks();
    gw.calls.clear();

    await c.createNewFolio(title: 'Third');
    final createdId = c.activeThread!.id;
    expect(c.threads.first.id, createdId);

    await c.renameThread(createdId, 'Renamed third');
    expect(c.activeThread?.title, 'Renamed third');

    await c.togglePinThread(createdId);
    expect(c.activeThread?.isPinned, isTrue);

    await c.updateActiveThreadOverrides(
      providerIdOverride: 'openai',
      modelIdOverride: kTestChatModel,
    );
    expect(c.activeThread?.modelIdOverride, kTestChatModel);

    await c.selectAssistant('assistant-2');
    expect(c.activeThread?.assistantId, 'assistant-2');

    expect(await c.submitPassage('Hello world'), isTrue);
    final userNodeId = c.nodes.firstWhere((n) => n.role == 'user').id;

    await c.regenerateThreadTitle(createdId);
    expect(c.activeThread?.title, 'Generated title');

    await c.branchIntoNewChat(userNodeId);
    expect(c.activeThread?.title, 'Branched chat');
    expect(gw.callsTo('listThreads'), isEmpty);

    c.dispose();
    await gw.shutdown();
  });

  test('upsertThread enforces SQLite ordering, skips pending deletes, and scales to 500 threads', () async {
    final store = ThreadStore(defaultThreadTitle: 'New chat');
    EngineThread make(String id, int ts, {bool pinned = false}) => EngineThread(
      id: id,
      workspaceId: 'ws-default',
      title: id,
      mode: 'act',
      isPinned: pinned,
      createdAtMs: ts,
      updatedAtMs: ts,
    );
    store
      ..threads = <EngineThread>[
        make('t3', 150, pinned: true),
        make('t2', 200),
        make('t1', 100),
      ]
      ..activeThread = make('t1', 100);
    store.upsertThread(make('t1', 300), reorder: true);
    expect(store.threads.map((t) => t.id).toList(), <String>['t3', 't1', 't2']);
    store.upsertThread(make('t2', 400, pinned: true), reorder: true);
    expect(store.threads.map((t) => t.id).toList(), <String>['t2', 't3', 't1']);
    store.upsertThread(make('t2', 400), reorder: true);
    expect(store.threads.map((t) => t.id).toList(), <String>['t3', 't2', 't1']);
    final timer = Timer(const Duration(seconds: 30), () {});
    addTearDown(timer.cancel);
    store.pendingThreadDeletes['t4'] = timer;
    store.upsertThread(make('t4', 500), reorder: true);
    expect(store.threads.any((t) => t.id == 't4'), isFalse);
    store.dispose();

    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    for (var i = 1; i <= 500; i++) {
      gw.seedThread(title: 'Thread $i', updatedAtMs: i * 10);
    }
    gw.clock = 6000;
    final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    await c.bootstrap('/tmp/test');
    await _drainMicrotasks();
    gw.calls.clear();

    final targetId = c.threads.last.id;
    await c.renameThread(targetId, 'Updated 1');
    await c.togglePinThread(targetId);
    await c.updateActiveThreadOverrides(
      threadId: targetId,
      modelIdOverride: kTestChatModel,
    );
    await c.createNewFolio(title: 'Thread 501');
    await c.submitPassage('Scale check');

    expect(gw.callsTo('listThreads'), isEmpty);
    expect((c.threads.length, c.threads.first.id), (501, targetId));
    expect(
      (c.threads.first.isPinned, c.threads[1].title),
      (true, 'Thread 501'),
    );

    c.dispose();
    await gw.shutdown();
  });
}
