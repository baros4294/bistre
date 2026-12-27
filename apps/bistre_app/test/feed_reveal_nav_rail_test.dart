import 'dart:ui' show Tristate;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/controls/bistre_keyboard_listbox.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/bistre_live_status.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_notice.dart';
import 'package:bistre_app/features/chat/composer/media_options_control.dart';
import 'package:bistre_app/features/chat/composer/media_options_popover.dart';
import 'package:bistre_app/features/chat/feed/cost_unavailable_button.dart';
import 'package:bistre_app/features/chat/feed/folio_message_cards.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/feed/inline_branch_compare.dart';
import 'package:bistre_app/features/chat/feed/scroll_to_latest_pill.dart';
import 'package:bistre_app/features/chat/feed/usage_details_pill.dart';
import 'package:bistre_app/features/chat/overlays/chat_overlays.dart';
import 'package:bistre_app/features/chat/overlays/message_nav_rail.dart';
import 'package:bistre_app/features/chat/timeline/committed_tool_steps.dart';
import 'package:bistre_app/features/chat/timeline/inline_sources_drawer.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/settings/appearance/appearance_font_picker_row.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_rows.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/chat_fixtures.dart' show kSampleRawExchange;
import 'support/shell_fixtures.dart' show buildNavRail, isNavRailVisible;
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

  testWidgets(
    'BranchCompareCanvas reveal clears composer dock via toggleLatestForkCompare and toggleBranchCompare',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final chat = gw.seedThread(title: 'Compare Reveal', updatedAtMs: 2000);
      final u1 = gw.seedNode(
        threadId: chat.id,
        role: 'user',
        content: 'Explain WAL checkpointing.',
      );
      final a1 = gw.seedNode(
        threadId: chat.id,
        parentId: u1.id,
        role: 'assistant',
        content: List.generate(
          10,
          (i) => 'Earlier turn paragraph $i.',
        ).join('\n\n'),
      );
      final u2 = gw.seedNode(
        threadId: chat.id,
        parentId: a1.id,
        role: 'user',
        content: 'Compare the two actor designs.',
      );
      gw.seedNode(
        threadId: chat.id,
        parentId: u2.id,
        role: 'assistant',
        content: 'Branch one keeps one writer thread with bounded channel.',
      );
      gw.seedNode(
        threadId: chat.id,
        parentId: u2.id,
        role: 'assistant',
        content:
            '## Clean Single-Writer WAL\n\n'
            'Isolating writes eliminates SQLITE_BUSY.\n\n'
            '```rust\npub fn checkpoint() {}\n```\n\n'
            'Final summary line must remain unclipped above composer.',
      );
      await withShell(tester, gw: gw, (shell) async {
        final ctrl = shell.controller;
        await ctrl.selectThread(chat.id);
        await tester.pumpAndSettle();

        final feedRect = tester.getRect(find.byType(FolioMessageFeed));
        ctrl.toggleLatestForkCompare();
        await tester.pumpAndSettle();

        final card = find.byType(BranchCompareCanvas);
        expect(card, findsOneWidget);
        final rectViaSlash = tester.getRect(card);
        expect(rectViaSlash.top, greaterThanOrEqualTo(feedRect.top - 1));
        expect(rectViaSlash.bottom, lessThanOrEqualTo(feedRect.bottom + 1));

        ctrl.toggleBranchCompare(u2.id);
        await tester.pumpAndSettle();
        expect(card, findsNothing);

        ctrl.toggleBranchCompare(u2.id);
        await tester.pumpAndSettle();
        final rectViaButton = tester.getRect(card);
        expect(rectViaButton.top, greaterThanOrEqualTo(feedRect.top - 1));
        expect(rectViaButton.bottom, lessThanOrEqualTo(feedRect.bottom + 1));
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'JumpToLatestPill suppresses while MessageNavRail is visible and shares trailing inset when rail hides',
    (tester) async {
      final (gw, chatId) = _longChat(16);
      await withShell(tester, gw: gw, (shell) async {
        final ctrl = shell.controller;
        await ctrl.selectThread(chatId);
        await tester.pumpAndSettle();

        final feed = find.byType(FolioMessageFeed);
        final feedRect = tester.getRect(feed);
        final pos = tester
            .state<ScrollableState>(
              find
                  .descendant(of: feed, matching: find.byType(Scrollable))
                  .first,
            )
            .position;

        await ctrl.applySettingMutation(
          const EngineSettingMutation.textValue(
            'message_nav_visibility',
            'always',
          ),
        );
        pos.jumpTo(0);
        await tester.pumpAndSettle();
        expect(isNavRailVisible(tester), isTrue);
        expect(find.byType(ScrollToLatestPill), findsNothing);
        final railInset =
            feedRect.right - tester.getRect(find.byType(MessageNavRail)).right;

        await ctrl.applySettingMutation(
          const EngineSettingMutation.textValue(
            'message_nav_visibility',
            'while_scrolling',
          ),
        );
        await tester.drag(
          find.bySubtype<CustomScrollView>().last,
          const Offset(0, 120),
        );
        await tester.pump(const Duration(milliseconds: 250));
        expect(isNavRailVisible(tester), isTrue);
        expect(find.byType(ScrollToLatestPill), findsNothing);

        await tester.pump(const Duration(milliseconds: 5600));
        await tester.pumpAndSettle();
        expect(isNavRailVisible(tester), isFalse);
        expect(find.byType(ScrollToLatestPill), findsOneWidget);
        final pillInset =
            feedRect.right -
            tester.getRect(find.byType(ScrollToLatestPill)).right;
        expect(pillInset, closeTo(railInset, 0.5));

        await ctrl.applySettingMutation(
          const EngineSettingMutation.textValue(
            'message_nav_visibility',
            'hidden',
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(ScrollToLatestPill), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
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
    'Chat disclosures and popovers update expanded state on tap and Escape',
    (tester) async {
      final handle = tester.ensureSemantics();
      try {
        const usage = NodeUsageMeta(
          modelId: 'test-chat-model',
          inputTokens: 120,
          outputTokens: 80,
          costKnown: false,
        );
        final l10n = await pumpFresh(
          tester,
          SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const UsageDetailsPill(
                  usage: usage,
                  summaryText: '200 tokens',
                  spokenLabel: '200 tokens',
                ),
                const CostUnavailableButton(usage: usage),
                InlineSourcesDrawer(
                  sources: const <EngineGroundingSource>[
                    EngineGroundingSource(
                      nodeId: 'n1',
                      title: 'Docs',
                      url: 'https://example.com',
                    ),
                  ],
                  onOpenLink: (_) {},
                  onCopyLink: (_) {},
                ),
                MediaOptionsPopoverBody(
                  info: const EngineModelCatalogInfo(
                    writesImages: true,
                    aspectRatios: <String>['1:1'],
                    resolutions: <String>['1K'],
                  ),
                  value: const MediaOptions(),
                  onChanged: (_) {},
                ),
              ],
            ),
          ),
          size: const Size(900, 760),
        );

        final sourcesBtn = find.descendant(
          of: find.byType(InlineSourcesDrawer),
          matching: find.byType(EngravedButton),
        );
        expect(
          _chatButtonFlags(tester, sourcesBtn).isExpanded,
          Tristate.isFalse,
        );
        await tester.tap(sourcesBtn);
        await tester.pumpAndSettle();
        expect(
          _chatButtonFlags(tester, sourcesBtn).isExpanded,
          Tristate.isTrue,
        );

        final moreBtn = find.byWidgetPredicate(
          (w) =>
              w is EngravedButton &&
              w.label == l10n.t(L10nKey.chatMediaMoreOptions),
        );
        expect(_chatButtonFlags(tester, moreBtn).isExpanded, Tristate.isFalse);
        await tester.tap(moreBtn);
        await tester.pumpAndSettle();
        expect(_chatButtonFlags(tester, moreBtn).isExpanded, Tristate.isTrue);

        final usageBtn = find.descendant(
          of: find.byType(UsageDetailsPill),
          matching: find.byWidgetPredicate(
            (w) => w is BistreInteractive && w.semanticsLabel == '200 tokens',
          ),
        );
        expect(_chatButtonFlags(tester, usageBtn).isExpanded, Tristate.isFalse);
        await tester.tap(usageBtn);
        await tester.pumpAndSettle();
        expect(_chatButtonFlags(tester, usageBtn).isExpanded, Tristate.isTrue);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(_chatButtonFlags(tester, usageBtn).isExpanded, Tristate.isFalse);

        final costBtn = find.descendant(
          of: find.byType(CostUnavailableButton),
          matching: find.byType(BistreIconButton),
        );
        expect(_chatButtonFlags(tester, costBtn).isExpanded, Tristate.isFalse);
        await tester.tap(costBtn);
        await tester.pumpAndSettle();
        expect(_chatButtonFlags(tester, costBtn).isExpanded, Tristate.isTrue);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(_chatButtonFlags(tester, costBtn).isExpanded, Tristate.isFalse);
      } finally {
        handle.dispose();
      }
    },
  );

  testWidgets(
    'MessageNavRail map trigger and ComposerNotice model picker update expanded state on Escape',
    (tester) async {
      final handle = tester.ensureSemantics();
      try {
        final gw = RecordingStubGateway();
        final chat = gw.seedThread(title: 'Recovery', updatedAtMs: 1000);
        gw.seedNode(threadId: chat.id, role: 'user', content: 'Hello');
        await withShell(tester, gw: gw, (shell) async {
          await shell.controller.selectThread(chat.id);
          gw.emit(
            DiagnosticRaisedEvent(
              threadId: chat.id,
              key: 'diag.provider.rate_limited',
              detailCode: 'http_429',
            ),
          );
          await tester.pumpAndSettle();

          final nodes = <EngineNode>[
            EngineNode(
              id: 'n1',
              threadId: chat.id,
              role: 'user',
              content: 'Hello',
              createdAtMs: 1,
            ),
            EngineNode(
              id: 'n2',
              threadId: chat.id,
              role: 'assistant',
              content: 'Hi there',
              createdAtMs: 2,
            ),
          ];
          final l10n = await pumpFresh(
            tester,
            Stack(
              children: [
                Align(
                  alignment: Alignment.topLeft,
                  child: SizedBox(
                    width: 680,
                    child: ComposerNotice(controller: shell.controller),
                  ),
                ),
                Align(
                  alignment: Alignment.centerRight,
                  child: MessageNavRail(
                    nodes: nodes,
                    visible: true,
                    onJumpTop: () {},
                    onJumpPrev: () {},
                    onJumpNext: () {},
                    onJumpLatest: () {},
                    onJumpToIndex: (_) {},
                  ),
                ),
              ],
            ),
            size: const Size(1000, 720),
          );

          final mapBtn = iconButtonByLabel(l10n.t(L10nKey.chatNavMap));
          expect(_chatButtonFlags(tester, mapBtn).isExpanded, Tristate.isFalse);
          await tester.tap(mapBtn);
          await tester.pumpAndSettle();
          expect(_chatButtonFlags(tester, mapBtn).isExpanded, Tristate.isTrue);
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          await tester.pumpAndSettle();
          expect(_chatButtonFlags(tester, mapBtn).isExpanded, Tristate.isFalse);

          final switchBtn = find.byWidgetPredicate(
            (w) =>
                w is EngravedButton &&
                w.label == l10n.t(L10nKey.chatFixSwitchModel),
          );
          expect(
            _chatButtonFlags(tester, switchBtn).isExpanded,
            Tristate.isFalse,
          );
          await tester.tap(switchBtn);
          await tester.pumpAndSettle();
          expect(
            _chatButtonFlags(tester, switchBtn).isExpanded,
            Tristate.isTrue,
          );
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          await tester.pumpAndSettle();
          expect(
            _chatButtonFlags(tester, switchBtn).isExpanded,
            Tristate.isFalse,
          );
        });
      } finally {
        handle.dispose();
      }
    },
  );

  testWidgets('TurnDetailsModal raw exchange folds expose expanded semantics', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    try {
      final gw = RecordingStubGateway()
        ..on<EngineRawExchange?>('rawExchange', (_) => kSampleRawExchange);
      await withShell(tester, gw: gw, (shell) async {
        const node = EngineNode(
          id: 'a1',
          threadId: 't1',
          role: 'assistant',
          content: 'Reply',
          createdAtMs: 10,
          providerMetaJson: '{"request_id":"req-1"}',
        );
        final l10n = await pumpFresh(
          tester,
          TurnDetailsModal(
            node: node,
            controller: shell.controller,
            onClose: () {},
          ),
          size: const Size(900, 760),
        );
        await tester.pumpAndSettle();

        final reqBtn = iconButtonByLabel(l10n.t(L10nKey.chatTurnRawRequest));
        final resBtn = iconButtonByLabel(l10n.t(L10nKey.chatTurnRawResponse));
        expect(_chatButtonFlags(tester, reqBtn).isExpanded, Tristate.isFalse);
        expect(_chatButtonFlags(tester, resBtn).isExpanded, Tristate.isFalse);
        await tester.tap(reqBtn);
        await tester.pumpAndSettle();
        expect(_chatButtonFlags(tester, reqBtn).isExpanded, Tristate.isTrue);
        await tester.tap(resBtn);
        await tester.pumpAndSettle();
        expect(_chatButtonFlags(tester, resBtn).isExpanded, Tristate.isTrue);
      });
    } finally {
      handle.dispose();
    }
  });

  testWidgets(
    'Settings font picker and provider icon row expose expanded semantics',
    (tester) async {
      final handle = tester.ensureSemantics();
      try {
        await withShell(tester, (shell) async {
          var fontOpen = false;
          var iconOpen = false;
          final filterCtrl = TextEditingController();
          final filterFocus = FocusNode();
          addTearDown(() {
            filterCtrl.dispose();
            filterFocus.dispose();
          });

          final l10n = await pumpFresh(
            tester,
            StatefulBuilder(
              builder: (_, setState) => SingleChildScrollView(
                child: Column(
                  children: [
                    AppearanceFontPickerRow(
                      controller: shell.controller,
                      isMono: false,
                      open: fontOpen,
                      filterCtrl: filterCtrl,
                      filterFocus: filterFocus,
                      filter: '',
                      onToggleOpen: () => setState(() => fontOpen = !fontOpen),
                      onFilterChanged: (_) {},
                      onBrowse: () {},
                    ),
                    ProviderIconRow(
                      searchFieldKey: const Key('provider_icon_search'),
                      iconSlug: '',
                      open: iconOpen,
                      onToggle: () => setState(() => iconOpen = !iconOpen),
                      onSelected: (_) {},
                    ),
                  ],
                ),
              ),
            ),
            size: const Size(900, 760),
          );

          final fontBtn = find.descendant(
            of: find.byType(AppearanceFontPickerRow),
            matching: find.byType(EngravedButton),
          );
          expect(
            _chatButtonFlags(tester, fontBtn).isExpanded,
            Tristate.isFalse,
          );
          await tester.tap(fontBtn);
          await tester.pumpAndSettle();
          expect(_chatButtonFlags(tester, fontBtn).isExpanded, Tristate.isTrue);

          final iconBtn = find.byWidgetPredicate(
            (w) =>
                w is EngravedButton &&
                w.label == l10n.t(L10nKey.providerIconChange),
          );
          expect(
            _chatButtonFlags(tester, iconBtn).isExpanded,
            Tristate.isFalse,
          );
          await tester.tap(iconBtn);
          await tester.pumpAndSettle();
          expect(_chatButtonFlags(tester, iconBtn).isExpanded, Tristate.isTrue);
        });
      } finally {
        handle.dispose();
      }
    },
  );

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

SemanticsFlags _chatButtonFlags(WidgetTester tester, Finder finder) {
  final matches = find.descendant(
    of: finder,
    matching: find.byWidgetPredicate(
      (w) => w is Semantics && (w.properties.button ?? false),
    ),
    matchRoot: true,
  );
  return tester.getSemantics(matches.first).getSemanticsData().flagsCollection;
}
