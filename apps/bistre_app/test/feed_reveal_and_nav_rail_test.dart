import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/primitives/bistre_live_status.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/folio_message_cards.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/overlays/message_nav_rail.dart';
import 'package:bistre_app/features/chat/timeline/committed_tool_steps.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/settings/agent/agent_tools_settings_view.dart';
import 'package:bistre_app/features/settings/agent/android_termux_bridge_card.dart';
import 'package:bistre_app/features/settings/agent/web_search_settings_card.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_rows.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_view.dart';
import 'package:bistre_app/features/settings/providers/spend_breakdown_section.dart';
import 'package:bistre_app/features/shell/chrome/command_palette.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_sections.dart';
import 'package:bistre_app/features/studio/chat_inspector_drawer.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/settings_fixtures.dart';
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

  testWidgets('Sidebar and CommandPalette visual headings expose isHeader', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    final gw = seedProjectGateway().$1;
    final pinned = gw.seedThread(
      title: 'Pinned thread',
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    gw.threads[gw.threads.indexOf(pinned)] = EngineThread(
      id: pinned.id,
      workspaceId: pinned.workspaceId,
      title: pinned.title,
      mode: pinned.mode,
      createdAtMs: pinned.createdAtMs,
      updatedAtMs: pinned.updatedAtMs,
      isPinned: true,
    );
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });
    await ctrl.bootstrap('/tmp/bistre_sidebar_palette_headers');
    await ctrl.submitPassage('Pinned reply check');
    if (ctrl.visibleBranchNodes.isNotEmpty) {
      await ctrl.togglePinNode(ctrl.visibleBranchNodes.first.id);
    }
    final l10n = loadShellCatalogs();
    Finder ink(String s) =>
        find.byWidgetPredicate((w) => w is InkText && w.data == s);
    bool isHdr(Finder f) =>
        tester.getSemantics(f).getSemanticsData().flagsCollection.isHeader;
    try {
      await pumpFresh(
        tester,
        ListenableBuilder(
          listenable: ctrl,
          builder: (_, _) =>
              FolioSidebar(controller: ctrl, onSelectThreadComplete: () {}),
        ),
        size: const Size(320, 900),
        settle: true,
      );
      expect(isHdr(ink(l10n.t(L10nKey.appTitle))), isTrue);
      expect(isHdr(ink(l10n.t(L10nKey.settingsTabProjects))), isTrue);
      expect(isHdr(ink(l10n.t(L10nKey.sidebarGroupToday))), isTrue);

      ctrl.setSidebarTab(SidebarTab.pinned);
      await tester.pumpAndSettle();
      expect(
        isHdr(
          find.descendant(
            of: find.byType(SidebarPinnedList),
            matching: ink(l10n.t(L10nKey.sidebarTabChat)),
          ),
        ),
        isTrue,
      );
      expect(
        isHdr(
          find.descendant(
            of: find.byType(SidebarPinnedList),
            matching: ink(l10n.t(L10nKey.chatPinnedRepliesTitle)),
          ),
        ),
        isTrue,
      );

      await pumpFresh(
        tester,
        CommandPalette(controller: ctrl, onTriggerSearch: () {}),
        size: const Size(960, 720),
        settle: true,
      );
      expect(isHdr(ink(l10n.t(L10nKey.paletteSectionActions))), isTrue);
    } finally {
      handle.dispose();
    }
  });

  testWidgets('ChatInspectorDrawer title and section labels expose isHeader', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    final gw = seedProjectGateway().$1;
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });
    await ctrl.bootstrap('/tmp/bistre_inspector_headers');
    final l10n = loadShellCatalogs();
    try {
      await pumpFresh(
        tester,
        ChatInspectorDrawer(controller: ctrl),
        size: const Size(340, 1400),
        settle: true,
      );
      for (final key in <L10nKey>[
        L10nKey.chatInspectorTitle,
        L10nKey.chatInspectorProject,
        L10nKey.chatInspectorOverridePrompt,
        L10nKey.chatInspectorUsageSpendLimit,
      ]) {
        final label = l10n.t(key);
        final finder = find
            .byWidgetPredicate((w) => w is InkText && w.data == label)
            .first;
        await tester.ensureVisible(finder);
        await tester.pump();
        expect(
          tester
              .getSemantics(finder)
              .getSemanticsData()
              .flagsCollection
              .isHeader,
          isTrue,
          reason: 'Missing header: $label',
        );
      }
    } finally {
      handle.dispose();
    }
  });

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
    await ctrl.bootstrap('/tmp/bistre_agent_card_headers');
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
      await tester.tap(
        find.text(l10n.t(L10nKey.settingsSubtabAgentMcpRuntime)),
      );
      await tester.pumpAndSettle();
      final mcp = ink(l10n.t(L10nKey.settingsAgentMcpTitle));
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

  testWidgets('Standalone Provider and Budget cards expose header semantics', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    final gw = wireShareCodeGateway();
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });
    await ctrl.bootstrap('/tmp/bistre_provider_budget_headers');
    final l10n = loadShellCatalogs();
    Finder ink(String s) =>
        find.byWidgetPredicate((w) => w is InkText && w.data == s);
    bool isHdr(Finder f) =>
        tester.getSemantics(f).getSemanticsData().flagsCollection.isHeader;
    try {
      await pumpFresh(
        tester,
        const BudgetTodaySpendCard(
          spendBadgeLabel: r'$0.00 / $5.00',
          isUnlimited: false,
          ratio: 0.25,
          reduceMotionOverride: true,
        ),
        size: const Size(800, 300),
        settle: true,
      );
      expect(isHdr(ink(l10n.t(L10nKey.settingsBudgetTodaySpend))), isTrue);

      await pumpFresh(
        tester,
        ProvidersSettingsView(controller: ctrl),
        size: const Size(1280, 900),
        settle: true,
      );
      final name = ctrl.providers.first.name;
      expect(
        isHdr(
          find.byWidgetPredicate(
            (w) => w is SettingsPageHeader && w.title == name,
          ),
        ),
        isTrue,
      );

      await pumpFresh(
        tester,
        Builder(
          builder: (context) => buildProviderEmptyState(
            BistreTheme.of(context),
            BistreLocalizations.of(context),
            onOpenCreate: (_) {},
            onOpenImport: () {},
          ),
        ),
        size: const Size(800, 400),
        settle: true,
      );
      expect(isHdr(ink(l10n.t(L10nKey.providerEmptyTitle))), isTrue);
    } finally {
      handle.dispose();
    }
  });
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
