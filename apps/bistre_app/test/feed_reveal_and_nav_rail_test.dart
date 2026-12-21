import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/bistre_live_status.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/folio_message_cards.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/overlays/message_nav_rail.dart';
import 'package:bistre_app/features/chat/timeline/committed_tool_steps.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/quick_ask/quick_ask_screen.dart';
import 'package:bistre_app/features/settings/appearance/shortcuts_settings_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/desktop_host.dart';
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
