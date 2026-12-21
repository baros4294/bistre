import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/controls/bistre_keyboard_listbox.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/bistre_live_status.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_trigger_menu.dart';
import 'package:bistre_app/features/chat/feed/folio_message_cards.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/overlays/message_nav_rail.dart';
import 'package:bistre_app/features/chat/timeline/committed_tool_steps.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/settings/providers/model_picker_field.dart';
import 'package:bistre_app/features/shell/chrome/command_palette.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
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
    'MessageNavRail Map popover scrolls selected row into view and announces active turn',
    (tester) async {
      final nodes = <EngineNode>[
        for (var i = 0; i < 40; i++)
          EngineNode(
            id: 'n-$i',
            threadId: 't-1',
            role: i.isEven ? 'user' : 'assistant',
            content: 'Turn payload #$i',
            createdAtMs: i,
          ),
      ];
      final l10n = await pumpFresh(
        tester,
        Align(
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
        settle: true,
      );
      await tester.tap(find.bySemanticsLabel(l10n.t(L10nKey.chatNavMap)));
      await tester.pumpAndSettle();
      String liveText() => tester
          .widget<BistreLiveStatus>(
            find.descendant(
              of: find.byType(BistreListboxLiveAnnouncement),
              matching: find.byType(BistreLiveStatus),
            ),
          )
          .announcement;
      expect(liveText(), '#1 Turn payload #0');
      for (var i = 0; i < 15; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<EditableText>(find.byType(EditableText))
            .focusNode
            .hasFocus,
        isTrue,
      );
      expect(liveText(), '#16 Turn payload #15');
      final pos = tester
          .state<ScrollableState>(
            find.descendant(
              of: find.byType(ListView),
              matching: find.byType(Scrollable),
            ),
          )
          .position;
      expect(pos.pixels, greaterThan(0));
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pumpAndSettle();
      expect(liveText(), '#15 Turn payload #14');
    },
  );

  testWidgets(
    'ComposerTriggerMenu scrolls long lists and announces highlighted option',
    (tester) async {
      final items = <ComposerTriggerItem>[
        for (var i = 0; i < 14; i++)
          ComposerTriggerItem(
            token: '/cmd$i',
            label: '/cmd$i',
            description: 'Command $i',
            icon: BistreUiIcon.chat,
          ),
      ];
      var selectedIndex = 0;
      late StateSetter rebuild;
      await pumpFresh(
        tester,
        Align(
          alignment: AlignmentDirectional.bottomCenter,
          child: StatefulBuilder(
            builder: (_, setState) {
              rebuild = setState;
              return ComposerTriggerMenu(
                title: 'Commands',
                items: items,
                selectedIndex: selectedIndex,
                reduceMotionOverride: true,
                onHoverIndex: (_) {},
                onSelect: (_) {},
              );
            },
          ),
        ),
        settle: true,
      );
      final liveFinder = find.descendant(
        of: find.byType(BistreListboxLiveAnnouncement),
        matching: find.byType(BistreLiveStatus),
      );
      expect(
        tester.widget<BistreLiveStatus>(liveFinder).debounce,
        Duration.zero,
      );
      expect(
        tester.widget<BistreLiveStatus>(liveFinder).announcement,
        '/cmd0 Command 0',
      );
      rebuild(() => selectedIndex = 12);
      await tester.pumpAndSettle();
      expect(
        tester.widget<BistreLiveStatus>(liveFinder).announcement,
        '/cmd12 Command 12',
      );
      final pos = tester
          .state<ScrollableState>(
            find.descendant(
              of: find.byType(ComposerTriggerMenu),
              matching: find.byType(Scrollable),
            ),
          )
          .position;
      expect(pos.pixels, greaterThan(0));
      rebuild(() => selectedIndex = 0);
      await tester.pumpAndSettle();
      expect(pos.pixels, 0);
    },
  );

  testWidgets(
    'BistreDropdown moves roving platform focus, scrolls long menu, and restores trigger focus',
    (tester) async {
      var selected = 'opt-0';
      final options = <BistreDropdownOption<String>>[
        for (var i = 0; i < 14; i++)
          BistreDropdownOption<String>(value: 'opt-$i', label: 'Option $i'),
      ];
      await pumpFresh(
        tester,
        Align(
          alignment: AlignmentDirectional.topStart,
          child: Padding(
            padding: const EdgeInsetsDirectional.all(24),
            child: StatefulBuilder(
              builder: (_, setState) => BistreDropdown<String>(
                options: options,
                selected: selected,
                semanticsLabel: 'Choice',
                onSelected: (v) => setState(() => selected = v),
              ),
            ),
          ),
        ),
        settle: true,
      );
      final trigger = find.byType(BistreDropdown<String>);
      await tester.tap(trigger);
      await tester.pumpAndSettle();
      final menu = find.byKey(const ValueKey<String>('bistre_dropdown_menu'));
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'bistre_dropdown_option_0',
      );
      final menuScroll = tester
          .state<ScrollableState>(
            find.descendant(of: menu, matching: find.byType(Scrollable)),
          )
          .position;
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'bistre_dropdown_option_1',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.end);
      await tester.pumpAndSettle();
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'bistre_dropdown_option_13',
      );
      expect(menuScroll.pixels, greaterThan(0));
      await tester.sendKeyEvent(LogicalKeyboardKey.home);
      await tester.pumpAndSettle();
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'bistre_dropdown_option_0',
      );
      expect(menuScroll.pixels, 0);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      final triggerNode = Focus.of(
        tester.element(
          find.descendant(of: trigger, matching: find.byType(InkText)).first,
        ),
      );
      expect(triggerNode.hasFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(selected, 'opt-1');
      expect(triggerNode.hasFocus, isTrue);
    },
  );

  testWidgets(
    'CommandPalette keeps query focus, scrolls, and announces active entry on arrow navigation',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      for (var i = 0; i < 16; i++) {
        gw.seedThread(title: 'Topic $i', updatedAtMs: 1000 + i);
      }
      await withShell(tester, gw: gw, (shell) async {
        shell.controller.toggleCommandPalette();
        await tester.pumpAndSettle();
        final palette = find.byType(CommandPalette);
        String liveText() => tester
            .widget<BistreLiveStatus>(
              find.descendant(
                of: find.byType(BistreListboxLiveAnnouncement),
                matching: find.byType(BistreLiveStatus),
              ),
            )
            .announcement;
        final firstAnnouncement = liveText();
        expect(firstAnnouncement, isNotEmpty);
        for (var i = 0; i < 12; i++) {
          await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
          await tester.pump();
        }
        await tester.pumpAndSettle();
        final editable = tester.widget<EditableText>(
          find.descendant(of: palette, matching: find.byType(EditableText)),
        );
        expect(editable.focusNode.hasFocus, isTrue);
        expect(liveText(), isNot(firstAnnouncement));
        final pos = tester
            .state<ScrollableState>(
              find
                  .descendant(of: palette, matching: find.byType(Scrollable))
                  .last,
            )
            .position;
        expect(pos.pixels, greaterThan(0));
      });
    },
  );

  testWidgets(
    'ModelPickerField keeps overlay open on Tab to Load models and Close, scrolls, and announces',
    (tester) async {
      final h = await _pumpModelPickerHarness(tester);
      final popover = find.byKey(
        const ValueKey<String>('model_picker_popover'),
      );
      await tester.tap(find.byType(EditableText));
      await tester.pumpAndSettle();
      String liveText() => tester
          .widget<BistreLiveStatus>(
            find.descendant(
              of: find.byType(BistreListboxLiveAnnouncement),
              matching: find.byType(BistreLiveStatus),
            ),
          )
          .announcement;
      expect(liveText(), 'test-model-00');
      for (var i = 0; i < 11; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(h.focus.hasFocus, isTrue);
      expect(liveText(), 'test-model-11');
      final pos = tester
          .state<ScrollableState>(
            find.descendant(of: popover, matching: find.byType(Scrollable)),
          )
          .position;
      expect(pos.pixels, greaterThan(0));
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      expect(popover, findsOneWidget);
      final loadBtn = find.descendant(
        of: popover,
        matching: find.text(h.l10n.t(L10nKey.providerActionLoadModels)),
      );
      expect(Focus.of(tester.element(loadBtn)).hasFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      final closeBtn = find.descendant(
        of: popover,
        matching: find.bySemanticsLabel(h.l10n.t(L10nKey.shellClose)),
      );
      expect(
        Focus.of(
          tester.element(
            find.descendant(of: closeBtn, matching: find.byType(BistreIcon)),
          ),
        ).hasFocus,
        isTrue,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      expect(popover, findsNothing);
      expect(h.focus.hasFocus, isTrue);
      await tester.tap(iconButtonByIcon(BistreUiIcon.chevronDown));
      await tester.pumpAndSettle();
      h.outsideFocus.requestFocus();
      await tester.pumpAndSettle();
      expect(popover, findsNothing);
    },
  );
}

Future<
  ({BistreLocalizationController l10n, FocusNode focus, FocusNode outsideFocus})
>
_pumpModelPickerHarness(WidgetTester tester) async {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true)
    ..on<List<EngineProviderModel>>(
      'fetchProviderModels',
      (_) => <EngineProviderModel>[
        for (var i = 0; i < 16; i++)
          EngineProviderModel(
            id: 'test-model-${i.toString().padLeft(2, '0')}',
            displayName: 'Test Model $i',
          ),
      ],
    );
  final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
  final textCtrl = TextEditingController();
  final focus = FocusNode();
  final outsideFocus = FocusNode();
  addTearDown(() async {
    textCtrl.dispose();
    focus.dispose();
    outsideFocus.dispose();
    c.dispose();
    await gw.shutdown();
  });
  await c.bootstrap('memory');
  await c.fetchModelsForProvider('openai');
  final l10n = await pumpFresh(
    tester,
    Column(
      children: [
        Padding(
          padding: const EdgeInsetsDirectional.all(16),
          child: ModelPickerField(
            controller: c,
            providerId: 'openai',
            textController: textCtrl,
            focusNode: focus,
            placeholder: 'Model',
            onSelectedModel: (_) {},
          ),
        ),
        Focus(
          focusNode: outsideFocus,
          child: const SizedBox(width: 40, height: 40),
        ),
      ],
    ),
    settle: true,
  );
  return (l10n: l10n, focus: focus, outsideFocus: outsideFocus);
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
