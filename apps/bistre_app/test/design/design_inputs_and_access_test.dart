import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/overlays/hover_hint.dart';
import 'package:bistre_app/design/overlays/popover_placement.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_phone_controls.dart';
import 'package:bistre_app/features/chat/composer/thinking_control.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_rows.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/design_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

void main() {
  group('QuillInput editing, selection, placeholder, and rebuilds', () {
    testWidgets(
      'right-click Paste, Ctrl+V, Enter submit, and screen-reader name work',
      (tester) async {
        final l10n = loadShellCatalogs();
        mockPasteableClipboard(tester, 'from clipboard');
        final ctrl = TextEditingController(text: 'hello');
        final focus = FocusNode();
        addTearDown(ctrl.dispose);
        addTearDown(focus.dispose);

        await pumpQuill(tester, ctrl, focus, 'Message', appL10n: l10n);
        await tester.tap(find.byType(EditableText));
        await tester.pump();
        await secondaryClickCenter(tester, find.byType(EditableText));
        expect(find.text(l10n.t(L10nKey.shellSelectionPaste)), findsOneWidget);

        mockPasteableClipboard(tester, 'pasted');
        ctrl.clear();
        await pumpQuill(tester, ctrl, focus, 'Message', appL10n: l10n);
        await tester.tap(find.byType(QuillInput));
        await tester.pump();
        expect(focus.hasFocus, isTrue);
        await sendCtrlKey(tester, LogicalKeyboardKey.keyV);
        expect(ctrl.text, 'pasted');

        var submitted = 0;
        ctrl.clear();
        await pumpQuill(
          tester,
          ctrl,
          focus,
          'Title',
          appL10n: l10n,
          maxLines: 1,
          submitOnEnter: false,
          onSubmitted: () => submitted++,
        );
        await tester.tap(find.byType(QuillInput));
        await tester.pump();
        await tester.enterText(find.byType(EditableText), 'Trip notes');
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pump();
        expect((submitted, ctrl.text), (1, 'Trip notes'));

        final semantics = tester.ensureSemantics();
        ctrl.clear();
        await pumpQuill(tester, ctrl, focus, 'Search chats', appL10n: l10n);
        final field = tester.getSemantics(find.byType(EditableText));
        expect(
          (field.label, field.getSemanticsData().flagsCollection.isTextField),
          ('Search chats', true),
        );
        semantics.dispose();
      },
    );

    testWidgets(
      'double-click selects word, wraps multi-line placeholder, hides on first char, and skips rebuilds',
      (tester) async {
        final ctrl = TextEditingController(text: 'Hello world');
        final focus = FocusNode();
        addTearDown(ctrl.dispose);
        addTearDown(focus.dispose);
        await pumpQuill(tester, ctrl, focus, 'Type', settle: true);
        final rect = tester.getRect(find.byType(EditableText));
        await doubleClickAt(tester, Offset(rect.left + 16, rect.center.dy));
        expect(
          (ctrl.selection.isCollapsed, ctrl.selection.textInside(ctrl.text)),
          (false, 'Hello'),
        );

        ctrl.clear();
        await pumpQuill(
          tester,
          ctrl,
          focus,
          'A longer placeholder that wraps cleanly',
          width: 240,
          maxLines: 3,
        );
        expect(
          tester
              .widget<Text>(
                find.text('A longer placeholder that wraps cleanly'),
              )
              .maxLines,
          3,
        );

        await pumpQuill(
          tester,
          ctrl,
          focus,
          'Project name',
          width: null,
          maxLines: 1,
        );
        expect(find.text('Project name'), findsOneWidget);
        await tester.enterText(find.byType(EditableText), 'a');
        await tester.pump();
        expect(find.text('Project name'), findsNothing);
        await tester.enterText(find.byType(EditableText), '');
        await tester.pump();
        expect(find.text('Project name'), findsOneWidget);

        ctrl.text = 'hi';
        await tester.pump();
        var rebuilds = 0;
        final prev = debugOnRebuildDirtyWidget;
        debugOnRebuildDirtyWidget = (e, _) {
          if (e.widget is QuillInput) rebuilds++;
        };
        addTearDown(() => debugOnRebuildDirtyWidget = prev);
        for (final v in const ['hello world', 'hello world!']) {
          ctrl.text = v;
          await tester.pump();
        }
        expect(rebuilds, 0);
      },
    );
  });

  group('BistreDropdown, InkChip, and HoverHint interactions', () {
    testWidgets(
      'BistreDropdown opens above with preferAbove and supports keyboard, RTL, and 200% text',
      (tester) async {
        var selected = 'a';
        await pumpPreferAboveDropdown(
          tester,
          selected: selected,
          onSelected: (v) => selected = v,
        );
        final trigger = find.byType(BistreDropdown<String>);
        final triggerTop = tester.getTopLeft(trigger).dy;
        await tester.tap(trigger);
        await tester.pumpAndSettle();
        final menu = find.byKey(const ValueKey<String>('bistre_dropdown_menu'));
        expect(menu, findsOneWidget);
        expect(tester.getBottomLeft(menu).dy, lessThanOrEqualTo(triggerTop));

        for (final (locale, scale) in const [
          ('en', 1.0),
          ('ar', 1.0),
          ('en', 2.0),
        ]) {
          await withShell(
            tester,
            layout: ShellLayout.phone,
            locale: locale,
            scale: scale,
            (shell) async {
              shell.controller.openSettings();
              await tester.pumpAndSettle();
              await tester.tap(
                find.text(shell.t(L10nKey.settingsTabProviders)).first,
              );
              await tester.pumpAndSettle();
              final dd = find.byKey(
                const ValueKey<String>('history_limit_dropdown'),
              );
              await scrollSettingsTo(tester, dd);
              await tester.tap(dd);
              await tester.pumpAndSettle();
              await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
              await tester.pump();
              await tester.sendKeyEvent(LogicalKeyboardKey.enter);
              await tester.pumpAndSettle();
              expect(shell.controller.historyMessageLimit, 10);
              expect(tester.takeException(), isNull);
            },
          );
        }
      },
    );

    testWidgets(
      'InkChip cross-fades fill on selection and HoverHint tracks desktop rest and shift',
      (tester) async {
        final theme = BistreThemeData.resolve(isDark: false);
        await pumpThemed(
          tester,
          Center(
            child: InkChip(label: 'High', selected: false, onSelected: () {}),
          ),
          theme: theme,
          withOverlay: false,
        );
        expect(easeDecorationColor(tester), theme.bgSurface);
        await pumpThemed(
          tester,
          Center(
            child: InkChip(label: 'High', selected: true, onSelected: () {}),
          ),
          theme: theme,
          withOverlay: false,
        );
        await tester.pump(const Duration(milliseconds: 60));
        expect(easeDecorationColor(tester), isNot(theme.bgSurface));
        expect(easeDecorationColor(tester), isNot(theme.bgElevated));
        await tester.pumpAndSettle();
        expect(easeDecorationColor(tester), theme.bgElevated);

        HoverHint.resetOverlaySuppression();
        addTearDown(HoverHint.resetOverlaySuppression);
        await pumpFresh(
          tester,
          Center(
            child: BistreIconButton(
              icon: BistreUiIcon.search,
              semanticsLabel: 'Search chats',
              onPressed: () {},
            ),
          ),
        );
        final mouse = await createMouseAtOrigin(tester);
        await mouse.moveTo(tester.getCenter(find.byType(BistreIconButton)));
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.text('Search chats'), findsNothing);
        await tester.pump(const Duration(milliseconds: 400));
        await tester.pumpAndSettle();
        expect(find.text('Search chats'), findsOneWidget);
        await mouse.moveTo(Offset.zero);
        await tester.pumpAndSettle();
        expect(find.text('Search chats'), findsNothing);

        final shift = await pumpShiftableHoverHint(tester, 'New chat');
        await mouse.moveTo(const Offset(120, 120));
        await tester.pump(const Duration(milliseconds: 600));
        expect(find.text('New chat'), findsOneWidget);
        shift();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('New chat'), findsNothing);
      },
    );

    testWidgets(
      'HoverHint persists touch long-press until outside tap and respects popover dismissal suppression',
      (tester) async {
        HoverHint.resetOverlaySuppression();
        addTearDown(HoverHint.resetOverlaySuppression);
        var tapped = false;
        await pumpFresh(
          tester,
          Center(
            child: ComposerCircleAction(
              icon: BistreUiIcon.send,
              primary: true,
              semanticsLabel: 'Send message',
              onPressed: () => tapped = true,
            ),
          ),
          size: const Size(390, 844),
        );
        final touch = await tester.startGesture(
          tester.getCenter(find.byType(ComposerCircleAction)),
        );
        await tester.pump(const Duration(milliseconds: 600));
        expect(find.text('Send message'), findsOneWidget);
        await touch.up();
        await tester.pump();
        expect(tapped, isFalse);
        await tester.pump(const Duration(milliseconds: 1900));
        expect(find.text('Send message'), findsOneWidget);
        await tester.tapAt(const Offset(16, 16));
        await tester.pump();
        expect(find.text('Send message'), findsNothing);

        final mouse = await createMouseAtOrigin(tester);
        final l10n = await pumpFresh(
          tester,
          Center(
            child: ThinkingControl(value: 'xhigh', onChanged: (_) {}),
          ),
          size: const Size(1280, 760),
          settle: true,
        );
        final center = tester.getCenter(find.byType(ThinkingControl));
        await mouse.moveTo(center);
        await tester.tapAt(center);
        await tester.pumpAndSettle();
        expect(find.byType(BistreSlider), findsOneWidget);
        await tester.tapAt(const Offset(20, 20));
        await tester.pumpAndSettle();
        expect(find.byType(BistreSlider), findsNothing);
        await mouse.moveTo(center);
        await tester.pump(const Duration(milliseconds: 650));
        expect(find.text(l10n.t(L10nKey.chatThinkingHint)), findsNothing);
        await mouse.moveTo(center + const Offset(10, 0));
        await tester.pump(const Duration(milliseconds: 650));
        expect(find.text(l10n.t(L10nKey.chatThinkingHint)), findsOneWidget);
      },
    );

    testWidgets(
      'HoverHint reveals on Tab focus, dismisses on Escape before outer handlers, and bridges pointer onto tooltip',
      (tester) async {
        HoverHint.resetOverlaySuppression();
        addTearDown(HoverHint.resetOverlaySuppression);
        final btnFocus = FocusNode(debugLabel: 'hint_btn');
        addTearDown(btnFocus.dispose);
        var outerEscapeCount = 0;

        await pumpFresh(
          tester,
          Shortcuts(
            shortcuts: WidgetsApp.defaultShortcuts,
            child: Actions(
              actions: WidgetsApp.defaultActions,
              child: FocusScope(
                autofocus: true,
                child: CallbackShortcuts(
                  bindings: <ShortcutActivator, VoidCallback>{
                    const SingleActivator(LogicalKeyboardKey.escape): () =>
                        outerEscapeCount++,
                  },
                  child: Center(
                    child: HoverHint(
                      message: 'Inspect action',
                      child: BistreInteractive(
                        focusNode: btnFocus,
                        semanticsLabel: 'Inspect action',
                        onTap: () {},
                        builder: (_, _, _) =>
                            const SizedBox(width: 40, height: 40),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          size: const Size(800, 600),
          settle: true,
        );

        await tester.tap(find.byType(BistreInteractive));
        await tester.pump(const Duration(milliseconds: 600));
        expect(find.text('Inspect action'), findsNothing);

        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        expect(btnFocus.hasFocus, isTrue);
        await tester.pump(const Duration(milliseconds: 550));
        expect(find.text('Inspect action'), findsOneWidget);

        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        expect(find.text('Inspect action'), findsNothing);
        expect(btnFocus.hasFocus, isTrue);
        expect(outerEscapeCount, 0);

        btnFocus.unfocus();
        await tester.pump();
        final mouse = await createMouseAtOrigin(tester);
        await mouse.moveTo(tester.getCenter(find.byType(BistreInteractive)));
        await tester.pump(const Duration(milliseconds: 550));
        await tester.pumpAndSettle();
        expect(find.text('Inspect action'), findsOneWidget);

        await mouse.moveTo(tester.getCenter(find.text('Inspect action')));
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('Inspect action'), findsOneWidget);

        await mouse.moveTo(Offset.zero);
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.text('Inspect action'), findsNothing);
      },
    );
  });

  group('Touch targets, menus, and keyboard accessibility', () {
    testWidgets(
      'hidden reply actions ignore taps until tapped, open chat shows touch actions, and waiting attachment opens via Enter',
      (tester) async {
        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        final t = await seedConversation(
          gw,
          title: 'Long chat',
          messages: 6,
          updatedAtMs: 2000,
          body: (i) => '${i.isEven ? 'Question' : 'Answer'} ${i ~/ 2}',
        );
        await withShell(tester, gw: gw, layout: ShellLayout.phone, (
          phone,
        ) async {
          await phone.controller.selectThread(t.id);
          await tester.pumpAndSettle();
          final regen = iconButtonByLabel(
            phone.t(L10nKey.chatActionRegenerate),
          );
          await tester.ensureVisible(regen.at(1));
          await tester.pumpAndSettle();
          await tester.tap(regen.at(1), warnIfMissed: false);
          await tester.pumpAndSettle();
          expect(gw.callsTo('regenerateReply'), isEmpty);
          await tester.tap(find.text('Answer 0'));
          await tester.pumpAndSettle();
          await tester.tap(regen.at(1));
          await tester.pumpAndSettle();
          expect(gw.callsTo('regenerateReply'), hasLength(1));
        });

        final gw2 = RecordingStubGateway(seedConnectedOpenAi: true);
        final chat = gw2.seedThread(title: 'Trip notes', updatedAtMs: 2000);
        gw2.seedThread(title: 'Other', updatedAtMs: 1000);
        await withShell(tester, gw: gw2, (desk) async {
          await desk.controller.selectThread(chat.id);
          await tester.pumpAndSettle();
          final selectedRow = find.ancestor(
            of: find.text('Trip notes'),
            matching: find.byType(ThreadListTile),
          );
          expect(
            find.descendant(
              of: selectedRow,
              matching: iconButtonByLabel(desk.t(L10nKey.threadRename)),
            ),
            findsOneWidget,
          );
          expect(
            find.descendant(
              of: selectedRow,
              matching: iconButtonByLabel(desk.t(L10nKey.threadDelete)),
            ),
            findsOneWidget,
          );
          expect(
            tester
                .widget<RestAccessibleActions>(
                  find.descendant(
                    of: selectedRow,
                    matching: find.byType(RestAccessibleActions),
                  ),
                )
                .visible,
            isTrue,
          );

          desk.controller.addAttachment(
            const ComposerAttachment(
              id: 'a1',
              name: 'notes.txt',
              mimeType: 'text/plain',
              path: '/tmp/notes.txt',
              sizeBytes: 120,
            ),
          );
          await tester.pumpAndSettle();
          final chip = find.byWidgetPredicate(
            (w) => w is PressableArea && w.label == 'notes.txt',
          );
          expect(chip, findsOneWidget);
          Focus.of(
            tester.element(
              find.descendant(of: chip, matching: find.byType(Row)),
            ),
          ).requestFocus();
          await tester.pump();
          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
          await tester.pumpAndSettle();
          expect(desk.controller.previewingAttachment?.id, 'a1');
        });
      },
    );

    testWidgets(
      'small icon buttons expand to 40 px target without stealing neighbours, and context menu stays on screen',
      (tester) async {
        var tinyTaps = 0;
        await pumpThemed(
          tester,
          Center(
            child: BistreIconButton(
              key: const Key('tiny'),
              icon: BistreUiIcon.copy,
              dimension: 24,
              semanticsLabel: 'copy',
              onPressed: () => tinyTaps++,
            ),
          ),
          withOverlay: false,
        );
        final tinyRect = tester.getRect(find.byKey(const Key('tiny')));
        expect(tinyRect.width, 24);
        await tester.tapAt(tinyRect.centerRight + const Offset(7, 0));
        expect(tinyTaps, 1);
        await tester.tapAt(tinyRect.centerRight + const Offset(12, 0));
        expect(tinyTaps, 1);

        final taps = <String>[];
        await pumpAdjacentTinyButtons(tester, taps.add);
        final first = tester.getRect(find.byKey(const ValueKey('first')));
        final second = tester.getRect(find.byKey(const ValueKey('second')));
        await tester.tapAt(first.centerRight - const Offset(2, 0));
        await tester.pump(const Duration(seconds: 1));
        await tester.tapAt(second.centerLeft - const Offset(2, 0));
        await tester.pump(const Duration(seconds: 1));
        await tester.tapAt(first.centerRight + const Offset(2, 0));
        await tester.pump(const Duration(seconds: 1));
        expect(taps, const ['first', 'second', 'first']);

        await pumpBottomRightContextMenu(tester);
        await tester.tapAt(
          const Offset(385, 595),
          buttons: kSecondaryMouseButton,
        );
        await tester.pumpAndSettle();
        final window = Offset.zero & const Size(390, 600);
        for (final label in const ['Pin', 'Rename', 'Delete']) {
          final text = tester.getRect(find.widgetWithText(InkText, label));
          expect(window.contains(text.topLeft), isTrue, reason: label);
          expect(window.contains(text.bottomRight), isTrue, reason: label);
        }
        final row = find.ancestor(
          of: find.text('Pin'),
          matching: find.byType(FocusableActionDetector),
        );
        expect(
          tester.getSize(row.first).height,
          greaterThanOrEqualTo(minTapTarget),
        );
      },
    );

    testWidgets(
      'BistreAnchoredPopover traps Tab focus, mounts BlockSemantics and dismiss scrim, dismisses via registry, and restores focus',
      (tester) async {
        final overlayCtrl = FolioOverlayController();
        final link = LayerLink();
        final triggerFocus = FocusNode(debugLabel: 'trigger');
        final firstFocus = FocusNode(debugLabel: 'first');
        final secondFocus = FocusNode(debugLabel: 'second');
        addTearDown(() {
          triggerFocus.dispose();
          firstFocus.dispose();
          secondFocus.dispose();
        });
        late BuildContext anchorCtx;
        final l10n = await pumpThemed(
          tester,
          Center(
            child: FolioOverlay(
              controller: overlayCtrl,
              overlayBuilder: (_) => BistreAnchoredPopover(
                anchorContext: anchorCtx,
                link: link,
                onDismiss: overlayCtrl.hide,
                preferredWidth: 220,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    BistreInteractive(
                      focusNode: firstFocus,
                      semanticsLabel: 'First item',
                      onTap: () {},
                      builder: (_, _, _) => const InkText('First item'),
                    ),
                    BistreInteractive(
                      focusNode: secondFocus,
                      semanticsLabel: 'Second item',
                      onTap: () {},
                      builder: (_, _, _) => const InkText('Second item'),
                    ),
                  ],
                ),
              ),
              child: Builder(
                builder: (ctx) {
                  anchorCtx = ctx;
                  return CompositedTransformTarget(
                    link: link,
                    child: BistreInteractive(
                      focusNode: triggerFocus,
                      semanticsLabel: 'Open popover',
                      onTap: overlayCtrl.show,
                      builder: (_, _, _) => const InkText('Open popover'),
                    ),
                  );
                },
              ),
            ),
          ),
          size: const Size(800, 600),
          settle: true,
        );
        triggerFocus.requestFocus();
        await tester.pump();
        expect(triggerFocus.hasFocus, isTrue);

        overlayCtrl.show();
        await tester.pumpAndSettle();
        expect(find.byType(BlockSemantics), findsOneWidget);
        expect(
          find.bySemanticsLabel(l10n.t(L10nKey.shellDismiss)),
          findsOneWidget,
        );
        expect(triggerFocus.hasFocus, isFalse);

        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        expect(firstFocus.hasFocus, isTrue);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        expect(secondFocus.hasFocus, isTrue);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        expect(firstFocus.hasFocus, isTrue);

        expect(AnchoredPopoverRegistry.dismissTop(), isTrue);
        await tester.pumpAndSettle();
        expect(find.byType(BistreAnchoredPopover), findsNothing);
        expect(triggerFocus.hasFocus, isTrue);
      },
    );

    testWidgets(
      'BistreInteractive default focus ring, opt-out, and frameless QuillInput focus stroke',
      (tester) async {
        const theme = BistreThemeData.warmSepia;
        FocusManager.instance.highlightStrategy =
            FocusHighlightStrategy.alwaysTraditional;
        addTearDown(() {
          FocusManager.instance.highlightStrategy =
              FocusHighlightStrategy.automatic;
        });

        int countForegroundBrassRings(Finder scope) => tester
            .widgetList<DecoratedBox>(
              find.descendant(of: scope, matching: find.byType(DecoratedBox)),
            )
            .where((box) {
              if (box.position != DecorationPosition.foreground) return false;
              final dec = box.decoration;
              if (dec is! BoxDecoration || dec.border is! Border) return false;
              final b = dec.border! as Border;
              return b.top.color == theme.accentBrass && b.top.width == 2;
            })
            .length;

        final defFocus = FocusNode();
        final optFocus = FocusNode();
        final inputFocus = FocusNode();
        final inputCtrl = TextEditingController();
        addTearDown(() {
          defFocus.dispose();
          optFocus.dispose();
          inputFocus.dispose();
          inputCtrl.dispose();
        });

        await pumpFresh(
          tester,
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              BistreInteractive(
                key: const Key('def_ring'),
                focusNode: defFocus,
                focusBorderRadius: 6,
                onTap: () {},
                builder: (_, _, _) => const Text('Default'),
              ),
              BistreInteractive(
                key: const Key('opt_ring'),
                focusNode: optFocus,
                showDefaultFocusRing: false,
                onTap: () {},
                builder: (_, _, _) => const Text('OptOut'),
              ),
              SizedBox(
                width: 280,
                child: QuillInput(
                  controller: inputCtrl,
                  focusNode: inputFocus,
                  placeholder: 'Frameless',
                  frameless: true,
                  onSubmitted: () {},
                ),
              ),
            ],
          ),
        );

        final defFinder = find.byKey(const Key('def_ring'));
        final optFinder = find.byKey(const Key('opt_ring'));
        expect(countForegroundBrassRings(defFinder), 0);

        defFocus.requestFocus();
        await tester.pump();
        await tester.pump();
        expect(countForegroundBrassRings(defFinder), 1);

        optFocus.requestFocus();
        await tester.pump();
        await tester.pump();
        expect(countForegroundBrassRings(optFinder), 0);

        final sizeBefore = tester.getSize(find.byType(QuillInput));
        final bottomStroke = find.descendant(
          of: find.byType(QuillInput),
          matching: find.byWidgetPredicate((w) {
            if (w is! DecoratedBox ||
                w.position != DecorationPosition.foreground) {
              return false;
            }
            final dec = w.decoration;
            if (dec is! BoxDecoration || dec.border is! Border) return false;
            final b = dec.border! as Border;
            return b.bottom.color == theme.accentBrass && b.bottom.width == 2;
          }),
        );
        expect(bottomStroke, findsNothing);

        inputFocus.requestFocus();
        await tester.pump();
        await tester.pump();
        expect(bottomStroke, findsOneWidget);
        expect(tester.getSize(find.byType(QuillInput)), sizeBefore);
      },
    );
  });
}
