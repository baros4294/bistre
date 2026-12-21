import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_selection_frame.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/bistre_live_status.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/folio_message_cards.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/overlays/message_nav_rail.dart';
import 'package:bistre_app/features/chat/timeline/committed_tool_steps.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/settings/appearance/appearance_settings_rows.dart';
import 'package:bistre_app/features/settings/library/assistant_icon_tile.dart';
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

  Border frameBorder(WidgetTester tester, Finder root) {
    final box = find.descendant(
      of: root,
      matching: find.byWidgetPredicate(
        (w) =>
            w is DecoratedBox &&
            w.decoration is BoxDecoration &&
            (w.decoration as BoxDecoration).border is Border,
      ),
    );
    return (tester.widget<DecoratedBox>(box.first).decoration as BoxDecoration)
            .border!
        as Border;
  }

  Finder checkIconsIn(Finder root) => find.descendant(
    of: root,
    matching: find.byWidgetPredicate(
      (w) => w is BistreIcon && w.icon == BistreUiIcon.check,
    ),
  );

  testWidgets(
    'BistreSelectionFrame and Settings pickers show 2px border, check icon, and 36x36/48dp tile target',
    (tester) async {
      await pumpFresh(
        tester,
        Builder(
          builder: (context) => SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                AccentSwatchPill(
                  label: 'Wax',
                  swatch: BistreThemeData.warmSepia.accentWax,
                  selected: true,
                  onTap: () {},
                ),
                AccentSwatchPill(
                  label: 'Brass',
                  swatch: BistreThemeData.warmSepia.accentBrass,
                  selected: false,
                  onTap: () {},
                ),
                ThemePresetChoices(
                  activePresetId: 'day',
                  l10n: BistreLocalizations.of(context),
                  onSelectPreset: (_) {},
                ),
                AssistantIconTile(
                  semanticsLabel: 'Quill',
                  selected: true,
                  onTap: () {},
                  child: const BistreIcon(BistreUiIcon.edit, size: 18),
                ),
                AssistantIconTile(
                  semanticsLabel: 'Code',
                  selected: false,
                  onTap: () {},
                  child: const BistreIcon(BistreUiIcon.code, size: 18),
                ),
              ],
            ),
          ),
        ),
      );

      final selPill = find.widgetWithText(AccentSwatchPill, 'Wax');
      final unselPill = find.widgetWithText(AccentSwatchPill, 'Brass');
      expect(
        find.descendant(
          of: selPill,
          matching: find.byType(BistreSelectionFrame),
        ),
        findsOneWidget,
      );
      expect(frameBorder(tester, selPill).top.width, 2.0);
      expect(checkIconsIn(selPill), findsOneWidget);
      expect(frameBorder(tester, unselPill).top.width, 1.0);
      expect(checkIconsIn(unselPill), findsNothing);

      final presets = find.byType(ThemePresetChoices);
      expect(
        find.descendant(
          of: presets,
          matching: find.byType(BistreSelectionFrame),
        ),
        findsNWidgets(BistreThemePreset.presets.length),
      );
      expect(checkIconsIn(presets), findsOneWidget);

      final selTile = find.byWidgetPredicate(
        (w) => w is AssistantIconTile && w.selected,
      );
      final selFrame = find.descendant(
        of: selTile,
        matching: find.byType(BistreSelectionFrame),
      );
      expect(selFrame, findsOneWidget);
      expect(tester.getSize(selFrame), const Size.square(36));
      expect(
        tester
            .widget<TapTargetExpander>(
              find.descendant(
                of: selTile,
                matching: find.byType(TapTargetExpander),
              ),
            )
            .minSize,
        greaterThanOrEqualTo(48),
      );
      expect(frameBorder(tester, selFrame).top.width, 2.0);
      expect(checkIconsIn(selTile), findsOneWidget);
      expect(
        checkIconsIn(
          find.byWidgetPredicate((w) => w is AssistantIconTile && !w.selected),
        ),
        findsNothing,
      );
    },
  );

  testWidgets(
    'Settings pickers render overflow-free at 320dp width, 200% text scale, and RTL',
    (tester) async {
      await pumpFresh(
        tester,
        Builder(
          builder: (context) => SizedBox(
            width: 320,
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      AccentSwatchPill(
                        label: 'Warm Sepia Accent Label',
                        swatch: BistreThemeData.warmSepia.accentWax,
                        selected: true,
                        onTap: () {},
                      ),
                      AccentSwatchPill(
                        label: 'Brass',
                        swatch: BistreThemeData.warmSepia.accentBrass,
                        selected: false,
                        onTap: () {},
                      ),
                    ],
                  ),
                  ThemePresetChoices(
                    activePresetId: 'night',
                    l10n: BistreLocalizations.of(context),
                    onSelectPreset: (_) {},
                  ),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      AssistantIconTile(
                        semanticsLabel: 'Quill',
                        selected: true,
                        onTap: () {},
                        child: const BistreIcon(BistreUiIcon.edit, size: 18),
                      ),
                      AssistantIconTile(
                        semanticsLabel: 'Code',
                        selected: false,
                        onTap: () {},
                        child: const BistreIcon(BistreUiIcon.code, size: 18),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
        locale: 'ar',
        textScale: 2.0,
      );
      expect(tester.takeException(), isNull);
      expect(checkIconsIn(find.byType(AccentSwatchPill).first), findsOneWidget);
      expect(checkIconsIn(find.byType(ThemePresetChoices)), findsOneWidget);
      expect(
        checkIconsIn(find.byType(AssistantIconTile).first),
        findsOneWidget,
      );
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
