import 'dart:io';
import 'dart:ui' show FontFeature, PointerDeviceKind;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_action_row.dart';
import 'package:bistre_app/design/controls/focusable_horizontal_scroller.dart';
import 'package:bistre_app/design/motion/disclosure_reveal.dart';
import 'package:bistre_app/design/motion/sliding_rubric_rail.dart'
    show VSyncDisclosureChevron;
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/markdown/diagram_viewer_stage.dart';
import 'package:bistre_app/features/chat/markdown/editorial_citation_popover.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/markdown/math_folio_view.dart';
import 'package:bistre_app/features/chat/markdown/mermaid_canvas_view.dart';
import 'package:bistre_app/features/chat/timeline/inline_sources_drawer.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

const String _kWideLatex =
    r'T_{\text{frame}} = \frac{C_{\text{layout}} + C_{\text{paint}} + C_{\text{raster}}}{\sqrt{N_{\text{slivers}} + \Delta t}}';

const String _kMermaidSample = '''
```mermaid
flowchart LR
  UI[Sepia UI] --> FRB[FRB v2 16ms] --> Core[Rust Core] --> DB[SQLite WAL]
```
''';

const List<EngineGroundingSource> _kWave75Sources = <EngineGroundingSource>[
  EngineGroundingSource(
    nodeId: 'n1',
    title: 'SQLite Write-Ahead Logging Specification',
    url: 'https://sqlite.org/wal.html',
    citedText:
        'WAL provides significantly faster writes with concurrent readers.',
  ),
  EngineGroundingSource(
    nodeId: 'n1',
    title: '',
    url: 'https://docs.example.org/architecture/editorial/very-long-reference-path-for-narrow-mobile-truncation?tab=benchmarks&scale=200',
    citedText: 'Long raw URLs truncate cleanly without horizontal overflow.',
  ),
];

void main() {
  testWidgets(
    'Wave 75 display math uses recessedSurfaceOn archival plate, hover-reveal copy, and AAA contrast',
    (tester) async {
      String? copied;
      for (final preset in BistreThemePreset.presets) {
        final t = preset.theme;
        final plate = t.recessedSurfaceOn(
          t.bgCanvas,
          lightDepth: 0.038,
          darkDepth: 0.28,
        );
        expect(
          BistreContrast.contrastRatio(
            plate.toARGB32(),
            t.inkPrimary.toARGB32(),
          ),
          greaterThanOrEqualTo(7.0),
          reason: 'preset=${preset.id}',
        );
      }

      await pumpThemed(
        tester,
        SingleChildScrollView(
          child: MathFolioView(
            latex: _kWideLatex,
            onCopyLatex: (v) => copied = v,
            reduceMotionOverride: true,
          ),
        ),
        size: const Size(820, 420),
        settle: true,
      );

      final plateBox = tester.widget<DecoratedBox>(
        find.byKey(const Key('math_display_plate')),
      );
      final dec = plateBox.decoration as BoxDecoration;
      expect(dec.borderRadius, isNull);
      expect(
        dec.color,
        BistreThemeData.warmSepia.recessedSurfaceOn(
          BistreThemeData.warmSepia.bgCanvas,
          lightDepth: 0.038,
          darkDepth: 0.28,
        ),
      );

      final restingCopy = tester.widget<BistreCopyIconButton>(
        find.byKey(const Key('math_copy_latex')),
      );
      expect(restingCopy.color?.a, 0.0);

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(
        tester.getCenter(find.byKey(const Key('math_display_plate'))),
      );
      await tester.pump();

      final hoveredCopy = tester.widget<BistreCopyIconButton>(
        find.byKey(const Key('math_copy_latex')),
      );
      expect(hoveredCopy.color?.a, greaterThan(0.9));

      await tester.tap(find.byKey(const Key('math_copy_latex')));
      await tester.pump();
      expect(copied, _kWideLatex);
      await tester.pump(const Duration(milliseconds: 1500));
    },
  );

  testWidgets(
    'Wave 75 math isolates LTR in Arabic RTL and scrolls cleanly at 320 dp @ 200% text scale',
    (tester) async {
      const md =
          'النص العربي مع معادلة \$\\Delta t = 16\\text{ ms}\$ في السطر.\n\n\$\$\n$_kWideLatex\n\$\$';
      await pumpThemed(
        tester,
        SingleChildScrollView(
          child: MarkdownFolioView(
            markdown: md,
            onCopyCode: (_) {},
            reduceMotionOverride: true,
          ),
        ),
        locale: 'ar',
        size: const Size(320, 560),
        textScale: 2.0,
        settle: true,
      );

      expect(find.byType(MathFolioView), findsOneWidget);
      expect(find.byType(FocusableHorizontalScroller), findsOneWidget);

      final dirWidget = tester.widget<Directionality>(
        find
            .ancestor(
              of: find.byType(FocusableHorizontalScroller),
              matching: find.byType(Directionality),
            )
            .first,
      );
      expect(dirWidget.textDirection, TextDirection.ltr);

      final copyBtn = tester.widget<BistreCopyIconButton>(
        find.byKey(const Key('math_copy_latex')),
      );
      expect(copyBtn.color?.a, greaterThan(0.9));

      final plainTexts = tester
          .widgetList<Text>(find.byType(Text))
          .map(
            (t) =>
                t.textSpan?.toPlainText(includeSemanticsLabels: false) ??
                t.data ??
                '',
          )
          .join('\n');
      expect(plainTexts, contains('\u2066'));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 75 Mermaid diagram uses sectionEyebrow header, hover-reveal actions, source toggle, and 320 dp scroll',
    (tester) async {
      String? copied;
      await pumpThemed(
        tester,
        SingleChildScrollView(
          child: MarkdownFolioView(
            markdown: _kMermaidSample,
            onCopyCode: (v) => copied = v,
            reduceMotionOverride: true,
          ),
        ),
        size: const Size(820, 480),
        settle: true,
      );

      expect(find.byType(MermaidCanvasView), findsOneWidget);
      expect(find.byType(DiagramViewerStage), findsOneWidget);

      final headerEyebrows = tester.widgetList<InkText>(
        find.descendant(
          of: find.byType(DiagramViewerStage),
          matching: find.byWidgetPredicate(
            (w) => w is InkText && w.role == InkTextRole.sectionEyebrow,
          ),
        ),
      );
      expect(headerEyebrows, isNotEmpty);

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(tester.getCenter(find.byType(MermaidCanvasView)));
      await tester.pump();

      await tester.tap(find.byKey(const Key('mermaid_toggle_source')));
      await tester.pump();
      expect(find.textContaining('flowchart LR'), findsOneWidget);

      await tester.tap(find.byKey(const Key('mermaid_copy_source')));
      await tester.pump();
      expect(copied, contains('flowchart LR'));
      await tester.pump(const Duration(milliseconds: 1500));

      await pumpThemed(
        tester,
        SingleChildScrollView(
          child: MarkdownFolioView(
            markdown: _kMermaidSample,
            onCopyCode: (_) {},
            reduceMotionOverride: true,
          ),
        ),
        size: const Size(320, 560),
        textScale: 2.0,
        locale: 'vi',
        theme: BistreThemeData.resolve(
          isDark: true,
          reducedEffects: true,
          highContrast: true,
        ),
        settle: true,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 75 citations, inline links, and InlineSourcesDrawer handle long URLs, RTL, HC, and 48 dp mobile targets',
    (tester) async {
      final copied = <String>[];
      const md =
          'Inspect [SQLite WAL](https://sqlite.org/wal.html) and '
          '[https://docs.example.org/architecture/editorial/very-long-reference-path?scale=200]'
          '(https://docs.example.org/architecture/editorial/very-long-reference-path?scale=200) '
          'with citation [1](https://sqlite.org/wal.html).';

      await pumpThemed(
        tester,
        SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              MarkdownFolioView(
                markdown: md,
                sources: _kWave75Sources,
                onCopyCode: copied.add,
                reduceMotionOverride: true,
              ),
              InlineSourcesDrawer(
                sources: _kWave75Sources,
                onOpenLink: (_) {},
                onCopyLink: copied.add,
                reduceMotionOverride: true,
              ),
            ],
          ),
        ),
        size: const Size(320, 640),
        textScale: 2.0,
        locale: 'ar',
        theme: BistreThemeData.resolve(
          isDark: false,
          reducedEffects: true,
          highContrast: true,
        ),
        settle: true,
      );

      expect(find.byType(EditorialCitationBadge), findsOneWidget);
      expect(find.byType(InkChip), findsNothing);
      expect(find.byType(VSyncDisclosureChevron), findsOneWidget);
      expect(find.byType(DisclosureReveal), findsOneWidget);

      final citationNum = tester.widget<Text>(
        find.descendant(
          of: find.byType(EditorialCitationBadge),
          matching: find.text('1'),
        ),
      );
      expect(citationNum.textDirection, TextDirection.ltr);
      expect(
        citationNum.style?.fontFeatures,
        contains(const FontFeature.tabularFigures()),
      );

      await tester.tap(find.byKey(const Key('inline_sources_toggle')));
      await tester.pump();

      expect(
        find.text('SQLite Write-Ahead Logging Specification'),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byType(InlineSourcesDrawer),
          matching: find.byType(BistreCopyIconButton),
        ),
        findsNWidgets(2),
      );
      expect(tester.takeException(), isNull);
    },
  );

  test('Wave 75 touched production and test files contain zero em dashes', () {
    const files = <String>[
      'lib/features/chat/markdown/math_folio_view.dart',
      'lib/features/chat/markdown/mermaid_canvas_view.dart',
      'lib/features/chat/markdown/diagram_viewer_stage.dart',
      'lib/features/chat/markdown/editorial_citation_popover.dart',
      'lib/features/chat/markdown/markdown_inline_spans.dart',
      'lib/features/chat/timeline/inline_sources_drawer.dart',
      'test/markdown/wave75_editorial_math_mermaid_citations_test.dart',
    ];
    for (final rel in files) {
      final f = File(rel).existsSync()
          ? File(rel)
          : File('apps/bistre_app/$rel');
      expect(f.existsSync(), isTrue, reason: rel);
      expect(f.readAsStringSync().contains('\u2014'), isFalse, reason: rel);
    }
  });
}
