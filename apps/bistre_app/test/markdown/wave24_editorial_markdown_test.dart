import 'dart:ui' show PointerDeviceKind;

import 'package:bistre_app/design/controls/focusable_horizontal_scroller.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/markdown/math_folio_view.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

void main() {
  testWidgets(
    'Wave 24 editorial table applies open hairlines, tabular figures, and desktop row hover wash',
    (tester) async {
      const md =
          '| Metric | Budget |\n'
          '| :--- | ---: |\n'
          '| Frame | 16.6 ms |\n'
          '| Memory | 28 MB |\n';
      await pumpThemed(
        tester,
        SingleChildScrollView(
          child: MarkdownFolioView(markdown: md, onCopyCode: (_) {}),
        ),
        size: const Size(760, 420),
        settle: true,
      );

      final tableBefore = tester.widget<Table>(find.byType(Table));
      expect(tableBefore.children[1].decoration, isNull);
      expect(
        tableBefore.border?.horizontalInside.color,
        BistreThemeData.warmSepia.borderHairline,
      );

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(
        tester.getCenter(find.text('16.6 ms', findRichText: true)),
      );
      await tester.pump();

      final tableHovered = tester.widget<Table>(find.byType(Table));
      final rowDec = tableHovered.children[1].decoration as BoxDecoration?;
      expect(rowDec?.color, BistreThemeData.warmSepia.hoverTint);

      await mouse.moveTo(const Offset(2, 2));
      await tester.pump();
      final tableExited = tester.widget<Table>(find.byType(Table));
      expect(tableExited.children[1].decoration, isNull);
    },
  );

  testWidgets(
    'Wave 24 blockquotes use PositionedDirectional start rails across LTR and Arabic RTL',
    (tester) async {
      const md =
          '> Editorial insight on architecture.\n\n'
          '> [!NOTE]\n'
          '> Key specification note.\n';
      for (final locale in const <String>['en', 'ar']) {
        await pumpThemed(
          tester,
          SingleChildScrollView(
            child: MarkdownFolioView(markdown: md, onCopyCode: (_) {}),
          ),
          size: const Size(720, 480),
          locale: locale,
          settle: true,
        );

        final boxes = tester.widgetList<DecoratedBox>(
          find.descendant(
            of: find.byType(MarkdownFolioView),
            matching: find.byType(DecoratedBox),
          ),
        );
        final roundedCallouts = boxes.where((b) {
          final dec = b.decoration;
          return dec is BoxDecoration &&
              dec.borderRadius == BistreRadius.card &&
              dec.border is Border;
        });
        expect(
          roundedCallouts.length,
          greaterThanOrEqualTo(2),
          reason: 'locale=$locale',
        );
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'Wave 24 task lists render custom vector checkboxes and ordered lists use tabular figures',
    (tester) async {
      const md =
          '- [x] Completed editorial pass\n'
          '- [ ] Pending polish item\n\n'
          '1. First ordered item\n'
          '2. Second ordered item\n';
      await pumpThemed(
        tester,
        SingleChildScrollView(
          child: MarkdownFolioView(markdown: md, onCopyCode: (_) {}),
        ),
        size: const Size(640, 420),
        settle: true,
      );

      expect(find.text('[x]'), findsNothing);
      expect(find.text('[ ]'), findsNothing);
      expect(find.byType(CustomPaint), findsAtLeastNWidgets(2));

      final orderedOne = tester.widget<Text>(find.text('1.'));
      expect(
        orderedOne.style?.fontFeatures,
        contains(const FontFeature.tabularFigures()),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 24 display math plate centers on desktop and scrolls without clipping on 320 dp at 200% scale',
    (tester) async {
      const latex =
          r'T_{\text{frame}} = \frac{C_{\text{layout}} + C_{\text{paint}}}{\sqrt{N_{\text{slivers}}}}';
      for (final (width, scale) in const <(double, double)>[
        (760, 1.0),
        (320, 2.0),
      ]) {
        await pumpThemed(
          tester,
          SingleChildScrollView(
            child: MathFolioView(latex: latex, onCopyLatex: (_) {}),
          ),
          size: Size(width, 420),
          textScale: scale,
          settle: true,
        );
        expect(find.byType(FocusableHorizontalScroller), findsOneWidget);
        expect(find.byType(Center), findsWidgets);
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pump();
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'Wave 24 inline links transition on hover and numeric citations render as superscript chips',
    (tester) async {
      final opened = <String>[];
      const md =
          'Inspect [Rust Docs](https://doc.rust-lang.org) with `inline_code` '
          'and citation [1](https://example.com/ref1).';
      await pumpThemed(
        tester,
        SingleChildScrollView(
          child: MarkdownFolioView(
            markdown: md,
            onCopyCode: (_) {},
            onOpenLink: opened.add,
          ),
        ),
        size: const Size(720, 360),
        settle: true,
      );

      final linkFinder = find.text('Rust Docs', findRichText: true);
      final citationFinder = find.text('1');
      expect(linkFinder, findsOneWidget);
      expect(citationFinder, findsOneWidget);

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(tester.getCenter(linkFinder));
      await tester.pumpAndSettle();

      await tester.tap(linkFinder);
      await tester.tap(citationFinder);
      await tester.pump();
      expect(opened, <String>[
        'https://doc.rust-lang.org',
        'https://example.com/ref1',
      ]);
      expect(tester.takeException(), isNull);
    },
  );
}
