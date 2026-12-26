import 'dart:async';
import 'dart:convert';

import 'package:bistre_app/app/app_appearance.dart';
import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/chat/composer/composer_notice.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/settings/shell/settings_workspace.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/screen/folio_shell_parts.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';
import 'onboarding_verify_picker_cases.dart';
import 'shell_nav_notice_cases.dart';
import 'thread_transition_coordinator_cases.dart';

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
    'selectThread batches deferred extras into at most one rebuild per region',
    (tester) async {
      final (gw, first, second) = seedThreadPair(
        'First',
        'Second',
        firstMsg: 'hello',
      );
      final firstId = first.id;
      final secondId = second.id;
      gw
        ..kvMeta['thread_spend_limit:$secondId'] = '2500000'
        ..on<List<EngineGroundingSource>>(
          'listThreadGrounding',
          (c) => c.arg(0) == secondId ? _kTestGrounding : const [],
        )
        ..on<List<EngineChatFile>>(
          'listChatFiles',
          (c) => c.arg(0) == secondId ? _kTestChatFiles : const [],
        )
        ..on<List<EngineBackgroundTask>>(
          'listBackgroundTasks',
          (c) => c.args['threadId'] == secondId ? _kTestBgTasks : const [],
        );

      await withShell(tester, gw: gw, (shell) async {
        final ctrl = shell.controller;
        expect(ctrl.activeThread?.id, firstId);
        for (final m in _kGatedExtras) {
          gw.gate(m);
        }

        await ctrl.selectThread(secondId);
        await tester.pump();

        final counter = _RegionRebuildCounter()..attach();

        // Release each deferred extra on a separate frame to simulate staggered FFI completions.
        for (var i = 0; i < _kGatedExtras.length - 1; i++) {
          gw.release(_kGatedExtras[i]);
          await tester.pump();
          expect(counter.feed, 0);
          expect(counter.composer, 0);
          expect(counter.sidebar, 0);
          expect(counter.header, 0);
        }

        gw.release(_kGatedExtras.last);
        await tester.pump();
        await tester.pump();

        expect(counter.feed, lessThanOrEqualTo(1));
        expect(counter.composer, lessThanOrEqualTo(1));
        expect(counter.sidebar, lessThanOrEqualTo(1));
        expect(counter.header, lessThanOrEqualTo(1));
        expect(ctrl.threadBranchController.groundingFor('n1'), hasLength(1));
        expect(ctrl.libraryController.chatFiles, hasLength(1));
        expect(ctrl.backgroundTasks, hasLength(1));
        expect(ctrl.activeChatSpendLimitMicros, 2500000);
      });
    },
  );

  testWidgets(
    'deferred thread extras discard stale completions after switching threads',
    (tester) async {
      final (gw, first, second) = seedThreadPair(
        'First',
        'Second',
        firstMsg: 'hello',
      );
      final firstId = first.id;
      final secondId = second.id;
      gw.on<List<EngineChatFile>>(
        'listChatFiles',
        (c) => c.arg(0) == secondId ? _kTestChatFiles : const [],
      );

      await withShell(tester, gw: gw, (shell) async {
        final ctrl = shell.controller;
        gw.gate('listChatFiles');

        await ctrl.selectThread(secondId);
        await tester.pump();

        await ctrl.selectThread(firstId);
        await tester.pump();

        gw.release('listChatFiles');
        await tester.pump();
        await tester.pump();

        expect(ctrl.activeThread?.id, firstId);
        expect(ctrl.libraryController.chatFiles, isEmpty);
      });
    },
  );

  testWidgets(
    'catalog and backgroundTasks mutations do not rebuild FolioMessageFeed or FolioSidebar',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<List<EngineChatFile>>('listChatFiles', (_) => _kTestChatFiles)
        ..on<List<EngineBackgroundTask>>(
          'listBackgroundTasks',
          (_) => _kTestBgTasks,
        );

      await withShell(tester, gw: gw, (shell) async {
        final ctrl = shell.controller;
        final counter = _RegionRebuildCounter()..attach();

        ctrl.catalog.notify();
        await tester.pump();
        await ctrl.refreshChatFiles();
        await tester.pump();

        ctrl.session.chatState.backgroundTasks = _kTestBgTasks;
        ctrl.session.notify();
        await tester.pump();
        await ctrl.sessionOpsController.refreshBackgroundTasks();
        await tester.pump();

        expect(counter.feed, 0);
        expect(counter.sidebar, 0);
        expect(counter.composer, 0);

        ctrl.threadStore.notify();
        await tester.pump();
        expect(counter.feed, greaterThan(0));

        counter.reset();
        ctrl.session.notifySidebarRun();
        await tester.pump();
        expect(counter.sidebar, greaterThan(0));
        expect(counter.feed, 0);
      });
    },
  );

  test(
    'non-preference notifications skip currentAppearance and syncContextUsage',
    () async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = _CountingFolioController(gateway: gw);
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });

      await ctrl.lifecycleController.bootstrap('memory');
      final initialAppearance = ctrl.appearance.value;
      ctrl
        ..appearanceBuildCount = 0
        ..contextUsageSyncCount = 0;

      ctrl.notify(StoreMask.catalog);
      ctrl.notify(StoreMask.run);
      ctrl.notify(StoreMask.media);
      ctrl.notify(StoreMask.thread);
      await ctrl.sessionOpsController.refreshBackgroundTasks();
      await ctrl.refreshChatFiles();

      expect(ctrl.appearanceBuildCount, 0);
      expect(ctrl.contextUsageSyncCount, 0);
      expect(identical(ctrl.appearance.value, initialAppearance), isTrue);

      ctrl.toggleTheme();
      await _drainMicrotasks();
      expect(ctrl.appearanceBuildCount, 1);
      expect(ctrl.contextUsageSyncCount, 0);
      expect(ctrl.appearance.value, isNot(equals(initialAppearance)));

      ctrl.notify(StoreMask.thread | StoreMask.contextUsage);
      expect(ctrl.appearanceBuildCount, 1);
      expect(ctrl.contextUsageSyncCount, 1);
    },
  );

  test('loadAgentWorkspaceConfig and loadThreadKvExtras batch KV reads concurrently', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final t1 = gw.seedThread(title: 'First', updatedAtMs: 100);
    final n1 = gw.seedNode(threadId: t1.id, role: 'user', content: 'Pinned');
    final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    await c.lifecycleController.bootstrap('/tmp/test');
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
      'agent.shell_prefix_allowlist',
      'agent.mcp_servers',
    });
    wsPending['agent.workspace_root']!.complete('/tmp/ws');
    wsPending['agent.web_search']!.complete('https://search.example.invalid');
    wsPending['agent.tool_permissions']!.complete('{"bash":"allow"}');
    wsPending['agent.shell_prefix_allowlist']!.complete(
      '{"/tmp/ws":["cargo test"]}',
    );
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
    await _drainMicrotasks();
    expect(wsPending.containsKey('mcp.tools_cache:mcp-1'), isTrue);
    wsPending['mcp.tools_cache:mcp-1']!.complete('[{"name":"search_docs"}]');
    await wsFuture;
    expect(
      (
        c.threadStore.workspaceRootPath,
        c.webSearchEndpoint,
        c.mcpServers.single.id,
      ),
      ('/tmp/ws', 'https://search.example.invalid', 'mcp-1'),
    );
    expect(
      c.threadWorkspaceController.shellPrefixAllowlist['/tmp/ws'],
      <String>['cargo test'],
    );
    expect(c.catalog.mcpCachedTools['mcp-1'], <String>['search_docs']);

    wsPending.clear();
    gw.calls.clear();
    final gen = c.threadEpoch;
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
    c.threadStore.transitions.cancelAll();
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
      await c.lifecycleController.bootstrap('/tmp/test');
      await _drainMicrotasks();
      gw.calls.clear();

      gw
        ..gate('loadThreadSnapshot')
        ..gate('getHealth')
        ..gate('getStorageStats');
      final createFuture = c.createNewFolio(title: 'Fresh folio');
      await _drainMicrotasks();
      expect(gw.callsTo('listThreads'), isEmpty);
      expect(
        (
          gw.callsTo('loadThreadSnapshot').length,
          gw.callsTo('getHealth').length,
          gw.callsTo('getStorageStats').length,
        ),
        (1, 1, 1),
      );
      gw
        ..release('loadThreadSnapshot')
        ..release('getHealth')
        ..release('getStorageStats');
      await createFuture;
      expect(c.activeThread?.title, 'Fresh folio');

      final tid = c.activeThread!.id;
      c.session.upsertStartedRun(tid, 'live-node-1', 100);
      gw.calls.clear();
      gw
        ..gate('notifyPowerEvent')
        ..gate('listAgentRuns')
        ..gate('pendingToolApprovals');
      final resumeFuture = c.lifecycleController.onAppResumed();
      await _drainMicrotasks();
      expect(
        (
          gw.callsTo('notifyPowerEvent').length,
          gw.callsTo('listAgentRuns').length,
          gw.callsTo('pendingToolApprovals').length,
        ),
        (1, 2, 1),
      );
      gw
        ..release('notifyPowerEvent')
        ..release('listAgentRuns')
        ..release('pendingToolApprovals');
      await resumeFuture;
      expect(c.session.activeRunThreadIds(), isEmpty);

      c.session.upsertStartedRun(tid, 'live-node-2', 200);
      gw.calls.clear();
      gw.on<int>(
        'notifyPowerEvent',
        (_) => throw StateError('diag.power.unavailable'),
      );
      await c.lifecycleController.onAppResumed();
      expect(
        (
          gw.callsTo('listAgentRuns').length,
          gw.callsTo('pendingToolApprovals').length,
        ),
        (2, 1),
      );
      expect(c.session.activeRunThreadIds(), isEmpty);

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
    await c.lifecycleController.bootstrap('/tmp/test');
    await _drainMicrotasks();
    gw.calls.clear();

    await c.createNewFolio(title: 'Third');
    final createdId = c.activeThread!.id;
    expect(c.threads.first.id, createdId);

    await c.threadController.renameThread(createdId, 'Renamed third');
    expect(c.activeThread?.title, 'Renamed third');

    await c.threadController.togglePinThread(createdId);
    expect(c.activeThread?.isPinned, isTrue);

    await c.threadController.updateActiveThreadOverrides(
      providerIdOverride: 'openai',
      modelIdOverride: kTestChatModel,
    );
    expect(c.activeThread?.modelIdOverride, kTestChatModel);

    await c.assistantCatalogController.selectAssistant('assistant-2');
    expect(c.activeThread?.assistantId, 'assistant-2');

    expect(await c.submitPassage('Hello world'), isTrue);
    final userNodeId = c.nodes.firstWhere((n) => n.role == 'user').id;

    await c.threadController.regenerateThreadTitle(createdId);
    expect(c.activeThread?.title, 'Generated title');

    await c.threadController.branchIntoNewChat(userNodeId);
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
    store.dispose();

    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    for (var i = 1; i <= 500; i++) {
      gw.seedThread(title: 'Thread $i', updatedAtMs: i * 10);
    }
    gw.clock = 6000;
    final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    await c.lifecycleController.bootstrap('/tmp/test');
    await _drainMicrotasks();
    expect(c.threads.length, ThreadStore.kBootThreadsPageSize);
    await c.threadController.ensureAllThreadsLoaded();
    gw.calls.clear();

    final targetId = c.threads.last.id;
    await c.threadController.renameThread(targetId, 'Updated 1');
    await c.threadController.togglePinThread(targetId);
    await c.threadController.updateActiveThreadOverrides(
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

  test('Provider Settings mutations route failures to settingsDiagnostic and isolate chat', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final ctrl = FolioController(
      gateway: gw,
      defaultThreadTitle: 'New chat',
      isDevEnvironment: true,
    );
    await ctrl.lifecycleController.bootstrap('memory');
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });

    ctrl.openSettings(SettingsTab.providers);
    final pid = ctrl.providers.first.id;
    gw
      ..on<EngineProvider>(
        'createProvider',
        (_) => throw StateError('diag.storage.io_error: reason=create_failed'),
      )
      ..on<EngineProvider>(
        'importProviderShareCode',
        (_) => throw StateError('diag.provider.body_invalid'),
      )
      ..on<EngineProvider>(
        'setProviderApiKey',
        (_) => throw StateError('diag.storage.io_error: reason=vault_locked'),
      )
      ..on<EngineProvider>(
        'clearProviderApiKey',
        (_) => throw StateError('diag.storage.io_error'),
      )
      ..on<EngineProvider>(
        'updateProvider',
        (_) => throw StateError('diag.storage.disk_full'),
      );

    for (final (run, key) in <(Future<void> Function(), String)>[
      (
        () => ctrl.providerCatalogController.createProvider(
          name: 'Custom',
          dialect: 'openai',
          baseUrl: 'https://example.test/v1',
          defaultModel: kTestChatModel,
          iconSlug: 'server',
        ),
        'diag.storage.io_error',
      ),
      (
        () => ctrl.providerCatalogController.importProviderShareCode(
          'bistre://bad-code',
        ),
        'diag.provider.body_invalid',
      ),
      (
        () => ctrl.saveProviderApiKey(pid, 'sk-test-secret-1234567890'),
        'diag.storage.io_error',
      ),
      (
        () => ctrl.providerCatalogController.clearProviderApiKey(pid),
        'diag.storage.io_error',
      ),
      (
        () => ctrl.providerCatalogController.saveProviderConfig(
          providerId: pid,
          name: 'Updated',
        ),
        'diag.storage.disk_full',
      ),
    ]) {
      ctrl.clearSettingsDiagnostic();
      await run();
      expect(
        (
          ctrl.settingsDiagnostic?.key,
          ctrl.lastDiagnosticKey,
          ComposerNotice.shows(ctrl),
        ),
        (key, null, false),
      );
    }

    ctrl.closeSettings();
    expect(
      (ctrl.settingsDiagnostic, ComposerNotice.shows(ctrl)),
      (null, false),
    );
  });

  test('recordToolActivityFor caps payloads safely and endLiveRun evicts LRU threads', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final t0 = gw.seedThread(title: 'Active', updatedAtMs: 100);
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });
    await ctrl.lifecycleController.bootstrap('/tmp/test');

    final argsWithEmoji =
        '${'a' * (kMaxToolActivityArgsChars - 1)}\u{1F600}tail';
    final diffWithEmoji =
        '${'+' * (kMaxToolActivityDiffChars - 1)}\u{1F600}tail';
    ctrl.toolApprovalController.recordToolActivity(
      ToolActivityEntry(
        id: 'c0',
        toolName: 'edit_file',
        summary: 'edit',
        status: 'completed',
        argumentsJson: argsWithEmoji,
        outputText: 'x' * (kMaxToolActivityOutputChars + 50),
        diffText: diffWithEmoji,
        threadId: t0.id,
        runId: 'r0',
      ),
    );
    final capped = ctrl.session.toolActivitiesByThread[t0.id]!.single;
    expect(capped.argumentsJson.length, kMaxToolActivityArgsChars + 1);
    expect(capped.argumentsJson.endsWith('\u{1F600}'), isTrue);
    expect(capped.diffText!.length, kMaxToolActivityDiffChars + 1);
    expect(capped.diffText!.endsWith('\u{1F600}'), isTrue);
    expect(capped.outputText.length, kMaxToolActivityOutputChars);

    ctrl.session.upsertStartedRun('t-live', 'n-live', 100);
    ctrl.toolApprovalController.recordToolActivity(
      const ToolActivityEntry(
        id: 'c-live',
        toolName: 'shell',
        summary: 'live',
        status: 'running',
        threadId: 't-live',
        runId: 'r-live',
      ),
    );
    ctrl.toolApprovalController.recordToolActivity(
      const ToolActivityEntry(
        id: 'c-wait',
        toolName: 'shell',
        summary: 'wait',
        status: 'awaiting_approval',
        threadId: 't-wait',
        runId: 'r-wait',
      ),
    );

    const totalDone = kMaxRetainedToolActivityThreads + 2;
    for (var i = 0; i < totalDone; i++) {
      final tid = 't-done-$i';
      ctrl.session.upsertStartedRun(tid, 'n-$i', 200 + i);
      ctrl.toolApprovalController.recordToolActivity(
        ToolActivityEntry(
          id: 'c-$i',
          toolName: 'shell',
          summary: 'done $i',
          status: 'completed',
          threadId: tid,
          runId: 'r-$i',
        ),
      );
      ctrl.session.endLiveRun(tid);
    }

    final cache = ctrl.session.toolActivitiesByThread;
    expect(cache.containsKey(t0.id), isTrue);
    expect(cache.containsKey('t-live'), isTrue);
    expect(cache.containsKey('t-wait'), isTrue);
    expect(cache.containsKey('t-done-0'), isFalse);
    expect(cache.containsKey('t-done-1'), isFalse);
    for (var i = 2; i < totalDone; i++) {
      expect(cache.containsKey('t-done-$i'), isTrue);
    }
  });

  testWidgets(
    'background run events do not rebuild SettingsWorkspace while settings updates do',
    (tester) async {
      final (gw, _, second) = seedThreadPair(
        'First',
        'Second',
        firstMsg: 'hello',
      );
      await withShell(tester, gw: gw, (shell) async {
        final ctrl = shell.controller;
        ctrl.openSettings();
        await tester.pumpAndSettle();

        final counter = _RegionRebuildCounter()..attach();
        gw
          ..emit(RunStartedEvent(threadId: second.id, nodeId: 'bg-1'))
          ..emit(
            ToolExecutionUpdatedEvent(
              threadId: second.id,
              runId: 'r-bg',
              callId: 'c-bg',
              toolName: 'shell',
              summary: 'echo ok',
              status: 'completed',
              argumentsJson: '{}',
              riskTier: 'tier0_read_only',
              outputText: 'ok',
              durationMs: 5,
            ),
          )
          ..emit(
            NodeCommittedEvent(
              EngineNode(
                id: 'bg-node-1',
                threadId: second.id,
                role: 'assistant',
                content: 'Background reply',
                createdAtMs: 1000,
              ),
            ),
          );
        ctrl.notify(StoreMask.run);
        await tester.pump();
        expect(counter.settings, 0);

        ctrl.session.setSettingsDiagnostic('diag.storage.io_error');
        await tester.pump();
        expect(counter.settings, greaterThan(0));

        counter.reset();
        ctrl.clearSettingsDiagnostic();
        await tester.pump();
        expect(counter.settings, greaterThan(0));

        counter.reset();
        ctrl.catalog.notify();
        await tester.pump();
        expect(counter.settings, greaterThan(0));
      });
    },
  );
  registerOnboardingVerifyAndPickerTests();
  registerShellNoticeActionTests();
  registerThreadTransitionCoordinatorTests();
}

class _CountingFolioController extends FolioController {
  _CountingFolioController({required super.gateway})
    : super(defaultThreadTitle: 'New chat');

  int appearanceBuildCount = 0;
  int contextUsageSyncCount = 0;

  @override
  AppAppearance currentAppearance() {
    appearanceBuildCount++;
    return super.currentAppearance();
  }

  @override
  void syncContextUsage() {
    contextUsageSyncCount++;
    super.syncContextUsage();
  }
}

class _RegionRebuildCounter {
  int feed = 0;
  int composer = 0;
  int sidebar = 0;
  int header = 0;
  int settings = 0;

  void reset() {
    feed = 0;
    composer = 0;
    sidebar = 0;
    header = 0;
    settings = 0;
  }

  void attach() {
    final prev = debugOnRebuildDirtyWidget;
    debugOnRebuildDirtyWidget = (element, builtOnce) {
      prev?.call(element, builtOnce);
      final w = element.widget;
      if (w is FolioMessageFeed) feed++;
      if (w is FolioComposer) composer++;
      if (w is FolioSidebar) sidebar++;
      if (w is HeaderTitleRow) header++;
      if (w is SettingsWorkspace) settings++;
    };
    addTearDown(() => debugOnRebuildDirtyWidget = prev);
  }
}

const _kGatedExtras = <String>[
  'getKvMeta',
  'listThreadGrounding',
  'listExcludedNodes',
  'listChatFiles',
  'listBackgroundTasks',
];

const _kTestGrounding = <EngineGroundingSource>[
  EngineGroundingSource(
    nodeId: 'n1',
    url: 'https://example.com',
    title: 'Doc',
    citedText: 'snippet',
  ),
];

const _kTestChatFiles = <EngineChatFile>[
  EngineChatFile(
    nodeId: 'n1',
    fromUser: true,
    name: 'notes.md',
    mimeType: 'text/markdown',
    sizeBytes: 42,
    blobRelPath: 'blobs/notes.md',
    createdAtMs: 1,
  ),
];

const _kTestBgTasks = <EngineBackgroundTask>[
  EngineBackgroundTask(
    id: 'bg1',
    threadId: 't2',
    label: 'Echo',
    command: 'echo hi',
    status: 'running',
    startedAtMs: 1,
  ),
];
