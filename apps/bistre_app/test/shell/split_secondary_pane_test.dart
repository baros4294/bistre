import 'dart:io';

import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/overlays/bistre_selection_controls.dart';
import 'package:bistre_app/design/overlays/context_menu.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/design/theme/math_font_gate.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/quick_ask/quick_ask_screen.dart';
import 'package:bistre_app/features/settings/appearance/shortcuts_settings_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/screen/split_secondary_pane.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/desktop_host.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart' show tapVisible;
import '../support/test_helpers.dart';

Future<void> _ensureMathFont(WidgetTester tester) async {
  await tester.runAsync(() async {
    final file = File('assets/fonts/noto-sans-math-regular.ttf').existsSync()
        ? File('assets/fonts/noto-sans-math-regular.ttf')
        : File('apps/bistre_app/assets/fonts/noto-sans-math-regular.ttf');
    await MathFontGate.ensureLoaded(
      source: Future<ByteData>.value(
        ByteData.sublistView(file.readAsBytesSync()),
      ),
    );
    await Future<void>.delayed(Duration.zero);
  });
  await tester.pump();
}

void main() {
  testWidgets(
    'sidebar context menu opens exact thread in split view on wide desktop and hides on narrow viewport',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final primary = gw.seedThread(
        title: 'API migration plan',
        updatedAtMs: 3000,
      );
      final target = gw.seedThread(
        title: 'SQLite WAL locking',
        updatedAtMs: 2000,
      );
      gw.seedNode(
        threadId: target.id,
        role: 'assistant',
        content: 'WAL allows concurrent readers.',
      );

      await withShell(t, gw: gw, (s) async {
        final side = find.byType(FolioSidebar);
        final targetRow = find.descendant(
          of: side,
          matching: find.text('SQLite WAL locking'),
        );
        await t.tap(targetRow, buttons: kSecondaryButton);
        await pumpFrames(t);

        final openInSplit = find.text(s.t(L10nKey.threadOpenInSplitView));
        expect(openInSplit, findsOneWidget);
        await tapVisible(t, openInSplit);
        await pumpFrames(t);

        expect(find.byType(SplitSecondaryPane), findsOneWidget);
        expect(s.controller.splitViewOpen, isTrue);
        expect(s.controller.splitSecondaryThreadId, target.id);
        expect(s.controller.activeThread?.id, primary.id);
        expect(
          find.descendant(
            of: find.byType(SplitSecondaryPane),
            matching: find.textContaining('WAL allows concurrent readers.'),
          ),
          findsOneWidget,
        );
      });

      final narrowGw = RecordingStubGateway(seedConnectedOpenAi: true);
      narrowGw.seedThread(title: 'API migration plan', updatedAtMs: 3000);
      narrowGw.seedThread(title: 'SQLite WAL locking', updatedAtMs: 2000);
      await withShell(t, gw: narrowGw, (s) async {
        t.view.physicalSize = const Size(820, 800);
        await t.pumpAndSettle();
        final side = find.byType(FolioSidebar);
        expect(t.widget<FolioSidebar>(side).canSplitView, isFalse);
        final targetRow = find.descendant(
          of: side,
          matching: find.text('SQLite WAL locking'),
        );
        final menu = t.widget<ContextMenuRegion>(
          find.ancestor(
            of: targetRow,
            matching: find.byType(ContextMenuRegion),
          ),
        );
        final labels = menu.entries.map((e) => e.label).toList();
        expect(labels, contains(s.t(L10nKey.threadRename)));
        expect(labels, isNot(contains(s.t(L10nKey.threadOpenInSplitView))));
      });
    },
  );

  testWidgets(
    'CommandPalette opens split view, header BistreDropdown switches thread, and close button uses shellClose',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final primary = gw.seedThread(title: 'Primary thread', updatedAtMs: 3000);
      final second = gw.seedThread(title: 'Second thread', updatedAtMs: 2000);
      final third = gw.seedThread(title: 'Third thread', updatedAtMs: 1000);
      gw.seedNode(
        threadId: second.id,
        role: 'assistant',
        content: 'Second body text',
      );
      gw.seedNode(
        threadId: third.id,
        role: 'assistant',
        content: 'Third body text',
      );

      await withShell(t, gw: gw, (s) async {
        // Open Split View via CommandPalette (Ctrl+K).
        await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await t.sendKeyEvent(LogicalKeyboardKey.keyK);
        await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await pumpFrames(t);
        await tapVisible(t, find.text(s.t(L10nKey.paletteSplitView)));
        await pumpFrames(t);

        final pane = find.byType(SplitSecondaryPane);
        expect(pane, findsOneWidget);
        expect(s.controller.splitSecondaryThreadId, second.id);

        // Switch secondary thread via header BistreDropdown without changing primary thread.
        final dropdown = find.descendant(
          of: pane,
          matching: find.byType(BistreDropdown<String>),
        );
        expect(dropdown, findsOneWidget);
        await tapVisible(t, dropdown);
        await pumpFrames(t);
        await tapVisible(
          t,
          find.descendant(
            of: find.byKey(const ValueKey<String>('bistre_dropdown_menu')),
            matching: find.text('Third thread'),
          ),
        );
        await pumpFrames(t);

        expect(s.controller.splitViewOpen, isTrue);
        expect(s.controller.splitSecondaryThreadId, third.id);
        expect(s.controller.activeThread?.id, primary.id);
        expect(
          find.descendant(
            of: pane,
            matching: find.textContaining('Third body text'),
          ),
          findsOneWidget,
        );

        // Unknown thread ID fails closed without changing state.
        s.controller.setSplitSecondaryThread('non-existent-thread');
        expect(s.controller.splitSecondaryThreadId, third.id);

        // Close button exposes shellClose semantics label and closes split view.
        final closeBtn = find.descendant(
          of: pane,
          matching: find.byWidgetPredicate(
            (w) =>
                w is BistreIconButton &&
                w.icon == BistreUiIcon.close &&
                w.semanticsLabel == s.t(L10nKey.shellClose),
          ),
        );
        expect(closeBtn, findsOneWidget);
        await tapVisible(t, closeBtn);
        await pumpFrames(t);
        expect(s.controller.splitViewOpen, isFalse);
        expect(find.byType(SplitSecondaryPane), findsNothing);
      });
    },
  );

  testWidgets(
    'SplitSecondaryPane renders Markdown with copy/save wiring, respects UiDisplayPrefs, and enables SelectableRegion',
    (t) async {
      await _ensureMathFont(t);
      final copied = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.setData') {
              final args = call.arguments as Map<Object?, Object?>?;
              copied.add(args?['text'] as String? ?? '');
            }
            return null;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null),
      );

      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.seedThread(title: 'Primary', updatedAtMs: 2000);
      final ref = gw.seedThread(title: 'SQLite WAL locking', updatedAtMs: 1000);
      final userNode = gw.seedNode(
        threadId: ref.id,
        role: 'user',
        content: '**SQLITE_BUSY** question',
      );
      gw.seedNode(
        threadId: ref.id,
        parentId: userNode.id,
        role: 'assistant',
        content:
            '## Recommended WAL Configuration\n\n'
            '- Journal mode: WAL\n\n'
            'See [SQLite docs](https://sqlite.org/wal.html) and \$x^2\$.\n\n'
            '| Pragma | Value |\n|---|---|\n| mode | WAL |\n\n'
            '```sql\nPRAGMA journal_mode=WAL;\n```',
      );

      await withShell(t, gw: gw, (s) async {
        s.controller.setSplitSecondaryThread(ref.id);
        await pumpFrames(t);

        final pane = find.byType(SplitSecondaryPane);
        final selectable = find.descendant(
          of: pane,
          matching: find.byType(SelectableRegion),
        );
        expect(selectable, findsOneWidget);
        expect(
          t.widget<SelectableRegion>(selectable).selectionControls,
          isA<BistreSelectionControls>(),
        );

        final mdFinder = find.descendant(
          of: pane,
          matching: find.byType(MarkdownFolioView),
        );
        expect(mdFinder, findsNWidgets(2));
        final firstMd = t.widget<MarkdownFolioView>(mdFinder.first);
        expect(firstMd.renderMath, isTrue);
        expect(firstMd.foldCodeBlocks, isFalse);
        expect(firstMd.onSaveCode, isNotNull);
        expect(firstMd.onOpenLink, isNotNull);

        // Copy code button inside secondary pane copies the fenced SQL block.
        final copyCodeBtn = find.descendant(
          of: pane,
          matching: find.bySemanticsLabel(s.t(L10nKey.chatCodeCopy)),
        );
        expect(copyCodeBtn, findsOneWidget);
        await tapVisible(t, copyCodeBtn);
        await pumpFrames(t);
        expect(copied.last, contains('PRAGMA journal_mode=WAL;'));

        // Respect UiDisplayPrefs: renderUserMarkdown, renderMathFormulas, autoCollapseCodeBlocks.
        await s.controller.saveUiPrefs(
          s.controller.uiPrefs.copyWith(
            renderUserMarkdown: false,
            renderMathFormulas: false,
            autoCollapseCodeBlocks: true,
          ),
        );
        await pumpFrames(t);

        expect(mdFinder, findsOneWidget);
        final assistantMd = t.widget<MarkdownFolioView>(mdFinder.first);
        expect(assistantMd.renderMath, isFalse);
        expect(assistantMd.foldCodeBlocks, isTrue);
        expect(
          find.descendant(
            of: pane,
            matching: find.text('**SQLITE_BUSY** question'),
          ),
          findsOneWidget,
        );
        // Drain lazy NotoSansMath registration frame before unmounting.
        await t.pumpAndSettle();
      });
    },
  );

  testWidgets(
    'SplitSecondaryPane stays overflow-free at 200% text scale, narrow split width, and RTL locale',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.seedThread(title: 'Primary', updatedAtMs: 2000);
      final rtlThread = gw.seedThread(
        title: 'A very long reference conversation title that must ellipsize cleanly without overflowing',
        updatedAtMs: 1000,
      );
      gw.seedNode(
        threadId: rtlThread.id,
        role: 'assistant',
        content: 'مرحبا بالعالم\n\n```sql\nSELECT 1;\n```',
      );

      await withShell(t, gw: gw, scale: 2.0, locale: 'ar', (s) async {
        t.view.physicalSize = const Size(980, 700);
        await pumpFrames(t);
        s.controller.setSplitSecondaryThread(rtlThread.id);
        await pumpFrames(t);

        expect(find.byType(SplitSecondaryPane), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(SplitSecondaryPane),
            matching: find.byType(BistreDropdown<String>),
          ),
          findsOneWidget,
        );
        expect(t.takeException(), isNull);
      });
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
