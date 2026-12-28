import 'dart:async';
import 'dart:convert';
import 'dart:ui' show Tristate;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/feed/earlier_messages_button.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/model_picker/model_picker_popover.dart';
import 'package:bistre_app/features/settings/agent/agent_tools_settings_view.dart';
import 'package:bistre_app/features/settings/agent/android_termux_bridge_card.dart';
import 'package:bistre_app/features/settings/agent/web_search_settings_card.dart';
import 'package:bistre_app/features/settings/providers/model_picker_field.dart';
import 'package:bistre_app/features/settings/shell/settings_workspace.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/controller/kv_persistence_helper.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/settings_fixtures.dart';
import 'support/shell_harness.dart';
import 'support/test_helpers.dart';

/// A chat of [count] messages in one line (seeded synchronously to avoid async timer overhead).
(RecordingStubGateway, String) _longChat(int count) {
  final gateway = RecordingStubGateway(seedConnectedOpenAi: true);
  final chat = gateway.seedThread(title: 'Long', updatedAtMs: 1000);
  String? parent;
  for (var i = 0; i < count; i++) {
    final node = gateway.seedNode(
      threadId: chat.id,
      parentId: parent,
      role: i.isEven ? 'user' : 'assistant',
      content: 'message $i',
    );
    parent = node.id;
  }
  return (gateway, chat.id);
}

/// A long chat opens on its newest page (`kFeedPage = 60`) and loads older pages on request
/// or when a message that is not loaded is needed; a short chat loads whole.
void main() {
  test(
    'kFeedPage is 60 and controller paging enforces exact page boundaries',
    () async {
      expect(ThreadStore.kFeedPage, 60);
      expect(kFeedPage, 60);

      // Exact boundary: kFeedPage messages load whole with hasEarlierNodes == false.
      final (shortGw, shortId) = _longChat(kFeedPage);
      final shortCtrl = FolioController(
        gateway: shortGw,
        defaultThreadTitle: 'New chat',
        isDevEnvironment: true,
      );
      await shortCtrl.lifecycleController.bootstrap('memory');
      await shortCtrl.selectThread(shortId);
      expect(shortCtrl.nodes, hasLength(kFeedPage));
      expect(shortCtrl.hasEarlierNodes, isFalse);
      shortCtrl.dispose();
      await shortGw.shutdown();

      // Multi-page: partly loaded cost comes from ledger; reload keeps loaded pages.
      final (longGw, longId) = _longChat(kFeedPage * 3);
      longGw.on<int>('getThreadSpendMicros', (_) => 123456);
      final longCtrl = FolioController(
        gateway: longGw,
        defaultThreadTitle: 'New chat',
        isDevEnvironment: true,
      );
      await longCtrl.lifecycleController.bootstrap('memory');
      await longCtrl.selectThread(longId);
      expect(longCtrl.nodes, hasLength(kFeedPage));
      expect(longCtrl.hasEarlierNodes, isTrue);
      expect(longCtrl.visibleBranchNodes, hasLength(kFeedPage));
      expect(longCtrl.activeThreadSpendMicros, 123456);
      expect(longCtrl.branchInfoFor(longCtrl.visibleBranchNodes.first), isNull);

      await longCtrl.loadEarlierNodes();
      expect(longCtrl.nodes, hasLength(kFeedPage * 2));
      longGw.emit(
        RunFinishedEvent(threadId: longId, nodeId: 'x', cancelled: false),
      );
      await Future<void>.delayed(Duration.zero);
      expect(longCtrl.nodes, hasLength(kFeedPage * 2));
      expect(longCtrl.hasEarlierNodes, isTrue);

      final first = longGw.nodesOf(longId).first;
      final windowCallsBefore = longGw.callsTo('listNodesWindow').length;
      await longCtrl.revealNode(longId, first.id);
      expect(longCtrl.hasEarlierNodes, isFalse);
      // Direct target-window jump fetches a bounded window around `first.id` in 1 RPC
      // instead of paging all intermediate nodes into RAM.
      expect(longGw.callsTo('listNodesWindowAround'), hasLength(1));
      expect(longGw.callsTo('listNodesWindow').length, windowCallsBefore);
      expect(longCtrl.nodes, hasLength(31));
      expect(longCtrl.visibleBranchNodes.first.id, first.id);

      // Lightweight tree outline and thread summary never force full history loads.
      await longCtrl.refreshTreeOutline();
      expect(longCtrl.treeOutline, hasLength(kFeedPage * 3));
      await longCtrl.refreshThreadSummary();
      expect(longCtrl.activeThreadSummary?.totalNodes, kFeedPage * 3);
      longCtrl.dispose();
      await longGw.shutdown();
    },
  );

  test('renderProjectionSync uses cursor windows without 500 clamp and retains loaded pages', () async {
    final (gw, tid) = _longChat(560);
    final ctrl = FolioController(
      gateway: gw,
      defaultThreadTitle: 'New chat',
      isDevEnvironment: true,
    );
    await ctrl.lifecycleController.bootstrap('memory');
    await ctrl.selectThread(tid);

    // Atomic activation: renderProjection is already populated before any extra microtask.
    expect(ctrl.renderProjection.threadId, tid);
    expect(ctrl.renderProjection.rows, hasLength(kFeedPage));
    expect(ctrl.renderProjection.hasEarlier, isTrue);

    expect(gw.callsTo('getThreadRenderProjection'), isEmpty);
    final initSnapReq =
        gw.callsTo('loadThreadSnapshot').last.arg(0)!
            as EngineThreadSnapshotRequest;
    expect(initSnapReq.nodeWindowLimit, kFeedPage);
    expect(ctrl.renderProjection.rows, hasLength(kFeedPage));
    expect(ctrl.renderProjection.hasEarlier, isTrue);
    final firstOldest = ctrl.renderProjection.oldestNodeId;
    expect(firstOldest, isNotNull);

    await ctrl.loadEarlierNodes();
    await pumpEventQueue();
    final pageReq =
        gw.callsTo('getThreadRenderProjection').last.arg(0)!
            as EngineRenderProjectionRequest;
    expect(pageReq.beforeNodeId, isNull);
    expect(pageReq.fromNodeId, ctrl.nodes.first.id);
    expect(pageReq.limit, kFeedPage * 2);
    expect(ctrl.renderProjection.rows, hasLength(kFeedPage * 2));
    expect(ctrl.renderProjection.hasEarlier, isTrue);
    expect(
      ctrl.renderProjection.rows.map((r) => r.key).toSet(),
      hasLength(kFeedPage * 2),
    );

    // Load all remaining pages past 500 nodes and verify sync retains the full window.
    while (ctrl.hasEarlierNodes) {
      await ctrl.loadEarlierNodes();
    }
    await pumpEventQueue();
    expect(ctrl.nodes, hasLength(560));
    expect(ctrl.renderProjection.rows, hasLength(560));
    expect(ctrl.renderProjection.hasEarlier, isFalse);

    final committed = gw.seedNode(
      threadId: tid,
      parentId: gw.nodesOf(tid).last.id,
      role: 'assistant',
      content: 'committed step',
    );
    gw.emit(NodeCommittedEvent(committed));
    await pumpEventQueue();
    final commitReq =
        gw.callsTo('getThreadRenderProjection').last.arg(0)!
            as EngineRenderProjectionRequest;
    expect(commitReq.beforeNodeId, isNull);
    expect(commitReq.fromNodeId, ctrl.nodes.first.id);
    expect(commitReq.limit, 561);
    expect(ctrl.renderProjection.rows, hasLength(561));

    // Stale projection with mismatched threadId is rejected by ThreadStore invariant.
    ctrl.threadStore.renderProjection = const EngineRenderProjection(
      threadId: 'other-thread',
    );
    expect(ctrl.renderProjection.threadId, tid);
    expect(ctrl.renderProjection.rows, hasLength(561));

    ctrl.dispose();
    await gw.shutdown();
  });

  testWidgets(
    'non-streaming thread anchors at bottom on activation and rejects cross-thread bleed',
    (tester) async {
      final (gateway, longId) = _longChat(kFeedPage);
      final other = gateway.seedThread(title: 'Other', updatedAtMs: 2000);
      gateway.seedNode(
        threadId: other.id,
        role: 'user',
        content: 'other thread question',
      );
      gateway.seedNode(
        threadId: other.id,
        role: 'assistant',
        content: 'other thread answer',
      );
      final shell = await ShellHarness.pump(
        tester,
        gateway: gateway,
        settle: false,
      );
      final ctrl = shell.controller;
      expect(ctrl.activeThread?.id, other.id);
      expect(find.textContaining('other thread answer'), findsOneWidget);

      // Switch to non-streaming long thread: projection arrives atomically and anchors at bottom.
      await ctrl.selectThread(longId);
      await pumpFrames(tester, 4);
      expect(ctrl.activeThread?.id, longId);
      expect(ctrl.renderProjection.threadId, longId);
      expect(find.textContaining('other thread answer'), findsNothing);

      final feed = find.descendant(
        of: find.byType(FolioMessageFeed),
        matching: find.byType(Scrollable),
      );
      final pos = tester.state<ScrollableState>(feed.first).position;
      expect(pos.maxScrollExtent, greaterThan(0));
      expect(pos.pixels, greaterThanOrEqualTo(pos.maxScrollExtent - 2.0));
      expect(tester.takeException(), isNull);
      await shell.dispose();
    },
  );

  testWidgets(
    'a long chat pages in shell across desktop, phone 200%, and Arabic RTL',
    (tester) async {
      final (gateway, chatId) = _longChat(kFeedPage * 2 + 5);
      final shortChat = gateway.seedThread(title: 'Short', updatedAtMs: 2000);
      gateway.seedNode(
        threadId: shortChat.id,
        role: 'user',
        content: 'short hello',
      );
      final shell = await ShellHarness.pump(
        tester,
        gateway: gateway,
        settle: false,
      );
      final ctrl = shell.controller;

      // Short chat opens directly on boot and shows no EarlierMessagesButton.
      expect(ctrl.activeThread?.id, shortChat.id);
      expect(ctrl.hasEarlierNodes, isFalse);
      expect(find.byType(EarlierMessagesButton), findsNothing);

      // Long chat opens on newest page; jumping to top shows EarlierMessagesButton.
      await ctrl.selectThread(chatId);
      await pumpFrames(tester);
      expect(ctrl.nodes, hasLength(kFeedPage));
      expect(ctrl.hasEarlierNodes, isTrue);
      expect(
        ctrl.visibleBranchNodes.last.content,
        'message ${kFeedPage * 2 + 4}',
      );
      final feed = find.descendant(
        of: find.byType(FolioMessageFeed),
        matching: find.byType(Scrollable),
      );
      tester.state<ScrollableState>(feed.first).position.jumpTo(0);
      await tester.pump();
      final button = find.byType(EarlierMessagesButton);
      expect(button, findsOneWidget);
      expect(tester.takeException(), isNull);

      // Arabic RTL and 200% text render EarlierMessagesButton cleanly with zero overflow.
      tester.platformDispatcher.textScaleFactorTestValue = 2.0;
      shell.l10n.setLocale('ar');
      await tester.pump();
      tester.state<ScrollableState>(feed.first).position.jumpTo(0);
      await tester.pump();
      expect(button, findsOneWidget);
      expect(tester.takeException(), isNull);

      // Tapping EarlierMessagesButton loads page 2; revealNode loads remaining page 3.
      await tester.tap(
        find.text(shell.l10n.t(L10nKey.chatShowEarlierMessages)),
      );
      await pumpFrames(tester, 2);
      expect(ctrl.nodes, hasLength(kFeedPage * 2));
      expect(ctrl.visibleBranchNodes.first.content, 'message 5');

      final first = gateway.nodesOf(chatId).first;
      await ctrl.revealNode(chatId, first.id);
      await tester.pump();
      expect(ctrl.hasEarlierNodes, isFalse);
      expect(ctrl.nodes, hasLength(kFeedPage * 2 + 5));
      expect(ctrl.visibleBranchNodes.first.id, first.id);
      expect(button, findsNothing);
      expect(tester.takeException(), isNull);
      await shell.dispose();
    },
  );

  testWidgets(
    'ModelPickerPopover loads 10 uncached providers with cap 6 and 1 catalog notify',
    (t) async {
      final gw = RecordingStubGateway();
      gw.providers
        ..clear()
        ..addAll(List<EngineProvider>.generate(10, _stubProvider));
      for (var i = 0; i < 10; i++) {
        gw.kvMeta['provider.cached_models:prov-$i'] = jsonEncode(
          <String, Object?>{
            'v': kCachedModelsFormatVersion,
            'models': <Map<String, String>>[
              <String, String>{
                'id': 'test-chat-model-$i',
                'displayName': 'm-$i',
              },
            ],
          },
        );
      }
      final tracker = _DelayedRpcTracker();
      addTearDown(tracker.releaseAll);
      gw.on<String?>('getKvMeta', (call) {
        final key = call.arg(0) as String;
        return key.startsWith('provider.cached_models:')
            ? tracker.run(() => gw.kvMeta[key])
            : gw.kvMeta[key];
      });
      final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      await c.lifecycleController.bootstrap('/tmp/test');
      await t.pumpAndSettle();
      addTearDown(() async {
        c.dispose();
        await gw.shutdown();
      });
      var catalogNotifies = 0;
      void onCatalog() => catalogNotifies++;
      c.catalog.addListener(onCatalog);
      addTearDown(() => c.catalog.removeListener(onCatalog));

      await pumpThemed(
        t,
        ModelPickerPopover(controller: c, link: LayerLink(), onDismiss: () {}),
      );
      expect(tracker.inFlight, kMaxClientIpcConcurrency);
      expect(catalogNotifies, 0);
      tracker.releaseAll();
      await t.pump();
      expect(tracker.peakInFlight, kMaxClientIpcConcurrency);
      expect(catalogNotifies, 0);
      tracker.releaseAll();
      await t.pump();
      expect(tracker.totalCalls, 10);
      expect(catalogNotifies, 1);
      expect(c.modelsForProvider('prov-9').single.id, 'test-chat-model-9');

      await c.modelCatalogController.loadCachedModelsForProviders();
      expect(tracker.totalCalls, 10);
      c.catalog.modelsByProvider.remove('prov-0');
      final single = c.modelCatalogController.ensureCachedModelsLoaded(
        'prov-0',
      );
      expect(tracker.releaseNext(), isTrue);
      await single;
      expect(catalogNotifies, 2);
    },
  );

  testWidgets(
    'loadAllAssistantTools runs 12 getKvMeta calls with cap 6 and isolates failures',
    (t) async {
      final gw = RecordingStubGateway();
      gw.assistants
        ..clear()
        ..addAll(List<EngineAssistant>.generate(12, _stubAssistant));
      for (var i = 0; i < 12; i++) {
        gw.kvMeta['${AssistantToolConfig.kvPrefix}asst-$i'] =
            const AssistantToolConfig(trustPreset: 'strict').encodeWire();
      }
      final tracker = _DelayedRpcTracker();
      addTearDown(tracker.releaseAll);
      var trackActive = false;
      gw.on<String?>('getKvMeta', (call) {
        final key = call.arg(0) as String;
        if (!trackActive || !key.startsWith(AssistantToolConfig.kvPrefix)) {
          return gw.kvMeta[key];
        }
        return tracker.run(() {
          if (key == '${AssistantToolConfig.kvPrefix}asst-3') {
            throw StateError('diag.storage.unavailable');
          }
          return gw.kvMeta[key];
        });
      });
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        c.catalog.assistantTools.clear();
        trackActive = true;
        final loadFuture = c.assistantCatalogController.loadAllAssistantTools();
        await t.pump();
        expect(tracker.peakInFlight, kMaxClientIpcConcurrency);
        tracker.releaseAll();
        await t.pump();
        expect(tracker.peakInFlight, kMaxClientIpcConcurrency);
        tracker.releaseAll();
        await loadFuture;
        expect(tracker.totalCalls, 12);
        expect(c.catalog.assistantTools.length, 11);
        expect(c.catalog.assistantTools.containsKey('asst-3'), isFalse);
        expect(
          c.assistantCatalogController.assistantToolsFor('asst-11').trustPreset,
          'strict',
        );
      });
    },
  );

  testWidgets(
    'refreshMemorySkillsAndCron starts all 3 RPCs concurrently and finishes in 1 roundtrip',
    (t) async {
      final gw = RecordingStubGateway();
      final tracker = _DelayedRpcTracker();
      addTearDown(tracker.releaseAll);
      gw.on<List<EngineMemoryEntry>>(
        'listMemoryEntries',
        (_) => tracker.run(
          () => const <EngineMemoryEntry>[
            EngineMemoryEntry(
              id: 'm1',
              scope: 'global',
              scopeId: 'default',
              key: 'k1',
              content: 'Remember tests',
              updatedAtMs: 100,
            ),
          ],
        ),
      );
      gw.on<List<EngineCronJob>>(
        'listCronJobs',
        (_) => tracker.run(
          () => const <EngineCronJob>[
            EngineCronJob(
              id: 'c1',
              name: 'Daily',
              scheduleExpr: '0 9 * * *',
              prompt: 'Check status',
            ),
          ],
        ),
      );
      gw.on<List<EngineSkillIndex>>(
        'discoverSkills',
        (_) => tracker.run(
          () => const <EngineSkillIndex>[
            EngineSkillIndex(
              name: 'lint',
              description: 'Run linter',
              path: 'skills/lint.md',
            ),
          ],
        ),
      );
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        c.threadStore.workspaceRootPath = '/tmp/workspace';
        var catalogNotifies = 0;
        void onCatalog() => catalogNotifies++;
        c.catalog.addListener(onCatalog);
        addTearDown(() => c.catalog.removeListener(onCatalog));

        final refreshFuture = c.memoryCronController
            .refreshMemorySkillsAndCron();
        await t.pump();
        expect(tracker.inFlight, 3);
        tracker.releaseAll();
        await refreshFuture;
        expect(catalogNotifies, 1);
        expect(c.memoryCronController.memoryEntries.single.id, 'm1');
        expect(c.memoryCronController.cronJobs.single.id, 'c1');
        expect(c.memoryCronController.discoveredSkills.single.name, 'lint');

        c.threadStore.workspaceRootPath = '';
        final emptyFuture = c.memoryCronController.refreshMemorySkillsAndCron();
        await t.pump();
        tracker.releaseAll();
        await emptyFuture;
        expect(gw.callsTo('discoverSkills'), hasLength(2));
        expect(c.memoryCronController.discoveredSkills.single.name, 'lint');
      });
    },
  );

  test('clearAllThreads sends 0 cancels for 100 idle threads, filters active runs, and parallelizes stats', () async {
    final gw = RecordingStubGateway();
    for (var i = 0; i < 100; i++) {
      gw.seedThread(title: 'Idle $i');
    }
    var statsHookActive = false;
    var statsInFlight = 0;
    final bothStarted = Completer<void>();
    final healthGate = Completer<EngineHealth>();
    final storageGate = Completer<EngineStorageStats>();
    const health = EngineHealth(
      coreVersion: '0.1.0',
      schemaVersion: 1,
      walModeActive: true,
      threadCount: 1,
      nodeCount: 0,
      activeRuns: 0,
      statusKey: 'ok',
    );
    const stats = EngineStorageStats(
      dataDir: '/tmp/test',
      dbSizeBytes: 1024,
      coreVersion: '0.1.0',
      schemaVersion: 1,
      walModeActive: true,
      threadCount: 1,
      nodeCount: 0,
      activeRuns: 0,
    );
    gw.on<EngineHealth>('getHealth', (_) {
      if (!statsHookActive) return health;
      if (++statsInFlight == 2 && !bothStarted.isCompleted) {
        bothStarted.complete();
      }
      return healthGate.future;
    });
    gw.on<EngineStorageStats>('getStorageStats', (_) {
      if (!statsHookActive) return stats;
      if (++statsInFlight == 2 && !bothStarted.isCompleted) {
        bothStarted.complete();
      }
      return storageGate.future;
    });
    final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    await c.lifecycleController.bootstrap('/tmp/test');
    addTearDown(() async {
      c.dispose();
      await gw.shutdown();
    });

    statsHookActive = true;
    final clearFuture = c.threadController.clearAllThreads();
    await bothStarted.future.timeout(const Duration(seconds: 2));
    healthGate.complete(health);
    storageGate.complete(stats);
    await clearFuture;
    statsHookActive = false;
    expect(gw.callsTo('cancelActiveRun'), isEmpty);
    expect(
      (gw.callsTo('deleteThreadsBatch').single.arg(0) as List).length,
      100,
    );

    final seeded = List<EngineThread>.generate(
      5,
      (i) => gw.seedThread(title: 'Run $i'),
    );
    c.threadStore.threads = seeded;
    c.session.beginPendingRunStart(seeded[1].id, c.now());
    c.session.agentRuns = <EngineAgentRun>[
      _stubAgentRun('r-live', seeded[0].id, EngineRunStatus.running),
      _stubAgentRun('r-done', seeded[2].id, EngineRunStatus.completed),
      _stubAgentRun('r-act', seeded[3].id, EngineRunStatus.waitingApproval),
    ];
    c.session.chatState.backgroundTasks = <EngineBackgroundTask>[
      _stubBgTask('bg-run', seeded[4].id, 'running'),
    ];
    await c.threadController.clearAllThreads();
    expect(
      gw.callsTo('cancelActiveRun').map((call) => call.arg(0)).toSet(),
      <String>{seeded[0].id, seeded[1].id, seeded[3].id, seeded[4].id},
    );
  });

  testWidgets(
    'SettingsWorkspace searchable sub-items expose selected semantics',
    (tester) async {
      final handle = tester.ensureSemantics();
      try {
        await withShell(tester, (shell) async {
          shell.controller.openSettings();
          await tester.pumpAndSettle();
          final l10n = shell.l10n;
          final searchField = find
              .descendant(
                of: find.byType(SettingsWorkspace),
                matching: find.byType(EditableText),
              )
              .first;
          await tester.enterText(
            searchField,
            l10n.t(L10nKey.settingsLanguageHeading),
          );
          await tester.pumpAndSettle();

          final subItem = find.byWidgetPredicate(
            (w) =>
                w is PressableArea &&
                w.label == l10n.t(L10nKey.settingsLanguageHeading),
          );
          expect(subItem, findsOneWidget);
          expect(_buttonFlags(tester, subItem).isSelected, Tristate.isFalse);
          await tester.tap(subItem);
          await tester.pumpAndSettle();
          expect(_buttonFlags(tester, subItem).isSelected, Tristate.isTrue);
        });
      } finally {
        handle.dispose();
      }
    },
  );

  testWidgets(
    'ModelPickerField chevron exposes expanded semantics on tap and Escape',
    (tester) async {
      final handle = tester.ensureSemantics();
      try {
        await withShell(tester, (shell) async {
          final modelCtrl = TextEditingController();
          final modelFocus = FocusNode();
          addTearDown(() {
            modelCtrl.dispose();
            modelFocus.dispose();
          });

          await pumpFresh(
            tester,
            ModelPickerField(
              controller: shell.controller,
              providerId: shell.controller.providers.first.id,
              textController: modelCtrl,
              focusNode: modelFocus,
              placeholder: 'Select model',
              semanticsLabel: 'Default model',
              onSelectedModel: (_) {},
            ),
            size: const Size(900, 760),
          );

          final chevronBtn = iconButtonByLabel('Default model');
          expect(_buttonFlags(tester, chevronBtn).isExpanded, Tristate.isFalse);
          await tester.tap(chevronBtn);
          await tester.pumpAndSettle();
          expect(_buttonFlags(tester, chevronBtn).isExpanded, Tristate.isTrue);
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          await tester.pumpAndSettle();
          expect(_buttonFlags(tester, chevronBtn).isExpanded, Tristate.isFalse);
        });
      } finally {
        handle.dispose();
      }
    },
  );

  testWidgets('Standalone Agent Settings cards expose header semantics', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    final gw = wireShareCodeGateway();
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });
    await ctrl.lifecycleController.bootstrap('/tmp/bistre_agent_card_headers');
    final l10n = loadShellCatalogs();
    Finder ink(String s) =>
        find.byWidgetPredicate((w) => w is InkText && w.data == s);
    bool isHdr(Finder f) =>
        tester.getSemantics(f).getSemanticsData().flagsCollection.isHeader;
    try {
      await pumpFresh(
        tester,
        AgentToolsSettingsView(controller: ctrl),
        size: const Size(1000, 1200),
        settle: true,
      );
      await tester.tap(find.text(l10n.t(L10nKey.settingsSubtabAgentMcp)));
      await tester.pumpAndSettle();
      final mcp = ink(l10n.t(L10nKey.settingsSubtabAgentMcp));
      await tester.ensureVisible(mcp);
      await tester.pump();
      expect(isHdr(mcp), isTrue);

      await pumpFresh(
        tester,
        WebSearchSettingsCard(controller: ctrl),
        size: const Size(800, 400),
        settle: true,
      );
      expect(isHdr(ink(l10n.t(L10nKey.settingsAgentWebSearch))), isTrue);

      await pumpFresh(
        tester,
        AndroidTermuxBridgeCard(
          controller: ctrl,
          onToggle: (_) {},
          onRequestGrant: () {},
        ),
        size: const Size(800, 400),
        settle: true,
      );
      expect(isHdr(ink(l10n.t(L10nKey.settingsAgentTermuxTitle))), isTrue);
    } finally {
      handle.dispose();
    }
  });
}

SemanticsFlags _buttonFlags(WidgetTester tester, Finder finder) {
  final matches = find.descendant(
    of: finder,
    matching: find.byWidgetPredicate(
      (w) => w is Semantics && (w.properties.button ?? false),
    ),
    matchRoot: true,
  );
  return tester.getSemantics(matches.first).getSemanticsData().flagsCollection;
}

class _DelayedRpcTracker {
  final List<void Function()> _pending = <void Function()>[];
  int inFlight = 0, peakInFlight = 0, totalCalls = 0;

  Future<T> run<T>(T Function() compute) {
    totalCalls++;
    if (++inFlight > peakInFlight) peakInFlight = inFlight;
    final completer = Completer<T>();
    _pending.add(() {
      inFlight--;
      try {
        completer.complete(compute());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  bool releaseNext() {
    if (_pending.isEmpty) return false;
    _pending.removeAt(0)();
    return true;
  }

  void releaseAll() {
    final batch = List<void Function()>.of(_pending);
    _pending.clear();
    for (final release in batch) {
      release();
    }
  }
}

EngineProvider _stubProvider(int i) => EngineProvider(
  id: 'prov-$i',
  name: 'Provider $i',
  dialect: 'openai',
  baseUrl: 'https://example.invalid/v1',
  defaultModel: 'test-chat-model',
  keyHint: 'sk-***',
  hasApiKey: true,
  isEnabled: true,
  isBuiltin: false,
  useServerStateCache: false,
  createdAtMs: 1000,
  updatedAtMs: 1000,
);

EngineAssistant _stubAssistant(int i) => EngineAssistant(
  id: 'asst-$i',
  name: 'Assistant $i',
  roleSubtitle: 'Helper',
  systemPrompt: 'Helpful assistant $i',
  defaultMode: 'chat',
  badgeCode: 'A$i',
  isBuiltin: false,
  createdAtMs: 1000,
);

EngineAgentRun _stubAgentRun(
  String id,
  String threadId,
  EngineRunStatus status,
) => EngineAgentRun(
  id: id,
  threadId: threadId,
  mode: 'act',
  status: status,
  stepIndex: 0,
  maxSteps: 10,
  unattendedPolicy: 'pause_and_notify',
  lastHeartbeatMs: 1000,
  costMicros: 0,
  createdAtMs: 1000,
  updatedAtMs: 1000,
);

EngineBackgroundTask _stubBgTask(String id, String threadId, String status) =>
    EngineBackgroundTask(
      id: id,
      threadId: threadId,
      label: 'task-$id',
      command: 'echo ok',
      status: status,
      startedAtMs: 1000,
    );
