import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/motion/sidebar_drawer_host.dart';
import 'package:bistre_app/design/overlays/popover_placement.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/overlays/chat_overlays.dart';
import 'package:bistre_app/features/quick_ask/quick_ask_screen.dart';
import 'package:bistre_app/features/shell/chrome/global_search_hit_card.dart';
import 'package:bistre_app/features/shell/chrome/inline_find_bar.dart';
import 'package:bistre_app/features/shell/chrome/tab_switcher_modal.dart';
import 'package:bistre_app/features/subagents/subagent_live_drawer_parts.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

Future<void> _sendTab(WidgetTester tester, {bool shift = false}) async {
  if (shift) {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
  }
  await tester.sendKeyEvent(LogicalKeyboardKey.tab);
  if (shift) {
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
  }
  await tester.pump();
}

Widget _withTabTraversal(Widget child) => Shortcuts(
  shortcuts: const <ShortcutActivator, Intent>{
    SingleActivator(LogicalKeyboardKey.tab): NextFocusIntent(),
  },
  child: Actions(
    actions: <Type, Action<Intent>>{NextFocusIntent: NextFocusAction()},
    child: child,
  ),
);

Widget _focusBtn(FocusNode node, String label, VoidCallback onTap) =>
    BistreInteractive(
      focusNode: node,
      semanticsLabel: label,
      onTap: onTap,
      builder: (_, _, _) => InkText(label),
    );

void main() {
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
                  semanticsLabel: 'Compose',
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
    'InteractiveSidebarHost excludes collapsed controls from Tab, traps Tab/Shift+Tab when open, and restores focus on Escape',
    (tester) async {
      final ctrl = InteractiveSidebarController();
      final bgA = FocusNode(debugLabel: 'bg_a');
      final bgB = FocusNode(debugLabel: 'bg_b');
      final drawerA = FocusNode(debugLabel: 'drawer_a');
      final drawerB = FocusNode(debugLabel: 'drawer_b');
      addTearDown(() {
        ctrl.dispose();
        bgA.dispose();
        bgB.dispose();
        drawerA.dispose();
        drawerB.dispose();
      });

      await pumpThemed(
        tester,
        _withTabTraversal(
          InteractiveSidebarHost(
            controller: ctrl,
            reduceMotionOverride: true,
            sidebar: Column(
              children: [
                _focusBtn(drawerA, 'Drawer A', () {}),
                _focusBtn(drawerB, 'Drawer B', () {}),
              ],
            ),
            child: Column(
              children: [
                _focusBtn(bgA, 'Main A', ctrl.open),
                _focusBtn(bgB, 'Main B', () {}),
              ],
            ),
          ),
        ),
        size: const Size(390, 844),
        settle: true,
      );

      // Collapsed drawer controls must receive zero Tab stops.
      bgA.requestFocus();
      await tester.pump();
      await _sendTab(tester);
      expect(bgB.hasFocus, isTrue);
      expect(drawerA.hasFocus, isFalse);
      expect(drawerB.hasFocus, isFalse);
      await _sendTab(tester);
      expect(bgA.hasFocus, isTrue);
      expect(drawerA.hasFocus, isFalse);
      expect(drawerB.hasFocus, isFalse);

      // Open drawer from focused Main A, cycle Tab and Shift+Tab inside drawer,
      // then dismiss with Escape and verify focus returns to Main A.
      bgA.requestFocus();
      await tester.pump();
      ctrl.open();
      await tester.pumpAndSettle();
      expect(ctrl.isOpen, isTrue);

      await _sendTab(tester);
      expect(drawerA.hasFocus, isTrue);
      await _sendTab(tester);
      expect(drawerB.hasFocus, isTrue);
      await _sendTab(tester);
      expect(drawerA.hasFocus, isTrue);
      await _sendTab(tester, shift: true);
      expect(drawerB.hasFocus, isTrue);
      expect(bgA.hasFocus, isFalse);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(ctrl.isOpen, isFalse);
      expect(bgA.hasFocus, isTrue);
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
    'SidebarDock overlay DrawerOverlayTrap wraps Tab/Shift+Tab and restores focus on Escape',
    (tester) async {
      final mainFocus = FocusNode(debugLabel: 'dock_main');
      final sideA = FocusNode(debugLabel: 'dock_side_a');
      final sideB = FocusNode(debugLabel: 'dock_side_b');
      addTearDown(() {
        mainFocus.dispose();
        sideA.dispose();
        sideB.dispose();
      });

      var open = false;
      late StateSetter rebuild;
      await pumpThemed(
        tester,
        StatefulBuilder(
          builder: (_, setState) {
            rebuild = setState;
            return SidebarDock(
              open: open,
              minDockedContentWidth: 400,
              reduceMotionOverride: true,
              onDismissOverlay: () => setState(() => open = false),
              sidebar: SizedBox(
                width: 240,
                child: Column(
                  children: [
                    _focusBtn(sideA, 'Dock A', () {}),
                    _focusBtn(sideB, 'Dock B', () {}),
                  ],
                ),
              ),
              child: Center(
                child: _focusBtn(
                  mainFocus,
                  'Dock Trigger',
                  () => setState(() => open = true),
                ),
              ),
            );
          },
        ),
        size: const Size(500, 600),
        settle: true,
      );

      mainFocus.requestFocus();
      await tester.pump();
      expect(mainFocus.hasFocus, isTrue);

      rebuild(() => open = true);
      await tester.pumpAndSettle();
      expect(mainFocus.hasFocus, isFalse);

      await _sendTab(tester);
      expect(sideA.hasFocus, isTrue);
      await _sendTab(tester);
      expect(sideB.hasFocus, isTrue);
      await _sendTab(tester);
      expect(sideA.hasFocus, isTrue);
      await _sendTab(tester, shift: true);
      expect(sideB.hasFocus, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(open, isFalse);
      expect(mainFocus.hasFocus, isTrue);
    },
  );

  testWidgets(
    'BistreOverlayFocusTrap scrolls off-screen controls into view on Tab and Shift+Tab',
    (tester) async {
      final scrollCtrl = ScrollController();
      final nodes = List.generate(8, (i) => FocusNode(debugLabel: 'item_$i'));
      addTearDown(() {
        scrollCtrl.dispose();
        for (final node in nodes) {
          node.dispose();
        }
      });

      await pumpThemed(
        tester,
        FolioModalBackdrop(
          reduceMotionOverride: true,
          onDismiss: () {},
          child: SizedBox(
            width: 240,
            height: 120,
            child: SingleChildScrollView(
              controller: scrollCtrl,
              child: Column(
                children: [
                  for (var i = 0; i < nodes.length; i++)
                    SizedBox(
                      height: 50,
                      child: _focusBtn(nodes[i], 'Item $i', () {}),
                    ),
                ],
              ),
            ),
          ),
        ),
        settle: true,
      );

      final viewport = tester.getRect(find.byType(SingleChildScrollView));
      for (var i = 0; i < nodes.length; i++) {
        await _sendTab(tester);
      }
      expect(nodes.last.hasFocus, isTrue);
      expect(scrollCtrl.offset, greaterThan(0));
      final lastRect = tester.getRect(find.text('Item 7'));
      expect(lastRect.top, greaterThanOrEqualTo(viewport.top - 0.5));
      expect(lastRect.bottom, lessThanOrEqualTo(viewport.bottom + 0.5));

      // Wrap forward to the top item and verify it scrolls back into view.
      await _sendTab(tester);
      expect(nodes.first.hasFocus, isTrue);
      expect(scrollCtrl.offset, closeTo(0.0, 0.5));

      // Wrap backward via Shift+Tab to the bottom item and scroll back up.
      await _sendTab(tester, shift: true);
      expect(nodes.last.hasFocus, isTrue);
      expect(scrollCtrl.offset, greaterThan(0));
      for (var i = 0; i < nodes.length - 1; i++) {
        await _sendTab(tester, shift: true);
      }
      expect(nodes.first.hasFocus, isTrue);
      final firstRect = tester.getRect(find.text('Item 0'));
      expect(firstRect.top, greaterThanOrEqualTo(viewport.top - 0.5));
      expect(firstRect.bottom, lessThanOrEqualTo(viewport.bottom + 0.5));
    },
  );

  testWidgets(
    'SubagentDirectComposer and PaletteModalFrame Focus wrappers skip traversal and handle keys',
    (tester) async {
      final beforeFocus = FocusNode(debugLabel: 'before_wrapper');
      final subCtrl = TextEditingController();
      final subFocus = FocusNode(debugLabel: 'sub_input');
      final queryCtrl = TextEditingController();
      final queryFocus = FocusNode(debugLabel: 'palette_input');
      addTearDown(() {
        beforeFocus.dispose();
        subCtrl.dispose();
        subFocus.dispose();
        queryCtrl.dispose();
        queryFocus.dispose();
      });

      var subKeys = 0;
      await pumpThemed(
        tester,
        _withTabTraversal(
          Column(
            children: [
              _focusBtn(beforeFocus, 'Before', () {}),
              SubagentDirectComposer(
                run: makeAgentRun('t-1', 'running'),
                controller: subCtrl,
                focusNode: subFocus,
                sendingControl: false,
                onKeyEvent: (_, e) {
                  if (e is KeyDownEvent &&
                      e.logicalKey == LogicalKeyboardKey.enter) {
                    subKeys++;
                    return KeyEventResult.handled;
                  }
                  return KeyEventResult.ignored;
                },
                onSubmit: ({interrupt = false}) {},
              ),
            ],
          ),
        ),
        settle: true,
      );
      beforeFocus.requestFocus();
      await tester.pump();
      await _sendTab(tester);
      expect(subFocus.hasFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(subKeys, 1);

      var paletteKeys = 0;
      await pumpFresh(
        tester,
        PaletteModalFrame(
          onDismiss: () {},
          reduceMotionOverride: true,
          onKeyEvent: (_, e) {
            if (e is KeyDownEvent &&
                e.logicalKey == LogicalKeyboardKey.arrowDown) {
              paletteKeys++;
              return KeyEventResult.handled;
            }
            return KeyEventResult.ignored;
          },
          topPadding: 24,
          maxWidth: 480,
          maxHeight: 320,
          queryController: queryCtrl,
          queryFocus: queryFocus,
          placeholder: 'Search',
          semanticsLabel: 'Search',
          onSubmitted: () {},
          onChanged: (_) {},
          children: const [SizedBox(height: 24)],
        ),
        settle: true,
      );
      await _sendTab(tester);
      expect(queryFocus.hasFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(paletteKeys, 1);
    },
  );

  testWidgets(
    'InlineFindBar and QuickAskScreen Focus wrappers skip traversal and handle keys',
    (tester) async {
      final beforeFocus = FocusNode(debugLabel: 'before_find');
      final findCtrl = TextEditingController(text: 'needle');
      final findFocus = FocusNode(debugLabel: 'find_input');
      addTearDown(() {
        beforeFocus.dispose();
        findCtrl.dispose();
        findFocus.dispose();
      });

      await withShell(tester, (shell) async {
        await pumpFresh(
          tester,
          _withTabTraversal(
            Column(
              children: [
                _focusBtn(beforeFocus, 'Before Find', () {}),
                InlineFindBar(
                  controller: shell.controller,
                  textController: findCtrl,
                  focusNode: findFocus,
                  onClose: () {},
                  onOpenGlobalSearch: () {},
                ),
              ],
            ),
          ),
          settle: true,
        );
        beforeFocus.requestFocus();
        await tester.pump();
        await _sendTab(tester);
        expect(findFocus.hasFocus, isTrue);
        final findWrap = tester.widget<Focus>(
          find
              .descendant(
                of: find.byType(InlineFindBar),
                matching: find.byType(Focus),
              )
              .first,
        );
        expect(findWrap.canRequestFocus, isFalse);
        expect(findWrap.skipTraversal, isTrue);

        var quickAskEscaped = false;
        void onPopoverDismiss() => quickAskEscaped = true;
        AnchoredPopoverRegistry.register(onPopoverDismiss);
        addTearDown(() => AnchoredPopoverRegistry.unregister(onPopoverDismiss));
        await pumpFresh(
          tester,
          QuickAskScreen(controller: shell.controller),
          settle: true,
        );
        final qaWrap = tester.widget<Focus>(
          find
              .descendant(
                of: find
                    .descendant(
                      of: find.byType(QuickAskScreen),
                      matching: find.byType(Actions),
                    )
                    .first,
                matching: find.byType(Focus),
              )
              .first,
        );
        expect(qaWrap.canRequestFocus, isFalse);
        expect(qaWrap.skipTraversal, isTrue);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        expect(quickAskEscaped, isTrue);
      });
    },
  );

  testWidgets(
    'Modal tap-absorber GestureDetectors exclude surface semantics while blocking backdrop dismiss',
    (tester) async {
      final sem = tester.ensureSemantics();
      try {
        Future<void> verifyModal(
          Widget modal,
          bool Function() dismissed,
        ) async {
          await pumpFresh(tester, modal, settle: true);
          final surface = find.byType(FolioSurface).first;
          final absorber = tester.widget<GestureDetector>(
            find
                .ancestor(of: surface, matching: find.byType(GestureDetector))
                .first,
          );
          expect(absorber.excludeFromSemantics, isTrue);
          expect(
            tester
                .getSemantics(surface)
                .getSemanticsData()
                .hasAction(SemanticsAction.tap),
            isFalse,
          );
          await tester.tap(surface);
          await tester.pump();
          expect(dismissed(), isFalse);
        }

        var dialogClosed = false;
        await verifyModal(
          BistreModalDialog(
            title: 'Dialog',
            closeLabel: 'Close',
            reduceMotionOverride: true,
            onClose: () => dialogClosed = true,
            child: const InkText('Body'),
          ),
          () => dialogClosed,
        );

        await withShell(tester, (shell) async {
          var switcherClosed = false;
          await verifyModal(
            TabSwitcherModal(
              controller: shell.controller,
              isWide: true,
              onClose: () => switcherClosed = true,
            ),
            () => switcherClosed,
          );

          var detailsClosed = false;
          await verifyModal(
            TurnDetailsModal(
              node: const EngineNode(
                id: 'n-1',
                threadId: 't-1',
                role: 'user',
                content: 'Hello',
                createdAtMs: 1,
              ),
              controller: shell.controller,
              onClose: () => detailsClosed = true,
            ),
            () => detailsClosed,
          );
        });
      } finally {
        sem.dispose();
      }
    },
  );
}
