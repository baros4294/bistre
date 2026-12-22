import 'package:bistre_app/design/overlays/context_menu.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/primitives/quill_input_helpers.dart';
import 'package:bistre_app/features/chat/feed/search_highlight_spans.dart';
import 'package:bistre_app/features/settings/shell/settings_rows.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/test_helpers.dart';
import 'two_press_destructive_controls_suite.dart' as two_press_suite;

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

  two_press_suite.main();
}
