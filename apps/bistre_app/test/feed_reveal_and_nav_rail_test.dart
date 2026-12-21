import 'dart:async';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_status_mark.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/primitives/bistre_live_status.dart';
import 'package:bistre_app/design/primitives/folio_async_panel.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/feed_search_results.dart';
import 'package:bistre_app/features/chat/feed/folio_message_cards.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/overlays/message_nav_rail.dart';
import 'package:bistre_app/features/chat/timeline/committed_tool_steps.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/settings/providers/spend_breakdown_section.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_fixtures.dart' show buildNavRail;
import 'support/shell_harness.dart';
import 'support/studio_fixtures.dart' show tapVisible;
import 'support/test_helpers.dart';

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

void main() {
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

  testWidgets('MessageNavRail empty search exposes live-region semantics', (
    t,
  ) async {
    final sem = t.ensureSemantics();
    try {
      await pumpThemed(
        t,
        buildNavRail(const [
          EngineNode(
            id: 'n1',
            threadId: 't1',
            role: 'user',
            content: 'Hello world',
            createdAtMs: 1000,
          ),
          EngineNode(
            id: 'n2',
            threadId: 't1',
            parentId: 'n1',
            role: 'assistant',
            content: 'Hi there',
            createdAtMs: 1001,
          ),
        ], (_) {}),
      );
      final l10n = loadShellCatalogs();
      await tapVisible(t, iconButtonByLabel(l10n.t(L10nKey.chatNavMap)));
      await t.enterText(find.byType(EditableText).last, 'zzzz_no_match');
      await t.pump(BistreLiveStatus.defaultDebounce);
      final navEmpty = l10n.t(L10nKey.sidebarEmptyFiltered);
      final node = t.getSemantics(
        find.ancestor(
          of: find.text(navEmpty),
          matching: find.byType(BistreLiveStatus),
        ),
      );
      expect(
        (node.getSemanticsData().flagsCollection.isLiveRegion, node.label),
        (true, navEmpty),
      );
    } finally {
      sem.dispose();
    }
  });
  testWidgets(
    'SpendBreakdownSection shows neutral -- badge and skeletons during delayed load, refreshes on range switch, and ignores stale responses',
    (tester) async {
      final initial = Completer<EngineWalletSpendBreakdown>();
      final todayReq = Completer<EngineWalletSpendBreakdown>();
      final weekReq = Completer<EngineWalletSpendBreakdown>();
      var callCount = 0;

      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<EngineWalletSpendBreakdown>('getWalletSpendBreakdown', (_) {
          callCount++;
          if (callCount == 1) return initial.future;
          if (callCount == 2) return todayReq.future;
          return weekReq.future;
        });
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.bootstrap('/tmp/bistre_spend_async');

      final l10n = await pumpFresh(
        tester,
        SpendBreakdownSection(controller: ctrl),
        size: const Size(820, 640),
      );
      await tester.pump();

      final badge = tester.widget<WaxSealBadge>(
        find.byKey(const ValueKey<String>('spend_breakdown_total_badge')),
      );
      expect((badge.label, badge.status), ('--', WaxSealStatus.neutral));
      expect(find.byType(FolioSkeletonRows), findsOneWidget);
      expect(
        find.text(l10n.t(L10nKey.settingsBudgetBreakdownEmpty)),
        findsNothing,
      );

      initial.complete(_kSampleBreakdown);
      await tester.pumpAndSettle();
      expect(find.byType(FolioSkeletonRows), findsNothing);
      expect(find.text('test-reasoning-model'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey<String>('spend_range_today')));
      await tester.pump();
      expect(find.byType(FolioProgressBar), findsOneWidget);
      expect(find.text('test-reasoning-model'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey<String>('spend_range_7d')));
      await tester.pump();
      weekReq.complete(EngineWalletSpendBreakdown.empty);
      await tester.pumpAndSettle();
      todayReq.complete(_kSampleBreakdown);
      await tester.pumpAndSettle();

      expect(
        find.text(l10n.t(L10nKey.settingsBudgetBreakdownEmpty)),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'SpendBreakdownSection surfaces errors with inline Retry and recovers',
    (tester) async {
      var fail = true;
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<EngineWalletSpendBreakdown>('getWalletSpendBreakdown', (_) {
          if (fail) throw StateError('storage unavailable');
          return _kSampleBreakdown;
        });
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.bootstrap('/tmp/bistre_spend_retry');

      final l10n = await pumpFresh(
        tester,
        SpendBreakdownSection(controller: ctrl),
        size: const Size(820, 640),
        settle: true,
      );

      final badge = tester.widget<WaxSealBadge>(
        find.byKey(const ValueKey<String>('spend_breakdown_total_badge')),
      );
      expect((badge.label, badge.status), ('--', WaxSealStatus.neutral));
      expect(find.byType(BistreStatusMark), findsOneWidget);
      expect(find.text(l10n.t(L10nKey.asyncPanelLoadFailed)), findsOneWidget);
      expect(
        find.text(l10n.t(L10nKey.settingsBudgetBreakdownEmpty)),
        findsNothing,
      );

      fail = false;
      await tester.tap(find.text(l10n.t(L10nKey.commonRetry)));
      await tester.pumpAndSettle();
      expect(find.text('test-reasoning-model'), findsOneWidget);
      expect(find.text(r'$1.25'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
  _registerSearchAsyncTest();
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

const EngineWalletSpendBreakdown _kSampleBreakdown = EngineWalletSpendBreakdown(
  totalRequests: 4,
  totalInputTokens: 1500,
  totalOutputTokens: 500,
  totalCostMicros: 1250000,
  byModel: <EngineSpendBreakdownRow>[
    EngineSpendBreakdownRow(
      key: 'test-reasoning-model',
      requests: 1,
      inputTokens: 900,
      outputTokens: 300,
      costMicros: 900000,
    ),
    EngineSpendBreakdownRow(
      key: 'test-chat-model',
      requests: 3,
      inputTokens: 600,
      outputTokens: 200,
      costMicros: 350000,
    ),
  ],
  byProvider: <EngineSpendBreakdownRow>[
    EngineSpendBreakdownRow(
      key: 'openai',
      requests: 4,
      inputTokens: 1500,
      outputTokens: 500,
      costMicros: 1250000,
    ),
  ],
  byPurpose: <EnginePurposeUsage>[
    EnginePurposeUsage(
      purpose: EngineSpendPurpose.chat,
      requests: 3,
      costMicros: 1100000,
      inputTokens: 1300,
      outputTokens: 450,
    ),
    EnginePurposeUsage(
      purpose: EngineSpendPurpose.title,
      requests: 1,
      costMicros: 150000,
      inputTokens: 200,
      outputTokens: 50,
    ),
  ],
);

void _registerSearchAsyncTest() {
  testWidgets(
    'FolioMessageFeed search shows skeletons during debounce/FTS5, explicit no-matches, and inline Retry on error',
    (t) async {
      var searchCompleter = Completer<List<EngineSearchHit>>();
      var failSearch = false;
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<List<EngineSearchHit>>('searchNodes', (_) {
          if (failSearch) return Future<List<EngineSearchHit>>.error('fts_err');
          return searchCompleter.future;
        });

      await withShell(t, gw: gw, (h) async {
        final c = h.controller;
        final tid = c.activeThread!.id;
        final noMatches = h.l10n.t(
          L10nKey.shellSearchResults,
          const <String, Object?>{'count': 0},
        );

        unawaited(c.updateSearch('wal'));
        await t.pump();
        expect(find.byType(FeedSearchResultsList), findsOneWidget);
        expect(find.byType(FolioSkeletonRows), findsOneWidget);
        expect(find.text(noMatches), findsNothing);

        await t.pump(ThreadStore.searchDebounce);
        expect(find.byType(FolioSkeletonRows), findsOneWidget);

        searchCompleter.complete(const <EngineSearchHit>[]);
        await t.pumpAndSettle();
        expect(find.byType(FolioSkeletonRows), findsNothing);
        expect(find.text(noMatches), findsAtLeastNWidgets(1));

        failSearch = true;
        unawaited(c.updateSearch('wal-err'));
        await t.pump(ThreadStore.searchDebounce);
        await t.pumpAndSettle();
        expect(find.byType(BistreStatusMark), findsOneWidget);
        expect(find.text(h.t(L10nKey.commonRetry)), findsOneWidget);

        failSearch = false;
        searchCompleter = Completer<List<EngineSearchHit>>()
          ..complete(<EngineSearchHit>[
            EngineSearchHit(
              nodeId: 'n-1',
              threadId: tid,
              role: 'assistant',
              snippet: 'Matched WAL checkpoint note',
              createdAtMs: 1700000000000,
            ),
          ]);
        await t.tap(find.text(h.t(L10nKey.commonRetry)));
        await t.pump(ThreadStore.searchDebounce);
        await t.pumpAndSettle();
        expect(find.text('Matched WAL checkpoint note'), findsOneWidget);
        expect(t.takeException(), isNull);
      });
    },
  );
}
