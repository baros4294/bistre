import 'package:bistre_app/design/motion/smooth_scroll.dart';
import 'package:bistre_app/design/overlays/bistre_selection_controls.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/markdown/code_wrap_scope.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/gallery_harness.dart';

void main() {
  late BistreLocalizationController l10n;
  late CodeWrapOverrides overrides;

  setUp(() {
    l10n = loadDiskCatalogs();
    overrides = CodeWrapOverrides();
  });
  tearDown(() => overrides.dispose());

  Widget markdownHost(
    String markdown, {
    TextDirection direction = TextDirection.ltr,
    double textScale = 1.0,
    double width = 360,
  }) => MediaQuery(
    data: MediaQueryData(
      size: Size(width, 800),
      textScaler: TextScaler.linear(textScale),
    ),
    child: BistreLocalizations(
      controller: l10n,
      child: Directionality(
        textDirection: direction,
        child: BistreTheme(
          data: BistreThemeData.warmSepia,
          child: CodeWrapScope(
            wrapByDefault: true,
            overrides: overrides,
            child: SingleChildScrollView(
              child: SizedBox(
                width: width,
                child: MarkdownFolioView(
                  markdown: markdown,
                  onCopyCode: (_) {},
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );

  group('blockquote recursive markdown', () {
    const richQuote = '''
> ### Quoted heading
>
> - Dash bullet with **bold**
> * Star bullet with `inline_code`
> + Plus bullet item
>
> 1. Ordered first
> 2. Ordered second
>
> > Nested quote body
>
> ```dart
> final x = 42;
> ```
''';

    for (final cfg in <(String, TextDirection, double, double)>[
      ('phone LTR', TextDirection.ltr, 1.0, 360),
      ('phone 200% LTR', TextDirection.ltr, 2.0, 360),
      ('desktop RTL', TextDirection.rtl, 1.0, 960),
    ]) {
      testWidgets(
        'renders lists, headings, code, and nested quotes (${cfg.$1})',
        (tester) async {
          await tester.pumpWidget(
            markdownHost(
              richQuote,
              direction: cfg.$2,
              textScale: cfg.$3,
              width: cfg.$4,
            ),
          );
          expect(tester.takeException(), isNull);
          final texts = tester
              .widgetList<RichText>(find.byType(RichText))
              .map((r) => r.text.toPlainText())
              .toList();
          final joined = texts.join('\n');

          // Heading and list markers are parsed into structured widgets, never literal prefixes.
          expect(joined, contains('Quoted heading'));
          expect(joined, isNot(contains('### Quoted heading')));
          expect(texts.where((t) => t == '•').length, 3);
          expect(joined, contains('Dash bullet with bold'));
          expect(joined, isNot(contains('- Dash bullet')));
          expect(joined, contains('Star bullet with inline_code'));
          expect(joined, contains('Plus bullet item'));
          expect(joined, contains('Ordered first'));
          expect(joined, contains('Ordered second'));
          expect(joined, contains('Nested quote body'));
          expect(joined, isNot(contains('> Nested quote body')));
          expect(joined, contains('final x = 42;'));
        },
      );
    }

    testWidgets('deeply nested blockquotes stay bounded without overflowing', (
      tester,
    ) async {
      final deep = '${'> ' * 12}Deep leaf text';
      await tester.pumpWidget(markdownHost(deep));
      expect(tester.takeException(), isNull);
      expect(
        find.textContaining('Deep leaf text', findRichText: true),
        findsOneWidget,
      );
    });
  });

  group('mobile selection toolbar & touch handles', () {
    const viewport = Size(400, 800);
    const toolbar = Size(180, 44);

    test(
      'places toolbar above primaryAnchor with clearance when space fits',
      () {
        final pos = computeBistreSelectionToolbarOffset(
          viewportSize: viewport,
          toolbarSize: toolbar,
          primaryAnchor: const Offset(200, 300),
          secondaryAnchor: const Offset(240, 340),
          topInset: 44,
          bottomInset: 24,
        );
        // Bottom of toolbar sits at least 16 px above primaryAnchor (300 - 16 = 284).
        expect(pos.dy + toolbar.height, lessThanOrEqualTo(284));
        expect(pos.dy, greaterThanOrEqualTo(52));
      },
    );

    test('flips toolbar below secondaryAnchor with 36 px handle clearance near top edge', () {
      final pos = computeBistreSelectionToolbarOffset(
        viewportSize: viewport,
        toolbarSize: toolbar,
        primaryAnchor: const Offset(200, 70),
        secondaryAnchor: const Offset(240, 120),
        topInset: 44,
        bottomInset: 24,
      );
      // Must clear the 32 px drag handle hanging beneath secondaryAnchor (120 + 36 = 156).
      expect(pos.dy, greaterThanOrEqualTo(156));
      expect(pos.dy + toolbar.height, lessThanOrEqualTo(800 - 24 - 8));
    });

    test(
      'pins toolbar to safe top inset when selection fills the viewport',
      () {
        final pos = computeBistreSelectionToolbarOffset(
          viewportSize: viewport,
          toolbarSize: toolbar,
          primaryAnchor: const Offset(200, 60),
          secondaryAnchor: const Offset(200, 760),
          topInset: 44,
          bottomInset: 24,
        );
        expect(pos.dy, closeTo(52, 0.01));
      },
    );

    testWidgets(
      'touch handles have 32x32 opaque hit target and centered anchor',
      (tester) async {
        final controls = BistreSelectionControls();
        expect(controls.getHandleSize(20), const Size(32, 32));
        expect(
          controls.getHandleAnchor(TextSelectionHandleType.left, 20),
          const Offset(16, 4),
        );
        await tester.pumpWidget(
          BistreTheme(
            data: BistreThemeData.warmSepia,
            child: Directionality(
              textDirection: TextDirection.ltr,
              child: Builder(
                builder: (ctx) => Center(
                  child: controls.buildHandle(
                    ctx,
                    TextSelectionHandleType.left,
                    20,
                  ),
                ),
              ),
            ),
          ),
        );
        final size = tester.getSize(find.byType(SizedBox).first);
        expect(size, const Size(32, 32));
      },
    );
  });

  group('smooth wheel scroll responsiveness', () {
    testWidgets(
      'first wheel tick advances immediately on the first vsync frame',
      (tester) async {
        final controller = ScrollController();
        addTearDown(controller.dispose);
        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(size: Size(600, 400)),
            child: Directionality(
              textDirection: TextDirection.ltr,
              child: ScrollConfiguration(
                behavior: const BistreScrollBehavior(),
                child: ListView.builder(
                  controller: controller,
                  itemCount: 40,
                  itemBuilder: (_, i) =>
                      SizedBox(height: 80, child: Text('Row $i')),
                ),
              ),
            ),
          ),
        );

        expect(controller.offset, 0);
        final mouse = TestPointer(1, PointerDeviceKind.mouse);
        mouse.hover(tester.getCenter(find.byType(ListView)));
        await tester.sendEventToBinding(mouse.scroll(const Offset(0, 120)));
        // First tick (elapsed == 0 in a new Ticker) must advance rather than drop a frame.
        await tester.pump();
        expect(controller.offset, greaterThan(0));

        await tester.pumpAndSettle();
        expect(controller.offset, closeTo(120, 1.0));
      },
    );
  });
}
