import 'dart:io';
import 'dart:ui' show Tristate;

import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/overlays/bistre_selection_controls.dart';
import 'package:bistre_app/design/overlays/context_menu.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/theme/math_font_gate.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/shell/chrome/chat_header_actions.dart';
import 'package:bistre_app/features/shell/screen/folio_shell_parts.dart';
import 'package:bistre_app/features/shell/screen/split_secondary_pane.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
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
