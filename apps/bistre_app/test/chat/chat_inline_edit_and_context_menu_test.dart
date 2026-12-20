import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_interactive.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/overlays/context_menu.dart';
import 'package:bistre_app/design/overlays/popover_placement.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

Finder _ed(String x) =>
    find.byWidgetPredicate((w) => w is EditableText && w.controller.text == x);
Future<void> _settle(WidgetTester t) => pumpFrames(t, 6);
const _tap = tapVisible;
const _open = openChatShell;

Future<void> _sendTab(WidgetTester tester, {bool shift = false}) async {
  if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
  await tester.sendKeyEvent(LogicalKeyboardKey.tab);
  if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
  await tester.pump();
}

Widget _focusBtn(FocusNode node, String label, VoidCallback onTap) =>
    BistreInteractive(
      focusNode: node,
      semanticsLabel: label,
      onTap: onTap,
      builder: (_, _, _) => InkText(label),
    );

void main() {
  testWidgets('inline edit keepalive and single-pass branch index', (t) async {
    final sem = t.ensureSemantics();
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    await seedConversation(
      gw,
      title: 'Long',
      messages: 40,
      body: (i) => i.isEven
          ? 'question number $i'
          : 'answer number $i\n\n${'A long paragraph line. ' * 30}',
    );
    await withShell(t, gw: gw, (s) async {
      final feed = find.byType(CustomScrollView).last;
      final sc = find.descendant(of: feed, matching: find.byType(Scrollable));
      final pos = t.state<ScrollableState>(sc.first).position;
      pos.jumpTo(0);
      await pumpFrames(t, 4);
      final first = find.textContaining(
        'question number 0',
        findRichText: true,
      );
      await t.tap(first.first);
      await pumpFrames(t, 4);
      await t.tap(iconButtonByLabel(s.t(L10nKey.chatActionEdit)).first);
      await pumpFrames(t, 4);
      await t.enterText(
        _ed('question number 0'),
        'question number 0, reworded',
      );
      await t.pump();
      FocusManager.instance.primaryFocus?.unfocus();
      await t.pump();
      pos.jumpTo(pos.maxScrollExtent);
      await pumpFrames(t, 4);
      expect(first, findsNothing);
      pos.jumpTo(0);
      await pumpFrames(t, 4);
      expect(_ed('question number 0, reworded'), findsOne);
    });
    sem.dispose();

    final gw3 = RecordingStubGateway(seedConnectedOpenAi: true);
    await seedConversation(
      gw3,
      title: 'Big',
      messages: 300,
      body: (i) => 'm$i',
    );
    await _open(t, gw3, layout: ShellLayout.desktop, (s) async {
      await s.controller.loadAllEarlierNodes();
      final before = s.controller.debugBranchIndexBuilds;
      for (final n in s.controller.visibleBranchNodes) {
        s.controller.branchInfoFor(n);
      }
      expect(s.controller.visibleBranchNodes, hasLength(300));
      expect(
        s.controller.debugBranchIndexBuilds - before,
        lessThanOrEqualTo(1),
      );
    });
  });

  testWidgets('user Regen Stop, Previous toast, Copy check, right-click menu', (
    t,
  ) async {
    final writes = mockClipboard(t);
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final th = gw.seedThread(title: 'Retry', updatedAtMs: 1000);
    final user = gw.seedNode(
      threadId: th.id,
      role: 'user',
      content: 'Try again',
    );
    await _open(t, gw, layout: ShellLayout.desktop, (s) async {
      gw.gate('regenerateReply');
      await t.tap(iconButtonByLabel(s.t(L10nKey.chatActionRegenerate)));
      await t.pump();
      expect(s.controller.isStreaming, isTrue);
      expect(find.bySemanticsLabel(s.t(L10nKey.chatActionStop)), findsOne);
      gw.release('regenerateReply');
      await _settle(t);
      expect(gw.callsTo('regenerateReply').single.args['userNodeId'], user.id);

      EngineNode lastReply() => s.controller.visibleBranchNodes.lastWhere(
        (n) => n.role == 'assistant',
      );
      final before = lastReply();
      await s.controller.regenerateFromAssistantNode(before);
      await _settle(t);
      expect(
        (s.controller.toastKey, s.controller.toastActionKey),
        (L10nKey.toastRegenerated, L10nKey.toastRegeneratedPrevious),
      );
      expect(lastReply().id, isNot(before.id));
      await _tap(t, find.text(s.t(L10nKey.toastRegeneratedPrevious)));
      expect(
        (lastReply().id, s.controller.toastKey, s.controller.activeThread?.id),
        (before.id, null, th.id),
      );

      final copyBtn = iconButtonByLabel(s.t(L10nKey.chatActionCopy)).first;
      await t.tap(copyBtn);
      await t.pump();
      final check = iconButtonByLabel(s.t(L10nKey.chatActionCopied));
      expect(check, findsOne);
      await t.pump(const Duration(milliseconds: 1500));
      expect(check, findsNothing);

      final del = s.t(L10nKey.chatActionDelete);
      bool hasDel(Widget w) =>
          w is ContextMenuRegion && w.entries.any((e) => e.label == del);
      final msg = find
          .descendant(
            of: find.byType(FolioMessageFeed),
            matching: find.byWidgetPredicate(hasDel),
          )
          .last;
      await t.tapAt(
        t.getBottomLeft(msg) + const Offset(80, -16),
        buttons: kSecondaryButton,
      );
      await _settle(t);
      final copyItem = find.text(s.t(L10nKey.chatActionCopy));
      expect(copyItem, findsOne);
      expect(find.text(del), findsWidgets);
      await t.tap(copyItem);
      await _settle(t);
      expect(writes.last, isNotEmpty);
      expect(copyItem, findsNothing);

      final side = find.byType(FolioSidebar);
      final row = find
          .descendant(of: side, matching: find.byType(ContextMenuRegion))
          .first;
      await t.tap(row, buttons: kSecondaryButton);
      await _settle(t);
      final ren = find.text(s.t(L10nKey.threadRename));
      expect(ren, findsOne);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await _settle(t);
      expect(ren, findsNothing);
    });
  });

  testWidgets(
    'FolioModalBackdrop traps Tab and Shift+Tab, dismisses on Escape, and restores focus',
    (tester) async {
      final bgFocus = FocusNode(debugLabel: 'bg');
      final firstFocus = FocusNode(debugLabel: 'modal_first');
      final lastFocus = FocusNode(debugLabel: 'modal_last');
      addTearDown(() {
        bgFocus.dispose();
        firstFocus.dispose();
        lastFocus.dispose();
      });

      var showModal = false;
      late StateSetter rebuild;
      await pumpThemed(
        tester,
        StatefulBuilder(
          builder: (_, setState) {
            rebuild = setState;
            return Stack(
              children: [
                Center(
                  child: _focusBtn(
                    bgFocus,
                    'Open Modal',
                    () => setState(() => showModal = true),
                  ),
                ),
                if (showModal)
                  FolioModalBackdrop(
                    reduceMotionOverride: true,
                    onDismiss: () => setState(() => showModal = false),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _focusBtn(firstFocus, 'Modal First', () {}),
                        _focusBtn(lastFocus, 'Modal Last', () {}),
                      ],
                    ),
                  ),
              ],
            );
          },
        ),
        settle: true,
      );

      bgFocus.requestFocus();
      await tester.pump();
      expect(bgFocus.hasFocus, isTrue);

      rebuild(() => showModal = true);
      await tester.pumpAndSettle();
      expect(bgFocus.hasFocus, isFalse);

      await _sendTab(tester);
      expect(firstFocus.hasFocus, isTrue);
      await _sendTab(tester);
      expect(lastFocus.hasFocus, isTrue);
      await _sendTab(tester);
      expect(firstFocus.hasFocus, isTrue);
      await _sendTab(tester, shift: true);
      expect(lastFocus.hasFocus, isTrue);
      expect(bgFocus.hasFocus, isFalse);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(showModal, isFalse);
      expect(bgFocus.hasFocus, isTrue);
    },
  );

  testWidgets(
    'FolioModalBackdrop does not intercept Escape or Tab during IME composition',
    (tester) async {
      final ctrl = TextEditingController();
      final inputFocus = FocusNode(debugLabel: 'ime_input');
      final secondFocus = FocusNode(debugLabel: 'second_btn');
      addTearDown(() {
        ctrl.dispose();
        inputFocus.dispose();
        secondFocus.dispose();
      });

      var dismissed = false;
      await pumpThemed(
        tester,
        FolioModalBackdrop(
          reduceMotionOverride: true,
          onDismiss: () => dismissed = true,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 240,
                child: QuillInput(
                  controller: ctrl,
                  focusNode: inputFocus,
                  placeholder: 'Compose',
                  onSubmitted: () {},
                ),
              ),
              _focusBtn(secondFocus, 'Done', () {}),
            ],
          ),
        ),
        settle: true,
      );

      inputFocus.requestFocus();
      await tester.pump();
      ctrl.value = const TextEditingValue(
        text: 'ni',
        selection: TextSelection.collapsed(offset: 2),
        composing: TextRange(start: 0, end: 2),
      );
      await tester.pump();

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(dismissed, isFalse);
      expect(inputFocus.hasFocus, isTrue);

      await _sendTab(tester);
      expect(secondFocus.hasFocus, isFalse);

      ctrl.value = const TextEditingValue(
        text: 'ni',
        selection: TextSelection.collapsed(offset: 2),
      );
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(dismissed, isTrue);
    },
  );

  testWidgets(
    'BistreAnchoredPopover cycles Tab and Shift+Tab, dismisses on Escape, and restores focus',
    (tester) async {
      final overlayCtrl = FolioOverlayController();
      final link = LayerLink();
      final triggerFocus = FocusNode(debugLabel: 'pop_trigger');
      final bgFocus = FocusNode(debugLabel: 'pop_bg');
      final firstFocus = FocusNode(debugLabel: 'pop_first');
      final secondFocus = FocusNode(debugLabel: 'pop_second');
      addTearDown(() {
        triggerFocus.dispose();
        bgFocus.dispose();
        firstFocus.dispose();
        secondFocus.dispose();
      });

      late BuildContext anchorCtx;
      await pumpThemed(
        tester,
        Column(
          children: [
            _focusBtn(bgFocus, 'Background Control', () {}),
            FolioOverlay(
              controller: overlayCtrl,
              overlayBuilder: (_) => BistreAnchoredPopover(
                anchorContext: anchorCtx,
                link: link,
                onDismiss: overlayCtrl.hide,
                preferredWidth: 220,
                reduceMotionOverride: true,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _focusBtn(firstFocus, 'Popover First', () {}),
                    _focusBtn(secondFocus, 'Popover Second', () {}),
                  ],
                ),
              ),
              child: Builder(
                builder: (ctx) {
                  anchorCtx = ctx;
                  return CompositedTransformTarget(
                    link: link,
                    child: _focusBtn(triggerFocus, 'Open', overlayCtrl.show),
                  );
                },
              ),
            ),
          ],
        ),
        size: const Size(800, 600),
        settle: true,
      );

      triggerFocus.requestFocus();
      await tester.pump();
      overlayCtrl.show();
      await tester.pumpAndSettle();

      await _sendTab(tester);
      expect(firstFocus.hasFocus, isTrue);
      await _sendTab(tester);
      expect(secondFocus.hasFocus, isTrue);
      await _sendTab(tester, shift: true);
      expect(firstFocus.hasFocus, isTrue);
      await _sendTab(tester, shift: true);
      expect(secondFocus.hasFocus, isTrue);
      expect(bgFocus.hasFocus, isFalse);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(BistreAnchoredPopover), findsNothing);
      expect(triggerFocus.hasFocus, isTrue);
    },
  );

  testWidgets(
    'ContextMenuRegion opens via Shift+F10 and ContextMenu key, traps Tab/Shift+Tab, restores focus on Escape and action, and respects intentional focus transfer',
    (tester) async {
      final triggerFocus = FocusNode(debugLabel: 'ctx_trigger');
      final bgFocus = FocusNode(debugLabel: 'ctx_bg');
      final targetFocus = FocusNode(debugLabel: 'ctx_target');
      addTearDown(() {
        triggerFocus.dispose();
        bgFocus.dispose();
        targetFocus.dispose();
      });

      var copyCount = 0;
      await pumpThemed(
        tester,
        Column(
          children: [
            _focusBtn(bgFocus, 'Outside Button', () {}),
            _focusBtn(targetFocus, 'Move Target', () {}),
            ContextMenuRegion(
              entries: <ContextMenuEntry>[
                ContextMenuEntry(
                  label: 'Copy',
                  icon: BistreUiIcon.copy,
                  onSelected: () => copyCount++,
                ),
                ContextMenuEntry(
                  label: 'Focus Target',
                  icon: BistreUiIcon.edit,
                  onSelected: targetFocus.requestFocus,
                ),
              ],
              child: _focusBtn(triggerFocus, 'Target Region', () {}),
            ),
          ],
        ),
        size: const Size(800, 600),
        settle: true,
      );

      triggerFocus.requestFocus();
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.f10);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
      expect(find.text('Copy'), findsOneWidget);
      expect(find.text('Focus Target'), findsOneWidget);

      await _sendTab(tester);
      await _sendTab(tester);
      await _sendTab(tester, shift: true);
      expect(bgFocus.hasFocus, isFalse);
      expect(triggerFocus.hasFocus, isFalse);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('Copy'), findsNothing);
      expect(triggerFocus.hasFocus, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.contextMenu);
      await tester.pumpAndSettle();
      expect(find.text('Copy'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(copyCount, 1);
      expect(triggerFocus.hasFocus, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.contextMenu);
      await tester.pumpAndSettle();
      await _sendTab(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(targetFocus.hasFocus, isTrue);
    },
  );
}
