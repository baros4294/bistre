import 'dart:ui' show Tristate;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/feed/earlier_messages_button.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/settings/appearance/appearance_font_picker_row.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_rows.dart';
import 'package:bistre_app/features/settings/shell/settings_workspace.dart';
import 'package:bistre_app/features/shell/chrome/chat_header_actions.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/screen/folio_shell_parts.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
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

  testWidgets(
    'BistreIconButton and HeaderPressable forward toggled and expanded flags without polluting action buttons',
    (tester) async {
      final handle = tester.ensureSemantics();
      try {
        await pumpFresh(
          tester,
          Column(
            children: [
              BistreIconButton(
                key: const Key('plain_action'),
                icon: BistreUiIcon.copy,
                semanticsLabel: 'Copy',
                active: true,
                onPressed: () {},
              ),
              BistreIconButton(
                key: const Key('toggle_off'),
                icon: BistreUiIcon.search,
                semanticsLabel: 'Search',
                toggled: false,
                onPressed: () {},
              ),
              BistreIconButton(
                key: const Key('toggle_on'),
                icon: BistreUiIcon.sliders,
                semanticsLabel: 'Inspector',
                active: true,
                toggled: true,
                onPressed: () {},
              ),
              HeaderPressable(
                key: const Key('header_plain'),
                semanticsLabel: 'Rename',
                onPressed: () {},
                child: const Text('Rename'),
              ),
              HeaderPressable(
                key: const Key('header_expanded'),
                semanticsLabel: 'Model picker',
                expanded: true,
                onPressed: () {},
                child: const Text('Model picker'),
              ),
            ],
          ),
        );

        final plainFlags = _buttonFlags(
          tester,
          find.byKey(const Key('plain_action')),
        );
        expect(plainFlags.isToggled, Tristate.none);
        expect(plainFlags.isExpanded, Tristate.none);
        expect(plainFlags.isSelected, Tristate.none);

        final offFlags = _buttonFlags(
          tester,
          find.byKey(const Key('toggle_off')),
        );
        expect(offFlags.isToggled, Tristate.isFalse);
        expect(offFlags.isExpanded, Tristate.none);

        expect(
          _buttonFlags(tester, find.byKey(const Key('toggle_on'))).isToggled,
          Tristate.isTrue,
        );
        expect(
          _buttonFlags(
            tester,
            find.byKey(const Key('header_plain')),
          ).isExpanded,
          Tristate.none,
        );
        expect(
          _buttonFlags(
            tester,
            find.byKey(const Key('header_expanded')),
          ).isExpanded,
          Tristate.isTrue,
        );
      } finally {
        handle.dispose();
      }
    },
  );

  testWidgets(
    'FolioShellScreen and ChatHeaderActions expose sidebar, model picker, panel toggle, and overflow semantics',
    (tester) async {
      final handle = tester.ensureSemantics();
      try {
        await withShell(tester, (shell) async {
          final l10n = shell.l10n;
          final sidebarBtn = iconButtonByLabel(l10n.t(L10nKey.sidebarToggle));
          expect(_buttonFlags(tester, sidebarBtn).isExpanded, Tristate.isTrue);
          await tester.tap(sidebarBtn);
          await tester.pumpAndSettle();
          expect(_buttonFlags(tester, sidebarBtn).isExpanded, Tristate.isFalse);

          expect(
            _buttonFlags(
              tester,
              iconButtonByLabel(l10n.t(L10nKey.sidebarNewFolio)),
            ).isToggled,
            Tristate.none,
          );
          expect(
            _buttonFlags(
              tester,
              iconButtonByLabel(l10n.t(L10nKey.sidebarSettings)),
            ).isToggled,
            Tristate.none,
          );

          final inspectorBtn = iconButtonByLabel(
            l10n.t(L10nKey.chatInspectorTitle),
          );
          expect(
            _buttonFlags(tester, inspectorBtn).isToggled,
            Tristate.isFalse,
          );
          await tester.tap(inspectorBtn);
          await tester.pumpAndSettle();
          expect(_buttonFlags(tester, inspectorBtn).isToggled, Tristate.isTrue);
          await tester.tap(inspectorBtn);
          await tester.pumpAndSettle();
          expect(
            _buttonFlags(tester, inspectorBtn).isToggled,
            Tristate.isFalse,
          );

          expect(
            _buttonFlags(
              tester,
              iconButtonByLabel(l10n.t(L10nKey.studioTitle)),
            ).isToggled,
            Tristate.isFalse,
          );

          final overflowBtn = find.descendant(
            of: find.byType(ChatHeaderActions),
            matching: find.byWidgetPredicate(
              (w) =>
                  w is BistreInteractive &&
                  w.semanticsLabel == l10n.t(L10nKey.shellHeaderChatActions),
            ),
          );
          expect(
            _buttonFlags(tester, overflowBtn).isExpanded,
            Tristate.isFalse,
          );
          await tester.tap(overflowBtn);
          await tester.pumpAndSettle();
          expect(_buttonFlags(tester, overflowBtn).isExpanded, Tristate.isTrue);
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          await tester.pumpAndSettle();
          expect(
            _buttonFlags(tester, overflowBtn).isExpanded,
            Tristate.isFalse,
          );

          final modelPicker = find.byType(HeaderPressable).last;
          expect(
            _buttonFlags(tester, modelPicker).isExpanded,
            Tristate.isFalse,
          );
          await tester.tap(modelPicker);
          await tester.pumpAndSettle();
          expect(_buttonFlags(tester, modelPicker).isExpanded, Tristate.isTrue);
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          await tester.pumpAndSettle();
          expect(
            _buttonFlags(tester, modelPicker).isExpanded,
            Tristate.isFalse,
          );
        });
      } finally {
        handle.dispose();
      }
    },
  );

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
          expect(_buttonFlags(tester, fontBtn).isExpanded, Tristate.isFalse);
          await tester.tap(fontBtn);
          await tester.pumpAndSettle();
          expect(_buttonFlags(tester, fontBtn).isExpanded, Tristate.isTrue);

          final iconBtn = find.byWidgetPredicate(
            (w) =>
                w is EngravedButton &&
                w.label == l10n.t(L10nKey.providerIconChange),
          );
          expect(_buttonFlags(tester, iconBtn).isExpanded, Tristate.isFalse);
          await tester.tap(iconBtn);
          await tester.pumpAndSettle();
          expect(_buttonFlags(tester, iconBtn).isExpanded, Tristate.isTrue);
        });
      } finally {
        handle.dispose();
      }
    },
  );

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
