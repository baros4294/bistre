import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/earlier_messages_button.dart';
import 'package:bistre_app/features/chat/feed/folio_message_cards.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/overlays/message_nav_rail.dart';
import 'package:bistre_app/features/chat/timeline/committed_tool_steps.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';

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
      await shortCtrl.bootstrap('memory');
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
      await longCtrl.bootstrap('memory');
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
      // Direct target-window jump (`A-076`) fetches a bounded window around `first.id` in 1 RPC
      // instead of paging all intermediate nodes into RAM.
      expect(longGw.callsTo('listNodesWindowAround'), hasLength(1));
      expect(longGw.callsTo('listNodesWindow').length, windowCallsBefore);
      expect(longCtrl.nodes, hasLength(31));
      expect(longCtrl.visibleBranchNodes.first.id, first.id);

      // Lightweight `A-076` tree outline and thread summary never force full history loads.
      await longCtrl.refreshTreeOutline();
      expect(longCtrl.treeOutline, hasLength(kFeedPage * 3));
      await longCtrl.refreshThreadSummary();
      expect(longCtrl.activeThreadSummary?.totalNodes, kFeedPage * 3);
      longCtrl.dispose();
      await longGw.shutdown();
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

  testWidgets('MessageNavRail virtualizes 500 turns without shrinkWrap', (
    tester,
  ) async {
    final nodes = <EngineNode>[
      for (var i = 0; i < 500; i++)
        EngineNode(
          id: 'n-$i',
          threadId: 't-1',
          role: i.isEven ? 'user' : 'assistant',
          content: 'Turn payload #$i',
          createdAtMs: i,
        ),
    ];
    final l10n = loadShellCatalogs();
    tester.view.physicalSize = const Size(1280, 820);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(size: Size(1280, 820)),
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: BistreLocalizations(
            controller: l10n,
            child: BistreTheme(
              data: BistreThemeData.warmSepia,
              child: Overlay(
                initialEntries: <OverlayEntry>[
                  OverlayEntry(
                    builder: (_) => Align(
                      alignment: AlignmentDirectional.centerEnd,
                      child: MessageNavRail(
                        nodes: nodes,
                        visible: true,
                        reduceMotionOverride: true,
                        onJumpTop: () {},
                        onJumpPrev: () {},
                        onJumpNext: () {},
                        onJumpLatest: () {},
                        onJumpToIndex: (_) {},
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.bySemanticsLabel(l10n.t(L10nKey.chatNavMap)));
    await pumpFrames(tester);
    final list = tester.widget<ListView>(find.byType(ListView));
    expect(list.shrinkWrap, isFalse);
    expect(list.itemExtent, isNotNull);
    expect(
      find.textContaining('Turn payload #').evaluate().length,
      lessThan(40),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'history prepend preserves scroll anchor delta when scrolled up',
    (tester) async {
      final (gw, chatId) = _longChat(kFeedPage * 2);
      final shell = await ShellHarness.pump(tester, gateway: gw, settle: false);
      final ctrl = shell.controller;
      await ctrl.selectThread(chatId);
      await pumpFrames(tester, 2);

      final feedScroll = find.descendant(
        of: find.byType(FolioMessageFeed),
        matching: find.byType(Scrollable),
      );
      final pos = tester.state<ScrollableState>(feedScroll.first).position;
      // Scroll up near top (user reading older history) before prepending earlier page.
      pos.jumpTo(40);
      await tester.pump();
      final maxBefore = pos.maxScrollExtent;
      await ctrl.loadEarlierNodes();
      await pumpFrames(tester, 2);
      final delta = pos.maxScrollExtent - maxBefore;
      expect(delta, greaterThan(100));
      expect((pos.pixels - (40 + delta)).abs(), lessThan(80));
      expect(pos.pixels, lessThan(pos.maxScrollExtent - 100));
      expect(tester.takeException(), isNull);
      await shell.dispose();
    },
  );

  testWidgets(
    'revealKey attaches across all five special card types via grouped entries',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final (threadId, targetIds) = _seedSpecialCardsThread(gw);
      final shell = await ShellHarness.pump(tester, gateway: gw, settle: false);
      final ctrl = shell.controller;
      await ctrl.selectThread(threadId);
      await pumpFrames(tester, 2);
      for (final targetId in targetIds) {
        await ctrl.revealNode(threadId, targetId);
        await pumpFrames(tester, 2);
        final keyed = find.byWidgetPredicate(
          (w) => w is ReadingColumn && w.key is GlobalKey,
        );
        expect(keyed, findsOneWidget);
      }
      expect(find.byType(CompactionSummaryCard), findsOneWidget);
      expect(find.byType(GoalCheckNote), findsOneWidget);
      expect(find.byType(BackgroundTaskWakeupNote), findsOneWidget);
      expect(find.byType(AskUserCard), findsOneWidget);
      expect(find.byType(UnifiedThinkingToolDrawer), findsWidgets);
      expect(tester.takeException(), isNull);
      await shell.dispose();
    },
  );
}

(String, List<String>) _seedSpecialCardsThread(RecordingStubGateway gw) {
  final special = gw.seedThread(title: 'Special', updatedAtMs: 5000);
  final nComp = gw.seedNode(
    threadId: special.id,
    role: 'compaction_summary',
    content: 'Summary of earlier turns',
  );
  final nGoal = gw.seedNode(
    threadId: special.id,
    parentId: nComp.id,
    role: 'user',
    content: 'check',
    meta: const <String, Object?>{'goal_check': true},
  );
  final nWake = gw.seedNode(
    threadId: special.id,
    parentId: nGoal.id,
    role: 'user',
    content: 'wake',
    meta: const <String, Object?>{'bg_task_wakeup': true},
  );
  final nAskCall = gw.seedNode(
    threadId: special.id,
    parentId: nWake.id,
    role: 'assistant',
    content: '',
    meta: const <String, Object?>{
      'tool_calls': <Map<String, Object?>>[
        <String, Object?>{
          'call_id': 'q1',
          'name': 'ask_user',
          'arguments_json': '{"question":"Pick?","options":["A","B"]}',
        },
      ],
    },
  );
  final nAsk = gw.seedNode(
    threadId: special.id,
    parentId: nAskCall.id,
    role: 'tool',
    content: '',
    meta: const <String, Object?>{
      'tool_result': <String, Object?>{
        'call_id': 'q1',
        'name': 'ask_user',
        'is_error': false,
      },
    },
  );
  final nToolCall = gw.seedNode(
    threadId: special.id,
    parentId: nAsk.id,
    role: 'assistant',
    content: '',
    meta: const <String, Object?>{
      'tool_calls': <Map<String, Object?>>[
        <String, Object?>{
          'call_id': 'c1',
          'name': 'read_file',
          'arguments_json': '{"path":"lib/main.dart"}',
        },
      ],
    },
  );
  final nTool = gw.seedNode(
    threadId: special.id,
    parentId: nToolCall.id,
    role: 'tool',
    content: 'tool output',
    meta: const <String, Object?>{
      'tool_result': <String, Object?>{
        'call_id': 'c1',
        'name': 'read_file',
        'is_error': false,
      },
    },
  );
  return (
    special.id,
    <String>[nComp.id, nGoal.id, nWake.id, nAsk.id, nTool.id],
  );
}
