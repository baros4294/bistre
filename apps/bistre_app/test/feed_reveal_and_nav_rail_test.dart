import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/overlays/context_menu.dart';
import 'package:bistre_app/design/overlays/popover_placement.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/bistre_live_status.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/folio_message_cards.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/overlays/message_nav_rail.dart';
import 'package:bistre_app/features/chat/timeline/committed_tool_steps.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_rows.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/settings_fixtures.dart' show seedProjectGateway;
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
    'sidebar active and hovered row keeps title legible beside single overflow trigger',
    (tester) async {
      const title = 'Refactor SQLite WAL actor';
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final active = gw.seedThread(title: title, updatedAtMs: 2000);
      gw.seedThread(title: 'Q4 product roadmap notes', updatedAtMs: 1000);

      await withShell(tester, gw: gw, (s) async {
        await s.controller.selectThread(active.id);
        await tester.pumpAndSettle();

        final row = find.ancestor(
          of: find.descendant(
            of: find.byType(FolioSidebar),
            matching: find.text(title),
          ),
          matching: find.byType(ThreadListTile),
        );
        expect(
          find.descendant(
            of: row,
            matching: find.byType(BistreOverflowMenuButton),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(of: row, matching: find.byType(BistreIconButton)),
          findsOneWidget,
        );

        final titleFinder = find.descendant(
          of: row,
          matching: find.text(title),
        );
        expect(tester.getSize(titleFinder).width, greaterThanOrEqualTo(180));

        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        addTearDown(mouse.removePointer);
        await mouse.addPointer(location: Offset.zero);
        await mouse.moveTo(tester.getCenter(row));
        await tester.pumpAndSettle();
        expect(tester.getSize(titleFinder).width, greaterThanOrEqualTo(180));
      });
    },
  );

  testWidgets(
    'sidebar row overflow popover lists all 6 actions, supports arrow keys, Escape focus restore, and delete confirm',
    (tester) async {
      final (gw, _) = seedProjectGateway();
      final target = gw.seedThread(
        title: 'WAL Actor Design',
        updatedAtMs: 5000,
      );

      await withShell(tester, gw: gw, (s) async {
        await s.controller.saveUiPrefs(
          const UiDisplayPrefs(confirmBeforeDeletingChat: true),
          quiet: true,
        );
        await s.controller.selectThread(target.id);
        await tester.pumpAndSettle();

        final row = find.ancestor(
          of: find.descendant(
            of: find.byType(FolioSidebar),
            matching: find.text(target.title),
          ),
          matching: find.byType(ThreadListTile),
        );
        final trigger = find.descendant(
          of: row,
          matching: find.bySemanticsLabel(s.t(L10nKey.shellHeaderChatActions)),
        );
        final triggerFocus = Focus.of(
          tester.element(
            find.descendant(of: trigger, matching: find.byType(Center)),
          ),
        );
        triggerFocus.requestFocus();
        await tester.pumpAndSettle();
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();

        expect(find.byType(BistreAnchoredPopover), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(BistreAnchoredPopover),
            matching: find.byType(ContextMenuRow),
          ),
          findsNWidgets(6),
        );

        final firstFocus = FocusManager.instance.primaryFocus;
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
        expect(FocusManager.instance.primaryFocus, isNot(equals(firstFocus)));
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await tester.pumpAndSettle();
        expect(FocusManager.instance.primaryFocus, equals(firstFocus));

        await tester.tap(find.text(s.t(L10nKey.threadDelete)));
        await tester.pumpAndSettle();
        expect(find.text(s.t(L10nKey.threadConfirmDelete)), findsOneWidget);

        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(find.byType(BistreAnchoredPopover), findsNothing);
        expect(triggerFocus.hasFocus, isTrue);
        expect(s.controller.threads.any((t) => t.id == target.id), isTrue);

        await tester.tap(trigger);
        await tester.pumpAndSettle();
        await tester.tap(find.text(s.t(L10nKey.threadDelete)));
        await tester.pumpAndSettle();
        await tester.tap(find.text(s.t(L10nKey.threadConfirmDelete)));
        await tester.pumpAndSettle();
        expect(s.controller.threads.any((t) => t.id == target.id), isFalse);
      });
    },
  );

  testWidgets(
    '200% Arabic RTL sidebar wraps segmented tabs and keeps filter box inside sidebar bounds',
    (tester) async {
      for (final layout in const <ShellLayout>[
        ShellLayout.desktop,
        ShellLayout.phone,
      ]) {
        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        gw.seedThread(title: 'Refactor SQLite WAL actor', updatedAtMs: 2000);

        await withShell(
          tester,
          gw: gw,
          layout: layout,
          scale: 2.0,
          locale: 'ar',
          (s) async {
            if (layout == ShellLayout.phone) {
              await tester.tap(
                find.bySemanticsLabel(s.t(L10nKey.sidebarToggle)),
              );
              await tester.pumpAndSettle();
            }

            final sidebar = find.byType(FolioSidebar);
            final sbRect = tester.getRect(sidebar);
            final tabs = find.descendant(
              of: sidebar,
              matching: find.byType(BistreSegmentedControl<SidebarTab>),
            );
            final tabsRect = tester.getRect(tabs);
            expect(tabsRect.left, greaterThanOrEqualTo(sbRect.left + 11.5));
            expect(tabsRect.right, lessThanOrEqualTo(sbRect.right - 11.5));

            for (final key in const <L10nKey>[
              L10nKey.sidebarTabAssistant,
              L10nKey.sidebarTabChat,
              L10nKey.sidebarTabPinned,
            ]) {
              final tabRect = tester.getRect(
                find.descendant(of: tabs, matching: find.text(s.t(key))),
              );
              expect(tabRect.left, greaterThanOrEqualTo(tabsRect.left));
              expect(tabRect.right, lessThanOrEqualTo(tabsRect.right));
            }

            final filterBox = find
                .ancestor(
                  of: find.descendant(
                    of: sidebar,
                    matching: find.byType(QuillInput),
                  ),
                  matching: find.byType(DecoratedBox),
                )
                .first;
            final filterRect = tester.getRect(filterBox);
            expect(filterRect.left, closeTo(sbRect.left + 12, 1.0));
            expect(filterRect.right, closeTo(sbRect.right - 12, 1.0));
            expect(tester.takeException(), isNull);
          },
        );
      }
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
