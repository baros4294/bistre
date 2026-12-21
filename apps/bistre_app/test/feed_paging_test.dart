import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/earlier_messages_button.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/quick_ask/quick_ask_screen.dart';
import 'package:bistre_app/features/settings/appearance/shortcuts_settings_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/desktop_host.dart';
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

  test('QuickAskWindowBounds supports X11/Windows, omits x/y on Wayland, and parses Linux hotkey status', () {
    const winBounds = QuickAskWindowBounds(
      x: 180,
      y: 90,
      width: 520,
      height: 460,
    );
    expect((winBounds.x, winBounds.y), (180, 90));
    final parsedWin = QuickAskWindowBounds.tryParseJson(
      winBounds.toJsonString(),
    );
    expect(parsedWin, winBounds);
    expect(parsedWin!.toHostMap(), <String, Object>{
      'width': 520,
      'height': 460,
      'x': 180,
      'y': 90,
    });

    const waylandBounds = QuickAskWindowBounds(width: 480, height: 420);
    final parsedWayland = QuickAskWindowBounds.tryParseJson(
      waylandBounds.toJsonString(),
    );
    expect(parsedWayland, waylandBounds);
    expect(parsedWayland!.toHostMap().containsKey('x'), isFalse);
    expect(parsedWayland.toHostMap().containsKey('y'), isFalse);
    expect(
      QuickAskWindowBounds.tryParseMap(<String, Object?>{
        'width': 200,
        'height': 200,
      }),
      isNull,
    );

    expect(
      BistreQuickAskHost.parseLinuxHotkeyStatusJson(
        '{"combo":"Ctrl+Alt+B","status":"active"}',
        expectedCombo: 'Ctrl+Alt+B',
      ),
      (refused: false, unsupported: false),
    );
    expect(
      BistreQuickAskHost.parseLinuxHotkeyStatusJson(
        '{"combo":"Ctrl+Alt+B","status":"refused"}',
        expectedCombo: 'Ctrl+Alt+B',
      ),
      (refused: true, unsupported: false),
    );
    expect(
      BistreQuickAskHost.parseLinuxHotkeyStatusJson(
        '{"combo":"Ctrl+Alt+B","status":"unsupported"}',
        expectedCombo: 'Ctrl+Alt+B',
      ),
      (refused: false, unsupported: true),
    );
    expect(
      BistreQuickAskHost.parseLinuxHotkeyStatusJson(
        '{"combo":"Ctrl+Alt+K","status":"refused"}',
        expectedCombo: 'Ctrl+Alt+B',
      ),
      isNull,
    );
  });

  Future<(FolioController, BistreLocalizationController)> pumpQuickAsk(
    WidgetTester tester, {
    Future<({List<String> files, Uint8List? png})> Function()? onClipMedia,
    Future<String?> Function()? onClipText,
  }) async {
    tester.view.physicalSize = const Size(480, 440);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final l10n = loadShellCatalogs();
    final ctrl = FolioController(
      gateway: gw,
      defaultThreadTitle: l10n.t(L10nKey.sidebarNewFolio),
      translateKey: l10n.t,
    );
    addTearDown(ctrl.dispose);
    await ctrl.bootstrap('memory');
    final theme = BistreThemeData.resolve(isDark: false, themeId: 'atelier');
    await tester.pumpWidget(
      BistreLocalizations(
        controller: l10n,
        child: BistreTheme(
          data: theme,
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: WidgetsApp(
              color: theme.accentWax,
              debugShowCheckedModeBanner: false,
              pageRouteBuilder: <T>(RouteSettings s, WidgetBuilder b) =>
                  PageRouteBuilder<T>(
                    settings: s,
                    pageBuilder: (ctx, _, _) => b(ctx),
                  ),
              home: QuickAskScreen(
                controller: ctrl,
                onReadClipboardAttachments: onClipMedia,
                onReadClipboardText: onClipText,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return (ctrl, l10n);
  }

  testWidgets(
    'QuickAskScreen never auto-reads clipboard and attaches on click',
    (tester) async {
      var clipboardReads = 0;
      String? clipText = 'Snippet from clipboard';
      final (_, l10n) = await pumpQuickAsk(
        tester,
        onClipMedia: () async {
          clipboardReads++;
          return (files: const <String>[], png: null);
        },
        onClipText: () async => clipText,
      );
      expect(clipboardReads, 0);

      await tester.tap(
        find.byWidgetPredicate(
          (w) => w is BistreIconButton && w.icon == BistreUiIcon.paperclip,
        ),
      );
      await tester.pumpAndSettle();
      expect(clipboardReads, 1);
      final ed = tester.widget<EditableText>(find.byType(EditableText));
      expect(ed.controller.text, 'Snippet from clipboard');

      clipText = '';
      await tester.tap(
        find.byWidgetPredicate(
          (w) => w is BistreIconButton && w.icon == BistreUiIcon.paperclip,
        ),
      );
      await tester.pumpAndSettle();
      expect(clipboardReads, 2);
      expect(find.text(l10n.t(L10nKey.quickAskClipboardEmpty)), findsOneWidget);
    },
  );

  testWidgets('QuickAskScreen pins, escapes when unpinned, and hands off', (
    tester,
  ) async {
    final hostCalls = <(String, Map<String, Object?>?)>[];
    BistreQuickAskHost.debugInvokeOverride = (method, args) async {
      hostCalls.add((method, args));
      return true;
    };
    addTearDown(() => BistreQuickAskHost.debugInvokeOverride = null);
    final (ctrl, _) = await pumpQuickAsk(tester);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(hostCalls.any((c) => c.$1 == 'hideQuickAskWindow'), isTrue);
    hostCalls.clear();

    await tester.tap(
      find.byWidgetPredicate(
        (w) => w is BistreIconButton && w.icon == BistreUiIcon.pin,
      ),
    );
    await tester.pump();
    expect(
      hostCalls.any(
        (c) => c.$1 == 'setQuickAskPinned' && c.$2?['pinned'] == true,
      ),
      isTrue,
    );
    hostCalls.clear();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(hostCalls.any((c) => c.$1 == 'hideQuickAskWindow'), isFalse);

    await tester.tap(
      find.byWidgetPredicate(
        (w) => w is BistreIconButton && w.icon == BistreUiIcon.exportIcon,
      ),
    );
    await tester.pump();
    expect(
      hostCalls.any(
        (c) =>
            c.$1 == 'openInMainWindow' &&
            c.$2?['threadId'] == ctrl.activeThread?.id,
      ),
      isTrue,
    );
  });

  testWidgets(
    'main window handoff selects exact thread and Linux settings shows unsupported notice',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final mainChat = gw.seedThread(title: 'Main Chat', updatedAtMs: 1000);
      await withShell(tester, gw: gw, (s) async {
        final ctrl = s.controller;
        ctrl.openSettingsAt(SettingsTab.appearance, sectionKey: 'shortcuts');
        await tester.pumpAndSettle();
        BistreQuickAskHost.quickEntryUnsupported.value = true;
        await tester.pumpAndSettle();
        final unsupported = find.text(
          s.t(L10nKey.shortcutsQuickEntryUnsupported),
        );
        await tester.scrollUntilVisible(
          unsupported,
          200,
          scrollable: find.byType(Scrollable).last,
        );
        expect(find.byType(ShortcutsSettingsView), findsOneWidget);
        expect(unsupported, findsOneWidget);

        final quickThread = gw.seedThread(
          title: 'Quick Question',
          updatedAtMs: 2000,
        );
        gw.seedNode(
          threadId: quickThread.id,
          role: 'user',
          content: 'Explain Rust Pin',
        );
        expect(ctrl.activeThread?.id, mainChat.id);

        BistreQuickAskHost.handleHostCall(
          MethodCall('onOpenThreadFromQuickAsk', <String, Object?>{
            'threadId': quickThread.id,
          }),
        );
        await tester.pumpAndSettle();
        expect(ctrl.settingsOpen, isFalse);
        expect(ctrl.activeThread?.id, quickThread.id);
      });
    },
  );
}
