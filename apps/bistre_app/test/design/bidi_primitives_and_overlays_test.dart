import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_interactive.dart';
import 'package:bistre_app/design/overlays/context_menu.dart';
import 'package:bistre_app/design/overlays/overlay_focus_trap.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/primitives/quill_input_helpers.dart';
import 'package:bistre_app/features/chat/feed/search_highlight_spans.dart';
import 'package:bistre_app/features/chat/overlays/message_nav_rail.dart';
import 'package:bistre_app/features/settings/shell/settings_rows.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_fixtures.dart' show isNavRailVisible;
import '../support/test_helpers.dart';

Widget _navRailFocusHarness({
  required FocusNode beforeFocus,
  required FocusNode afterFocus,
  required ValueChanged<bool> onFocusChanged,
}) => Shortcuts(
  shortcuts: const <ShortcutActivator, Intent>{
    SingleActivator(LogicalKeyboardKey.tab): NextFocusIntent(),
  },
  child: Actions(
    actions: <Type, Action<Intent>>{NextFocusIntent: NextFocusAction()},
    child: Column(
      children: [
        BistreInteractive(
          focusNode: beforeFocus,
          semanticsLabel: 'Before Rail',
          onTap: () {},
          builder: (_, _, _) => const InkText('Before'),
        ),
        MessageNavRail(
          nodes: const <EngineNode>[
            EngineNode(
              id: 'n-0',
              threadId: 't-1',
              role: 'user',
              content: 'First prompt',
              createdAtMs: 1,
            ),
            EngineNode(
              id: 'n-1',
              threadId: 't-1',
              role: 'assistant',
              content: 'Second reply',
              createdAtMs: 2,
            ),
          ],
          visible: false,
          revealOnFocus: true,
          reduceMotionOverride: true,
          onFocusChanged: onFocusChanged,
          onJumpTop: () {},
          onJumpPrev: () {},
          onJumpNext: () {},
          onJumpLatest: () {},
          onJumpToIndex: (_) {},
        ),
        BistreInteractive(
          focusNode: afterFocus,
          semanticsLabel: 'After Rail',
          onTap: () {},
          builder: (_, _, _) => const InkText('After'),
        ),
      ],
    ),
  ),
);

void main() {
  testWidgets(
    'InkText codeBlock defaults to LTR in RTL and honors explicit textDirection',
    (tester) async {
      await pumpFresh(
        tester,
        const Column(
          children: [
            InkText('cargo test --locked', role: InkTextRole.codeBlock),
            InkText(
              'مرحبا',
              role: InkTextRole.codeBlock,
              textDirection: TextDirection.rtl,
            ),
            InkText.caption(
              'https://example.test/api',
              textDirection: TextDirection.ltr,
            ),
            InkText('نص عربي'),
          ],
        ),
        locale: 'ar',
      );

      final codeText = tester.widget<Text>(find.text('cargo test --locked'));
      expect(codeText.textDirection, TextDirection.ltr);

      final overrideText = tester.widget<Text>(find.text('مرحبا'));
      expect(overrideText.textDirection, TextDirection.rtl);

      final captionText = tester.widget<Text>(
        find.text('https://example.test/api'),
      );
      expect(captionText.textDirection, TextDirection.ltr);

      final bodyText = tester.widget<Text>(find.text('نص عربي'));
      expect(bodyText.textDirection, isNull);
    },
  );

  testWidgets(
    'QuillInput textDirection isolates EditableText to LTR while keeping chrome RTL',
    (tester) async {
      final ctrl = TextEditingController();
      final focus = FocusNode();
      final rowCtrl = TextEditingController();
      final rowFocus = FocusNode();
      final labeledCtrl = TextEditingController();
      final labeledFocus = FocusNode();
      addTearDown(() {
        ctrl.dispose();
        focus.dispose();
        rowCtrl.dispose();
        rowFocus.dispose();
        labeledCtrl.dispose();
        labeledFocus.dispose();
      });

      await pumpFresh(
        tester,
        Column(
          children: [
            QuillInput(
              key: const Key('ltr_input'),
              controller: ctrl,
              focusNode: focus,
              placeholder: 'أدخل المفتاح',
              semanticsLabel: 'مفتاح API',
              errorText: 'مفتاح غير صالح',
              textDirection: TextDirection.ltr,
              onSubmitted: () {},
              trailing: const SizedBox(key: Key('ltr_trailing'), width: 24),
            ),
            SettingsInputRow(
              label: 'الرابط',
              controller: rowCtrl,
              focusNode: rowFocus,
              placeholder: 'https://api.example.test',
              textDirection: TextDirection.ltr,
            ),
            SettingsLabeledInput(
              inputKey: const Key('labeled_ltr'),
              label: 'الجدول',
              controller: labeledCtrl,
              focusNode: labeledFocus,
              placeholder: '0 9 * * *',
              textDirection: TextDirection.ltr,
              onSubmitted: () {},
            ),
          ],
        ),
        locale: 'ar',
      );

      final editable = tester.widget<EditableText>(
        find.descendant(
          of: find.byKey(const Key('ltr_input')),
          matching: find.byType(EditableText),
        ),
      );
      expect(editable.textDirection, TextDirection.ltr);

      final placeholderEl = tester.element(find.byType(QuillPlaceholder).first);
      expect(Directionality.of(placeholderEl), TextDirection.rtl);

      final trailingEl = tester.element(find.byKey(const Key('ltr_trailing')));
      expect(Directionality.of(trailingEl), TextDirection.rtl);

      final errorEl = tester.element(find.byType(QuillInlineError));
      expect(Directionality.of(errorEl), TextDirection.rtl);

      final rowEditable = tester.widget<EditableText>(
        find.descendant(
          of: find.byType(SettingsInputRow),
          matching: find.byType(EditableText),
        ),
      );
      expect(rowEditable.textDirection, TextDirection.ltr);

      final labeledEditable = tester.widget<EditableText>(
        find.descendant(
          of: find.byKey(const Key('labeled_ltr')),
          matching: find.byType(EditableText),
        ),
      );
      expect(labeledEditable.textDirection, TextDirection.ltr);
    },
  );

  testWidgets(
    'buildHighlightedPlainText derives contentDirection with and without highlights',
    (tester) async {
      await pumpFresh(
        tester,
        Builder(
          builder: (context) => Column(
            children: [
              KeyedSubtree(
                key: const Key('plain_in_rtl'),
                child: buildHighlightedPlainText(context, 'Hello world!'),
              ),
              KeyedSubtree(
                key: const Key('rich_in_rtl'),
                child: SearchHighlightScope(
                  cursor: SearchHighlightCursor(
                    const SearchHighlightSpec(query: 'world'),
                  ),
                  child: Builder(
                    builder: (ctx) =>
                        buildHighlightedPlainText(ctx, 'Hello world!'),
                  ),
                ),
              ),
            ],
          ),
        ),
        locale: 'ar',
      );

      final plainInRtl = tester.widget<Text>(
        find.descendant(
          of: find.byKey(const Key('plain_in_rtl')),
          matching: find.byType(Text),
        ),
      );
      expect(plainInRtl.textDirection, TextDirection.ltr);

      final richInRtl = tester.widget<Text>(
        find.descendant(
          of: find.byKey(const Key('rich_in_rtl')),
          matching: find.byType(Text),
        ),
      );
      expect(richInRtl.textSpan, isNotNull);
      expect(richInRtl.textDirection, TextDirection.ltr);

      await pumpFresh(
        tester,
        Builder(
          builder: (context) => Column(
            children: [
              KeyedSubtree(
                key: const Key('plain_in_ltr'),
                child: buildHighlightedPlainText(context, 'مرحبا بالعالم!'),
              ),
              KeyedSubtree(
                key: const Key('rich_in_ltr'),
                child: SearchHighlightScope(
                  cursor: SearchHighlightCursor(
                    const SearchHighlightSpec(query: 'بالعالم'),
                  ),
                  child: Builder(
                    builder: (ctx) =>
                        buildHighlightedPlainText(ctx, 'مرحبا بالعالم!'),
                  ),
                ),
              ),
            ],
          ),
        ),
      );

      final plainInLtr = tester.widget<Text>(
        find.descendant(
          of: find.byKey(const Key('plain_in_ltr')),
          matching: find.byType(Text),
        ),
      );
      expect(plainInLtr.textDirection, TextDirection.rtl);

      final richInLtr = tester.widget<Text>(
        find.descendant(
          of: find.byKey(const Key('rich_in_ltr')),
          matching: find.byType(Text),
        ),
      );
      expect(richInLtr.textSpan, isNotNull);
      expect(richInLtr.textDirection, TextDirection.rtl);
    },
  );

  testWidgets(
    'ContextMenuRegion opens leftward from pointer in RTL and clamps within margin',
    (tester) async {
      Future<void> openAt(Offset pointer) async {
        await pumpFresh(
          tester,
          ContextMenuRegion(
            entries: [
              ContextMenuEntry(
                label: 'نسخ',
                icon: BistreUiIcon.copy,
                onSelected: () {},
              ),
            ],
            child: const SizedBox.expand(),
          ),
          size: const Size(800, 600),
          locale: 'ar',
        );
        final gesture = await tester.startGesture(
          pointer,
          kind: PointerDeviceKind.mouse,
          buttons: kSecondaryMouseButton,
        );
        await gesture.up();
        await tester.pumpAndSettle();
      }

      const midPointer = Offset(500, 200);
      await openAt(midPointer);
      final midSurface = find.byType(FolioSurface);
      expect(midSurface, findsOneWidget);
      final midRect = tester.getRect(midSurface);
      expect(midRect.right, closeTo(midPointer.dx, 0.5));
      expect(midRect.left, closeTo(midPointer.dx - midRect.width, 0.5));
      expect(midRect.top, closeTo(midPointer.dy, 0.5));

      await openAt(const Offset(40, 200));
      final clampedRect = tester.getRect(find.byType(FolioSurface));
      expect(clampedRect.left, closeTo(8.0, 0.5));
    },
  );

  testWidgets(
    'MessageNavRail with revealOnFocus opens on Tab, keeps rail visible across Map Escape, and hides on blur',
    (tester) async {
      final beforeFocus = FocusNode(debugLabel: 'before_rail');
      final afterFocus = FocusNode(debugLabel: 'after_rail');
      final focusEvents = <bool>[];
      addTearDown(() {
        beforeFocus.dispose();
        afterFocus.dispose();
      });

      await pumpFresh(
        tester,
        _navRailFocusHarness(
          beforeFocus: beforeFocus,
          afterFocus: afterFocus,
          onFocusChanged: focusEvents.add,
        ),
        size: const Size(800, 600),
        settle: true,
      );

      final railExclude = tester.widget<ExcludeFocus>(
        find
            .descendant(
              of: find.byType(MessageNavRail),
              matching: find.byType(ExcludeFocus),
            )
            .first,
      );
      expect(railExclude.excluding, isFalse);
      expect(isNavRailVisible(tester), isFalse);

      beforeFocus.requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      expect(isNavRailVisible(tester), isTrue);
      expect(focusEvents.last, isTrue);

      // Tab twice more to reach the Message Map trigger (3rd of 5 rail buttons).
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      final mapBtnFocus = FocusManager.instance.primaryFocus;
      expect(mapBtnFocus, isNotNull);

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.byType(BistreOverlayFocusTrap), findsOneWidget);
      expect(isNavRailVisible(tester), isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(BistreOverlayFocusTrap), findsNothing);
      expect(isNavRailVisible(tester), isTrue);
      expect(FocusManager.instance.primaryFocus, equals(mapBtnFocus));

      // Tab past the remaining two rail buttons onto afterFocus.
      for (var i = 0; i < 3; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(afterFocus.hasFocus, isTrue);
      expect(isNavRailVisible(tester), isFalse);
      expect(focusEvents.last, isFalse);
    },
  );
}
