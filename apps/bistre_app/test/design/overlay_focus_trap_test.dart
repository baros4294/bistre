import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/motion/sidebar_drawer_host.dart';
import 'package:bistre_app/design/overlays/context_menu.dart';
import 'package:bistre_app/design/overlays/popover_placement.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_decorations.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/markdown/markdown_cards.dart';
import 'package:bistre_app/features/chat/overlays/message_nav_rail.dart';
import 'package:bistre_app/features/shell/chrome/chat_tab_strip.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/design_fixtures.dart';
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

Future<void> _sendShiftF10(WidgetTester tester) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
  await tester.sendKeyEvent(LogicalKeyboardKey.f10);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
  await tester.pumpAndSettle();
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

      // Open via Shift+F10, trap Tab/Shift+Tab, dismiss via Escape.
      triggerFocus.requestFocus();
      await tester.pump();
      await _sendShiftF10(tester);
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

      // Open via ContextMenu key, select action without focus change -> restores to trigger.
      await tester.sendKeyEvent(LogicalKeyboardKey.contextMenu);
      await tester.pumpAndSettle();
      expect(find.text('Copy'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(copyCount, 1);
      expect(triggerFocus.hasFocus, isTrue);

      // Open again and select action that intentionally moves focus -> keeps new focus.
      await tester.sendKeyEvent(LogicalKeyboardKey.contextMenu);
      await tester.pumpAndSettle();
      await _sendTab(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(targetFocus.hasFocus, isTrue);
    },
  );

  testWidgets(
    'ChatTabStrip opens ContextMenuRegion via keyboard, executes Close other tabs, and moves focus to adjacent tab on close',
    (tester) async {
      await withShell(tester, (shell) async {
        final ctrl = shell.controller;
        await ctrl.createNewFolio(title: 'Tab Beta');
        await ctrl.createNewFolio(title: 'Tab Gamma');
        await tester.pumpAndSettle();
        expect(ctrl.openTabs.length, 3);

        // Focus middle tab ("Tab Beta") and close it via Close tab -> focus moves to adjacent live tab.
        final tabStrip = find.byType(ChatTabStrip);
        final betaDetector = find
            .ancestor(
              of: find.descendant(
                of: tabStrip,
                matching: find.text('Tab Beta'),
              ),
              matching: find.byType(FocusableActionDetector),
            )
            .first;
        final betaNode = tester
            .widget<FocusableActionDetector>(betaDetector)
            .focusNode!;
        betaNode.requestFocus();
        await tester.pump();
        expect(betaNode.hasFocus, isTrue);

        await _sendShiftF10(tester);
        expect(find.text(shell.t(L10nKey.shellCloseTab)), findsOneWidget);
        expect(
          find.text(shell.t(L10nKey.shellTabsCloseOthers)),
          findsOneWidget,
        );

        // First entry is "Close tab": pressing Enter closes Tab Beta and moves focus to Tab Gamma.
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        expect(ctrl.openTabs.length, 2);

        final gammaDetector = find
            .ancestor(
              of: find.descendant(
                of: tabStrip,
                matching: find.text('Tab Gamma'),
              ),
              matching: find.byType(FocusableActionDetector),
            )
            .first;
        final gammaNode = tester
            .widget<FocusableActionDetector>(gammaDetector)
            .focusNode!;
        expect(gammaNode.hasFocus, isTrue);

        // Open menu on focused Tab Gamma via ContextMenu key and trigger "Close other tabs".
        await tester.sendKeyEvent(LogicalKeyboardKey.contextMenu);
        await tester.pumpAndSettle();
        await _sendTab(tester);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        expect(ctrl.openTabs.length, 1);
        expect(ctrl.openTabs.single.title, 'Tab Gamma');
        expect(ctrl.activeThread?.title, 'Tab Gamma');
        expect(find.byType(ChatTabStrip), findsOneWidget);
      });
    },
  );

  testWidgets(
    'hidden MessageNavRail excludes offscreen controls from Tab traversal',
    (tester) async {
      final beforeFocus = FocusNode(debugLabel: 'before_rail');
      final afterFocus = FocusNode(debugLabel: 'after_rail');
      addTearDown(() {
        beforeFocus.dispose();
        afterFocus.dispose();
      });

      final nodes = <EngineNode>[
        const EngineNode(
          id: 'n-0',
          threadId: 't-1',
          role: 'user',
          content: 'First',
          createdAtMs: 1,
        ),
        const EngineNode(
          id: 'n-1',
          threadId: 't-1',
          role: 'assistant',
          content: 'Second',
          createdAtMs: 2,
        ),
      ];

      await pumpThemed(
        tester,
        _withTabTraversal(
          Column(
            children: [
              _focusBtn(beforeFocus, 'Before Rail', () {}),
              MessageNavRail(
                nodes: nodes,
                visible: false,
                reduceMotionOverride: true,
                onJumpTop: () {},
                onJumpPrev: () {},
                onJumpNext: () {},
                onJumpLatest: () {},
                onJumpToIndex: (_) {},
              ),
              _focusBtn(afterFocus, 'After Rail', () {}),
            ],
          ),
        ),
        size: const Size(800, 600),
        settle: true,
      );

      final railExcludeFocus = tester.widget<ExcludeFocus>(
        find
            .descendant(
              of: find.byType(MessageNavRail),
              matching: find.byType(ExcludeFocus),
            )
            .first,
      );
      expect(railExcludeFocus.excluding, isTrue);

      beforeFocus.requestFocus();
      await tester.pump();
      expect(beforeFocus.hasFocus, isTrue);

      await _sendTab(tester);
      expect(afterFocus.hasFocus, isTrue);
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
    'BistreSlider paints unclipped keyboard-only dual-color focus ring in LTR and RTL',
    (tester) async {
      for (final preset in BistreThemePreset.presets) {
        final t = preset.theme;
        expect(
          contrastOf(dualFocusHaloColor(t), t.accentBrass),
          greaterThanOrEqualTo(3.0),
        );
        for (final bg in [t.bgCanvas, t.bgSurface, t.bgElevated]) {
          expect(contrastOf(t.borderControl, bg), greaterThanOrEqualTo(3.0));
        }
      }
      final theme = BistreThemeData.resolve(isDark: true);
      final sliderPaint = find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is BistreSliderPainter,
      );
      BistreSliderPainter painterOf() =>
          tester.widget<CustomPaint>(sliderPaint).painter!
              as BistreSliderPainter;
      for (final (locale, val) in const [
        ('en', 0.0),
        ('en', 100.0),
        ('ar', 0.0),
        ('ar', 100.0),
      ]) {
        await tester.pumpWidget(const SizedBox.shrink());
        await pumpThemed(
          tester,
          _withTabTraversal(
            FocusScope(
              autofocus: true,
              child: SizedBox(
                width: 220,
                child: BistreSlider(
                  value: val,
                  min: 0,
                  max: 100,
                  semanticsLabel: 'Limit',
                  onChanged: (_) {},
                ),
              ),
            ),
          ),
          theme: theme,
          locale: locale,
          settle: true,
        );
        expect(painterOf().focusHaloColor, isNull);
        await _sendTab(tester);
        await tester.pumpAndSettle();
        final p = painterOf();
        expect(p.focusHaloColor, dualFocusHaloColor(theme));
        expect(p.fillColor, theme.accentBrass);
        final outerR =
            8.0 * p.thumbScale + kDualFocusInnerWidth + kDualFocusOuterWidth;
        final cx = p.thumbCenterXForWidth(220);
        expect(cx - outerR, greaterThanOrEqualTo(0.0));
        expect(cx + outerR, lessThanOrEqualTo(220.0));
        expect(15.0 - outerR, greaterThanOrEqualTo(0.0));
        expect(15.0 + outerR, lessThanOrEqualTo(30.0));
      }

      await pumpThemed(
        tester,
        const Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(width: 200, child: FolioProgressBar(progress: 0.4)),
            TaskCheckbox(checked: false),
          ],
        ),
        theme: theme,
        withOverlay: false,
        settle: true,
      );
      Color borderOf(Type t) {
        final f = find.descendant(
          of: find.byType(t),
          matching: find.byType(DecoratedBox),
        );
        final dec = tester.widget<DecoratedBox>(f.first).decoration;
        return ((dec as BoxDecoration).border! as Border).top.color;
      }

      expect(borderOf(FolioProgressBar), theme.borderControl);
      expect(borderOf(TaskCheckbox), theme.borderControl);
    },
  );
}
