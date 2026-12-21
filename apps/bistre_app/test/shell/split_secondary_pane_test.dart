import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/controls/bistre_interactive.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/overlays/bistre_selection_controls.dart';
import 'package:bistre_app/design/overlays/context_menu.dart';
import 'package:bistre_app/design/overlays/hover_hint.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/theme/math_font_gate.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/overlays/floating_voice_pill.dart';
import 'package:bistre_app/features/shell/chrome/chat_header_actions.dart';
import 'package:bistre_app/features/shell/chrome/chat_tab_strip.dart';
import 'package:bistre_app/features/shell/chrome/tab_switcher_modal.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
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

  List<String> collectLabels(SemanticsNode root) {
    final out = <String>[];
    void visit(SemanticsNode n) {
      if (n.label.isNotEmpty) out.add(n.label);
      n.visitChildren((c) {
        visit(c);
        return true;
      });
    }

    visit(root);
    return out;
  }

  testWidgets(
    'StreamingPulseDot exposes Semantics when labeled and ExcludeSemantics when null',
    (tester) async {
      final sem = tester.ensureSemantics();
      try {
        await pumpFresh(
          tester,
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Semantics(
                container: true,
                child: const StreamingPulseDot(
                  key: ValueKey<String>('labeled-dot'),
                  reduceMotionOverride: true,
                  semanticsLabel: 'Replying',
                ),
              ),
              Semantics(
                container: true,
                child: const StreamingPulseDot(
                  key: ValueKey<String>('decorative-dot'),
                  reduceMotionOverride: true,
                ),
              ),
            ],
          ),
        );
        final labeled = find.byKey(const ValueKey<String>('labeled-dot'));
        final decorative = find.byKey(const ValueKey<String>('decorative-dot'));
        expect(
          find.descendant(of: labeled, matching: find.byType(Semantics)),
          findsOneWidget,
        );
        expect(
          tester.getSemantics(labeled).getSemanticsData().label,
          'Replying',
        );
        expect(
          find.descendant(
            of: decorative,
            matching: find.byType(ExcludeSemantics),
          ),
          findsOneWidget,
        );
        expect(collectLabels(tester.getSemantics(decorative)), isEmpty);
      } finally {
        sem.dispose();
      }
    },
  );

  testWidgets('_ChatTab and CompactTabBadge announce streaming state', (
    tester,
  ) async {
    final sem = tester.ensureSemantics();
    try {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final t1 = gw.seedThread(title: 'Alpha Notes', updatedAtMs: 2000);
      final t2 = gw.seedThread(title: 'Beta Draft', updatedAtMs: 1000);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.bootstrap('memory');
      await ctrl.selectThread(t2.id);
      await ctrl.selectThread(t1.id);

      final l10n = await pumpFresh(
        tester,
        ListenableBuilder(
          listenable: ctrl,
          builder: (_, _) => Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(width: 600, child: ChatTabStrip(controller: ctrl)),
              ChatHeaderActions(
                controller: ctrl,
                isWide: false,
                canDockInspector: false,
                sidebarOpen: false,
                stacked: false,
                onToggleSearch: () {},
              ),
            ],
          ),
        ),
        settle: true,
      );

      final tabBtn = find.descendant(
        of: find.byKey(ValueKey<String>(t2.id)),
        matching: find.byType(BistreInteractive),
      );
      final badge = find.byType(CompactTabBadge);
      final badgeBtn = find.descendant(
        of: badge,
        matching: find.byType(BistreInteractive),
      );
      final countText = l10n.t(L10nKey.shellTabsCount, {'count': 2});
      final replyingBg = l10n.t(L10nKey.shellTabsReplyingBackground);
      expect(
        tester.getSemantics(tabBtn.first).getSemanticsData().label,
        'Beta Draft',
      );
      expect(tester.getSemantics(badgeBtn).getSemanticsData().label, countText);

      gw.emit(RunStartedEvent(threadId: t2.id, nodeId: 'run-beta'));
      await tester.pump();
      await tester.pump();

      final tabSem = tester.getSemantics(tabBtn.first).getSemanticsData().label;
      expect(tabSem, contains('Beta Draft'));
      expect(tabSem, contains(l10n.t(L10nKey.sidebarRunRunning)));

      final badgeSem = tester.getSemantics(badgeBtn).getSemanticsData().label;
      expect(badgeSem, contains(countText));
      expect(badgeSem, contains(replyingBg));
      final hint = tester.widget<HoverHint>(
        find.descendant(of: badge, matching: find.byType(HoverHint)),
      );
      expect(hint.message, contains(replyingBg));
    } finally {
      sem.dispose();
    }
  });

  testWidgets(
    'TabSwitcherModal and FloatingVoicePill keep StreamingPulseDot decorative',
    (tester) async {
      final sem = tester.ensureSemantics();
      try {
        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        final t1 = gw.seedThread(title: 'Alpha Notes', updatedAtMs: 2000);
        final t2 = gw.seedThread(title: 'Beta Draft', updatedAtMs: 1000);
        final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New');
        addTearDown(() async {
          ctrl.dispose();
          await gw.shutdown();
        });
        await ctrl.bootstrap('memory');
        await ctrl.selectThread(t2.id);
        await ctrl.selectThread(t1.id);
        gw.emit(RunStartedEvent(threadId: t2.id, nodeId: 'run-beta'));
        ctrl.media.dictatingActive = true;

        final l10n = await pumpFresh(
          tester,
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 500,
                height: 320,
                child: TabSwitcherModal(
                  controller: ctrl,
                  isWide: true,
                  onClose: () {},
                ),
              ),
              FloatingVoicePill(controller: ctrl),
            ],
          ),
        );
        await tester.pump();

        final replyingBg = l10n.t(L10nKey.shellTabsReplyingBackground);
        final modalLabels = collectLabels(
          tester.getSemantics(find.byType(TabSwitcherModal)),
        );
        expect(modalLabels.where((l) => l.contains(replyingBg)).length, 1);

        final voiceLabels = collectLabels(
          tester.getSemantics(find.byType(FloatingVoicePill)),
        );
        expect(
          voiceLabels
              .where((l) => l.contains(l10n.t(L10nKey.voicePillListening)))
              .length,
          1,
        );
      } finally {
        sem.dispose();
      }
    },
  );
}
