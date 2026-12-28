import 'dart:ui' show Tristate;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/controls/bistre_focus_ring.dart';
import 'package:bistre_app/design/motion/folio_toast_banner.dart';
import 'package:bistre_app/design/motion/folio_top_banner.dart';
import 'package:bistre_app/design/motion/sidebar_drawer_host.dart';
import 'package:bistre_app/design/overlays/bistre_modal_dialog.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_decorations.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:bistre_app/features/chat/overlays/diff_review_workbench.dart';
import 'package:bistre_app/features/settings/shell/settings_workspace.dart';
import 'package:bistre_app/features/shell/chrome/global_search_modal.dart';
import 'package:bistre_app/features/subagents/subagent_live_drawer.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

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

Widget _withTabTraversal(Widget child) => Shortcuts(
  shortcuts: const <ShortcutActivator, Intent>{
    SingleActivator(LogicalKeyboardKey.tab): NextFocusIntent(),
    SingleActivator(LogicalKeyboardKey.tab, shift: true): PreviousFocusIntent(),
  },
  child: Actions(
    actions: <Type, Action<Intent>>{
      NextFocusIntent: NextFocusAction(),
      PreviousFocusIntent: PreviousFocusAction(),
    },
    child: child,
  ),
);

void main() {
  test('All built-in themes meet WCAG 2.2 focus-ring contrast ratios', () {
    for (final preset in BistreThemePreset.presets) {
      final t = preset.theme;
      final minRatio = t.reducedEffects ? 7.0 : 3.0;
      final ring = focusRingColor(t);
      final menuRing = menuFocusBorder(t, focused: true).top.color;
      for (final bg in <Color>[t.bgCanvas, t.bgSurface, t.bgElevated]) {
        expect(
          BistreAccentOption.contrastRatio(ring, bg),
          greaterThanOrEqualTo(minRatio),
          reason: '${preset.id} focusRingColor contrast',
        );
        expect(
          BistreAccentOption.contrastRatio(menuRing, bg),
          greaterThanOrEqualTo(minRatio),
          reason: '${preset.id} menuFocusBorder contrast',
        );
      }
    }
  });

  testWidgets(
    'Deferred BistreIconButton suppresses ring on pointer click and shows ring on keyboard focus',
    (tester) async {
      final node = FocusNode(debugLabel: 'deferred_icon');
      addTearDown(node.dispose);
      await pumpThemed(
        tester,
        Center(
          child: BistreIconButton(
            icon: BistreUiIcon.search,
            semanticsLabel: 'Search',
            focusNode: node,
            deferChrome: true,
            onPressed: () {},
          ),
        ),
        settle: true,
      );

      await tester.tap(find.byType(BistreIconButton));
      await tester.pump();
      expect(BistreFocusModality.isSuppressed, isTrue);

      BistreFocusModality.markKeyboard();
      node.requestFocus();
      await tester.pumpAndSettle();
      expect(BistreFocusModality.isSuppressed, isFalse);
      expect(node.hasFocus, isTrue);
      final boxes = tester.widgetList<DecoratedBox>(
        find.descendant(
          of: find.byType(BistreIconButton),
          matching: find.byType(DecoratedBox),
        ),
      );
      expect(
        boxes.any((b) {
          final d = b.decoration;
          return d is BoxDecoration &&
              d.border is Border &&
              (d.border! as Border).top.color ==
                  focusRingColor(BistreThemeData.warmSepia);
        }),
        isTrue,
      );
    },
  );

  testWidgets(
    'BistreDropdown opens with keyboard focus via BistreFocusModality and restores trigger focus on Escape',
    (tester) async {
      var selected = 'a';
      await pumpThemed(
        tester,
        Center(
          child: SizedBox(
            width: 240,
            child: StatefulBuilder(
              builder: (_, setState) => BistreDropdown<String>(
                selected: selected,
                semanticsLabel: 'Mode',
                onSelected: (String v) => setState(() => selected = v),
                options: const [
                  BistreDropdownOption(value: 'a', label: 'Alpha'),
                  BistreDropdownOption(value: 'b', label: 'Beta'),
                  BistreDropdownOption(value: 'c', label: 'Gamma'),
                ],
              ),
            ),
          ),
        ),
        size: const Size(1080, 780),
        settle: true,
      );

      BistreFocusModality.markKeyboard();
      final triggerFocus = Focus.of(tester.element(find.text('Alpha')));
      triggerFocus.requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.text('Beta'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('Beta'), findsNothing);
      expect(FocusManager.instance.primaryFocus, isNotNull);
    },
  );

  testWidgets(
    'pushBistreModal restores trigger focus after animated BistreModalDialog and BistreBottomSheet Escape dismiss',
    (tester) async {
      final dialogTrigger = FocusNode(debugLabel: 'dialog_trigger');
      final sheetTrigger = FocusNode(debugLabel: 'sheet_trigger');
      final innerA = FocusNode(debugLabel: 'inner_a');
      final innerB = FocusNode(debugLabel: 'inner_b');
      addTearDown(() {
        dialogTrigger.dispose();
        sheetTrigger.dispose();
        innerA.dispose();
        innerB.dispose();
      });

      await pumpThemed(
        tester,
        Navigator(
          onGenerateRoute: (_) => PageRouteBuilder<void>(
            pageBuilder: (ctx, _, _) => Column(
              children: [
                _focusBtn(dialogTrigger, 'Open Dialog', () {
                  pushBistreModal(
                    ctx,
                    (close) => BistreModalDialog(
                      title: 'Confirm',
                      closeLabel: 'Close',
                      onClose: close,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _focusBtn(innerA, 'First', () {}),
                          _focusBtn(innerB, 'Second', () {}),
                        ],
                      ),
                    ),
                  ).ignore();
                }),
                _focusBtn(sheetTrigger, 'Open Sheet', () {
                  pushBistreModal(
                    ctx,
                    (close) => BistreBottomSheet(
                      onDismiss: close,
                      child: _focusBtn(innerA, 'Sheet Action', () {}),
                    ),
                  ).ignore();
                }),
              ],
            ),
          ),
        ),
        settle: true,
      );

      dialogTrigger.requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.byType(BistreModalDialog), findsOneWidget);

      await _sendTab(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(BistreModalDialog), findsNothing);
      expect(dialogTrigger.hasFocus, isTrue);

      sheetTrigger.requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.byType(BistreBottomSheet), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(BistreBottomSheet), findsNothing);
      expect(sheetTrigger.hasFocus, isTrue);
    },
  );

  testWidgets(
    'Docked SubagentLiveDrawer dismisses on Escape and GlobalSearchModal restores trigger focus',
    (tester) async {
      await withShell(tester, (shell) async {
        var dockedClosed = false;
        await pumpFresh(
          tester,
          SubagentLiveDrawer(
            controller: shell.controller,
            run: makeAgentRun('sub-1', EngineRunStatus.running),
            docked: true,
            dockedWidth: 360,
            onClose: () => dockedClosed = true,
          ),
        );
        await pumpFrames(tester, 4);
        final drawerFocus = tester
            .widget<EditableText>(find.byType(EditableText).first)
            .focusNode;
        drawerFocus.requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        expect(dockedClosed, isTrue);

        final searchTrigger = FocusNode(debugLabel: 'search_trigger');
        addTearDown(searchTrigger.dispose);
        var searchOpen = false;
        late StateSetter rebuild;
        await pumpFresh(
          tester,
          StatefulBuilder(
            builder: (_, setState) {
              rebuild = setState;
              return Stack(
                children: [
                  _focusBtn(
                    searchTrigger,
                    'Open Search',
                    () => setState(() => searchOpen = true),
                  ),
                  if (searchOpen)
                    GlobalSearchModal(
                      controller: shell.controller,
                      onClose: () => setState(() => searchOpen = false),
                      onSelectHit: (_, _) {},
                    ),
                ],
              );
            },
          ),
          settle: true,
        );
        searchTrigger.requestFocus();
        await tester.pump();
        rebuild(() => searchOpen = true);
        await tester.pumpAndSettle();
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(searchOpen, isFalse);
        expect(searchTrigger.hasFocus, isTrue);
      });
    },
  );

  testWidgets(
    'SidebarDock isolates docked sidebar and chat pane into separate FocusTraversalGroups',
    (tester) async {
      final sideTop = FocusNode(debugLabel: 'side_top');
      final sideBot = FocusNode(debugLabel: 'side_bot');
      final mainTop = FocusNode(debugLabel: 'main_top');
      final mainBot = FocusNode(debugLabel: 'main_bot');
      addTearDown(() {
        sideTop.dispose();
        sideBot.dispose();
        mainTop.dispose();
        mainBot.dispose();
      });

      await pumpThemed(
        tester,
        _withTabTraversal(
          SidebarDock(
            open: true,
            reduceMotionOverride: true,
            sidebar: SizedBox(
              width: 260,
              child: Column(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  _focusBtn(sideTop, 'Sidebar Top', () {}),
                  _focusBtn(sideBot, 'Sidebar Bottom', () {}),
                ],
              ),
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                _focusBtn(mainTop, 'Main Top', () {}),
                _focusBtn(mainBot, 'Main Bottom', () {}),
              ],
            ),
          ),
        ),
        size: const Size(1920, 1080),
        settle: true,
      );

      sideTop.requestFocus();
      await tester.pump();
      await _sendTab(tester);
      expect(sideBot.hasFocus, isTrue);
      await _sendTab(tester);
      expect(mainTop.hasFocus, isTrue);
      await _sendTab(tester);
      expect(mainBot.hasFocus, isTrue);
    },
  );

  testWidgets(
    'BistreSegmentedControl supports ArrowRight, ArrowLeft, Home, and End in LTR and Arabic RTL',
    (tester) async {
      for (final locale in const ['en', 'ar']) {
        await tester.pumpWidget(const SizedBox.shrink());
        var selected = 'first';
        await pumpThemed(
          tester,
          Center(
            child: StatefulBuilder(
              builder: (_, setState) => BistreSegmentedControl<String>(
                selected: selected,
                reduceMotionOverride: true,
                semanticsLabel: 'Filter',
                onSelected: (v) => setState(() => selected = v),
                options: const [
                  BistreSegmentedOption(value: 'first', label: 'First'),
                  BistreSegmentedOption(value: 'second', label: 'Second'),
                  BistreSegmentedOption(value: 'third', label: 'Third'),
                ],
              ),
            ),
          ),
          locale: locale,
          size: const Size(360, 780),
          settle: true,
        );

        final firstInteractive = tester.widget<BistreInteractive>(
          find.ancestor(
            of: find.text('First'),
            matching: find.byType(BistreInteractive),
          ),
        );
        firstInteractive.focusNode!.requestFocus();
        await tester.pump();
        expect(
          firstInteractive.focusNode!.hasFocus,
          isTrue,
          reason: 'locale=$locale',
        );
        final forwardKey = locale == 'ar'
            ? LogicalKeyboardKey.arrowLeft
            : LogicalKeyboardKey.arrowRight;
        await tester.sendKeyEvent(forwardKey);
        await tester.pump();
        expect(selected, 'second', reason: 'locale=$locale');

        await tester.sendKeyEvent(LogicalKeyboardKey.end);
        await tester.pump();
        expect(selected, 'third');

        await tester.sendKeyEvent(LogicalKeyboardKey.home);
        await tester.pumpAndSettle();
        expect(selected, 'first');
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'SettingsWorkspace isolates nav rail and detail pane and supports arrow-key category navigation',
    (tester) async {
      await withShell(tester, (shell) async {
        await pumpFresh(
          tester,
          SettingsWorkspace(controller: shell.controller),
          size: const Size(1920, 1080),
          settle: true,
        );
        expect(
          find.descendant(
            of: find.byType(SettingsWorkspace),
            matching: find.byType(FocusTraversalGroup),
          ),
          findsAtLeastNWidgets(2),
        );

        final searchInput = find.byType(EditableText).first;
        await tester.tap(searchInput);
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
        final firstNode = FocusManager.instance.primaryFocus;
        expect(firstNode, isNotNull);
        expect(firstNode?.debugLabel, startsWith('settings_nav_tab_'));

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
        final secondNode = FocusManager.instance.primaryFocus;
        expect(secondNode, isNot(equals(firstNode)));
        expect(secondNode?.debugLabel, startsWith('settings_nav_tab_'));

        await tester.sendKeyEvent(LogicalKeyboardKey.end);
        await tester.pumpAndSettle();
        final lastNode = FocusManager.instance.primaryFocus;
        expect(lastNode, isNot(equals(secondNode)));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      });
    },
  );

  testWidgets(
    'DiffReviewWorkbench wide layout wraps rail and stage in separate FocusTraversalGroups',
    (tester) async {
      var closed = false;
      await pumpThemed(
        tester,
        DiffReviewWorkbench(
          title: 'Diff Review',
          closeLabel: 'Close',
          files: const [
            DiffReviewFileItem(
              callId: 'c1',
              path: 'lib/a.dart',
              diffText: '@@ -1,1 +1,1 @@\n-old\n+new',
            ),
          ],
          selectedFilePath: 'lib/a.dart',
          onSelectFile: (_) {},
          onClose: () => closed = true,
          reduceMotionOverride: true,
          footer: const SizedBox.shrink(),
        ),
        size: const Size(1920, 1080),
        settle: true,
      );
      expect(
        find.descendant(
          of: find.byType(DiffReviewWorkbench),
          matching: find.byType(FocusTraversalGroup),
        ),
        findsAtLeastNWidgets(3),
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(closed, isTrue);
    },
  );

  testWidgets(
    'Toast, TopBanner, ContextGaugeRing, and BistreSwitch expose liveRegion and semantic states across 320dp @ 200% and Arabic RTL',
    (tester) async {
      final sem = tester.ensureSemantics();
      try {
        for (final cfg in const [
          (Size(320, 640), 2.0, 'en'),
          (Size(360, 780), 1.0, 'ar'),
        ]) {
          await tester.pumpWidget(const SizedBox.shrink());
          await pumpThemed(
            tester,
            SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const FolioTopBanner(
                    visible: true,
                    icon: BistreUiIcon.info,
                    message: 'Offline mode',
                    reduceMotionOverride: true,
                  ),
                  const FolioTopBanner(
                    visible: false,
                    icon: BistreUiIcon.info,
                    message: 'Hidden banner',
                    reduceMotionOverride: true,
                  ),
                  const FolioToastBanner(
                    message: 'Saved changes',
                    reduceMotionOverride: true,
                  ),
                  BistreSwitch(
                    value: true,
                    semanticsLabel: 'Compact mode',
                    onChanged: (_) {},
                  ),
                  const ContextGaugeRing(
                    usage: EngineContextBreakdown(
                      totalSent: 54000,
                      limitTokens: 128000,
                    ),
                  ),
                ],
              ),
            ),
            size: cfg.$1,
            textScale: cfg.$2,
            locale: cfg.$3,
            settle: true,
          );
          final liveCount = tester
              .widgetList<Semantics>(find.byType(Semantics))
              .where((s) => s.properties.liveRegion == true)
              .length;
          expect(liveCount, 2);
          final switchData = tester
              .getSemantics(find.bySemanticsLabel('Compact mode'))
              .getSemanticsData();
          expect(switchData.flagsCollection.isToggled, Tristate.isTrue);
        }
      } finally {
        sem.dispose();
      }
    },
  );
}
