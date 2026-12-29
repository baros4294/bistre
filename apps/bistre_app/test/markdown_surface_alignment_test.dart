import 'package:bistre_app/bridge/display_frame.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/markdown/code_block_surface.dart';
import 'package:bistre_app/features/chat/markdown/diagram_viewer_stage.dart';
import 'package:bistre_app/features/chat/markdown/markdown_table_card.dart';
import 'package:bistre_app/features/chat/markdown/math_folio_view.dart';
import 'package:bistre_app/features/chat/markdown/mermaid_canvas_view.dart';
import 'package:bistre_app/features/chat/markdown/render_code_block_surface.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/gallery_harness.dart';
import 'support/shell_harness.dart' show configureTestView;

DisplayTableCell _cell(String text) => DisplayTableCell(
  runs: <DisplayRun>[DisplayRun(kind: DisplayRunKind.text, text: text)],
  plain: text,
);

Widget _host({
  required Widget child,
  required BistreLocalizationController l10n,
  Size size = const Size(1280, 720),
  double textScale = 1.0,
  TextDirection direction = TextDirection.ltr,
  bool disableAnimations = false,
}) => MediaQuery(
  data: MediaQueryData(
    size: size,
    textScaler: TextScaler.linear(textScale),
    disableAnimations: disableAnimations,
  ),
  child: Directionality(
    textDirection: direction,
    child: BistreLocalizations(
      controller: l10n,
      child: BistreTheme(
        data: BistreThemeData.warmSepia,
        child: Align(
          alignment: Alignment.topCenter,
          child: Padding(padding: const EdgeInsets.all(16), child: child),
        ),
      ),
    ),
  ),
);

void _expectAlignedRow(
  List<Rect> rects, {
  required Rect container,
  required TextDirection direction,
  double maxTrailingGap = 20.0,
}) {
  final baselineY = rects.first.center.dy;
  for (final r in rects.skip(1)) {
    expect((r.center.dy - baselineY).abs(), lessThanOrEqualTo(1.5));
  }
  final trailingEdge = direction == TextDirection.ltr
      ? container.right - rects.last.right
      : rects.last.left - container.left;
  expect(trailingEdge, greaterThanOrEqualTo(0.0));
  expect(trailingEdge, lessThanOrEqualTo(maxTrailingGap));
}

void main() {
  setUpAll(loadBundledFonts);

  testWidgets(
    'CodeBlockSurface header controls align across desktop, mobile, 200%, and RTL',
    (tester) async {
      final l10n = loadDiskCatalogs();
      final cases = <(Size, double, TextDirection)>[
        (const Size(1280, 720), 1.0, TextDirection.ltr),
        (const Size(360, 780), 1.0, TextDirection.ltr),
        (const Size(1280, 720), 2.0, TextDirection.ltr),
        (const Size(1280, 720), 1.0, TextDirection.rtl),
      ];
      for (final (size, scale, dir) in cases) {
        configureTestView(tester, size, textScale: scale);
        await tester.pumpWidget(
          _host(
            l10n: l10n,
            size: size,
            textScale: scale,
            direction: dir,
            child: SizedBox(
              width: size.width - 32,
              child: CodeBlockSurface(
                language: 'dart',
                code: 'void main() {\n  print("hello");\n}',
                onCopy: () {},
                onSave: (_, _) {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final surface = tester.getRect(find.byType(CodeBlockSurface));
        final copy = tester.getRect(
          find.bySemanticsLabel(l10n.t(L10nKey.chatCodeCopy)),
        );
        final fold = tester.getRect(
          find.bySemanticsLabel(l10n.t(L10nKey.chatCodeFold)),
        );
        final save = tester.getRect(
          find.bySemanticsLabel(l10n.t(L10nKey.chatCodeSave)),
        );
        _expectAlignedRow(
          <Rect>[save, fold, copy],
          container: surface,
          direction: dir,
        );
        expect((copy.width - fold.width).abs(), lessThanOrEqualTo(0.5));
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'CodeBlockSurface folds in 0 ms when disableAnimations is enabled',
    (tester) async {
      final l10n = loadDiskCatalogs();
      configureTestView(tester, const Size(1280, 720));
      await tester.pumpWidget(
        _host(
          l10n: l10n,
          disableAnimations: true,
          child: SizedBox(
            width: 560,
            child: CodeBlockSurface(
              language: 'rust',
              code: 'fn a() {}\nfn b() {}\nfn c() {}',
              onCopy: () {},
            ),
          ),
        ),
      );
      await tester.pump();
      final expandedH = tester.getRect(find.byType(CodeBlockSurface)).height;
      await tester.tap(find.bySemanticsLabel('Fold code'));
      await tester.pump();
      final foldedH = tester.getRect(find.byType(CodeBlockSurface)).height;
      final ro = tester.renderObject<RenderCodeBlockSurface>(
        find.byType(CodeBlockRenderSurface),
      );
      expect(ro.debugFolded(), isTrue);
      expect(foldedH, lessThan(expandedH));
      expect(foldedH, closeTo(ro.headerHeight, 1.0));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'MarkdownTableCard header actions align uniformly on desktop, mobile, 200%, and RTL',
    (tester) async {
      final l10n = loadDiskCatalogs();
      final block = TableDisplayBlock(
        id: 'tbl-1',
        header: <DisplayTableCell>[_cell('Metric'), _cell('Value')],
        alignments: const <TextAlign>[TextAlign.left, TextAlign.right],
        rows: <List<DisplayTableCell>>[
          <DisplayTableCell>[_cell('Latency'), _cell('12 ms')],
          <DisplayTableCell>[_cell('Memory'), _cell('48 MB')],
        ],
        csv: 'Metric,Value\nLatency,12 ms\nMemory,48 MB',
        markdown: '| Metric | Value |\n|---|---:|\n| Latency | 12 ms |',
      );
      final cases = <(Size, double, TextDirection)>[
        (const Size(1280, 720), 1.0, TextDirection.ltr),
        (const Size(360, 780), 1.0, TextDirection.ltr),
        (const Size(1280, 720), 2.0, TextDirection.ltr),
        (const Size(1280, 720), 1.0, TextDirection.rtl),
      ];
      for (final (size, scale, dir) in cases) {
        configureTestView(tester, size, textScale: scale);
        await tester.pumpWidget(
          _host(
            l10n: l10n,
            size: size,
            textScale: scale,
            direction: dir,
            child: SizedBox(
              width: size.width - 32,
              child: MarkdownTableCard(
                block: block,
                renderMath: true,
                onCopyCode: (_) {},
                onOpenLink: (_) {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final card = tester.getRect(find.byType(MarkdownTableCard));
        final csv = tester.getRect(
          find.bySemanticsLabel(l10n.t(L10nKey.chatTableCopyCsv)),
        );
        final md = tester.getRect(
          find.bySemanticsLabel(l10n.t(L10nKey.chatTableCopyMd)),
        );
        _expectAlignedRow(<Rect>[csv, md], container: card, direction: dir);
        expect((csv.width - md.width).abs(), lessThanOrEqualTo(0.5));
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'MermaidCanvasView header actions stay flush and zoom in 0 ms under disableAnimations',
    (tester) async {
      final l10n = loadDiskCatalogs();
      const source = 'flowchart LR\n  A[Start] --> B[Finish]';
      final cases = <(Size, double, TextDirection)>[
        (const Size(1280, 720), 1.0, TextDirection.ltr),
        (const Size(360, 780), 1.0, TextDirection.ltr),
        (const Size(1280, 720), 2.0, TextDirection.ltr),
        (const Size(1280, 720), 1.0, TextDirection.rtl),
      ];
      for (final (size, scale, dir) in cases) {
        configureTestView(tester, size, textScale: scale);
        await tester.pumpWidget(
          _host(
            l10n: l10n,
            size: size,
            textScale: scale,
            direction: dir,
            disableAnimations: true,
            child: SizedBox(
              width: size.width - 32,
              child: MermaidCanvasView(source: source, onCopySource: (_) {}),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final stage = tester.getRect(find.byType(DiagramViewerStage));
        final zoomOut = tester.getRect(
          find.byKey(const Key('diagram_zoom_out')),
        );
        final zoomIn = tester.getRect(find.byKey(const Key('diagram_zoom_in')));
        final expand = tester.getRect(
          find.byKey(const Key('diagram_expand_lightbox')),
        );
        final toggle = tester.getRect(
          find.byKey(const Key('mermaid_toggle_source')),
        );
        final copy = tester.getRect(
          find.byKey(const Key('diagram_copy_source')),
        );
        _expectAlignedRow(
          <Rect>[zoomOut, zoomIn, expand, toggle, copy],
          container: stage,
          direction: dir,
        );
        expect(tester.takeException(), isNull);
      }
      await tester.tap(find.byKey(const Key('diagram_zoom_in')));
      await tester.pump();
      expect(find.byKey(const Key('diagram_zoom_reset')), findsOneWidget);
      expect(find.text('125%'), findsOneWidget);
    },
  );

  testWidgets(
    'MathFolioView display plate stays bounded across desktop, mobile, 200%, RTL, and reduced motion',
    (tester) async {
      final l10n = loadDiskCatalogs();
      final cases = <(Size, double, TextDirection)>[
        (const Size(1280, 720), 1.0, TextDirection.ltr),
        (const Size(360, 780), 1.0, TextDirection.ltr),
        (const Size(1280, 720), 2.0, TextDirection.ltr),
        (const Size(1280, 720), 1.0, TextDirection.rtl),
      ];
      for (final (size, scale, dir) in cases) {
        configureTestView(tester, size, textScale: scale);
        await tester.pumpWidget(
          _host(
            l10n: l10n,
            size: size,
            textScale: scale,
            direction: dir,
            disableAnimations: true,
            child: SizedBox(
              width: size.width - 32,
              child: MathFolioView(
                latex: r'\frac{a^2 + b^2}{c^2} = 1',
                onCopyLatex: (_) {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final plate = tester.getRect(find.byType(MathFolioView));
        expect(plate.width, lessThanOrEqualTo(size.width - 32 + 0.5));
        expect(plate.height, greaterThan(0.0));
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'CodeBlockSurface diff and terminal special bodies render cleanly with aligned headers',
    (tester) async {
      final l10n = loadDiskCatalogs();
      configureTestView(tester, const Size(360, 780));
      await tester.pumpWidget(
        _host(
          l10n: l10n,
          size: const Size(360, 780),
          child: SizedBox(
            width: 328,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                CodeBlockSurface(
                  language: 'diff',
                  code: '@@ -1,2 +1,2 @@\n-old line\n+new line',
                  onCopy: () {},
                ),
                const SizedBox(height: 12),
                CodeBlockSurface(
                  language: 'bash',
                  code:
                      r'$ echo hi'
                      '\nhi',
                  onCopy: () {},
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('fenced_diff_body')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('fenced_terminal_body')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );
}
