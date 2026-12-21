import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_selection_frame.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/earlier_messages_button.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/settings/appearance/appearance_settings_rows.dart';
import 'package:bistre_app/features/settings/library/assistant_icon_tile.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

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
