import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/design/theme/math_font_gate.dart';
import 'package:bistre_app/features/chat/markdown/math_folio_view.dart';
import 'package:bistre_app/features/chat/markdown/math_fraction_layout.dart';
import 'package:bistre_app/features/chat/markdown/mermaid_canvas_view.dart';
import 'package:bistre_app/features/chat/markdown/mermaid_diagram_model.dart';
import 'package:bistre_app/features/chat/markdown/svg_preview_painter.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

const double _kMaxLinearRatio = 6.0;

void _paintSvgSafely(String svgSource, {Size size = const Size(240, 180)}) {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  SafeSvgPreviewPainter(
    svgSource: svgSource,
    fallbackStroke: BistreThemeData.warmSepia.inkPrimary,
    fallbackFill: BistreThemeData.warmSepia.accentBrass,
  ).paint(canvas, size);
  final picture = recorder.endRecording();
  picture.dispose();
}

void main() {
  group('Mermaid linear edge parsing and canvas caps', () {
    test(
      'parses flowchart, labeled arrows, ER, and sequence syntax accurately',
      () {
        const flow = '''
flowchart LR
  A[Start] --> B(Middle)
  B -->|ok| C{Check}
  C -- retry --> A
  C -.-> D["Done"]
  D === E
''';
        final parsedFlow = MermaidCanvasView.debugParse(flow);
        expect(parsedFlow.kind, 'flowchart');
        expect(parsedFlow.horizontal, isTrue);
        expect(parsedFlow.nodes, hasLength(5));
        expect(parsedFlow.edges, hasLength(5));
        expect(parsedFlow.edges[1].label, 'ok');
        expect(parsedFlow.edges[2].label, 'retry');
        expect(parsedFlow.edges[3].dashed, isTrue);

        const seq = '''
sequenceDiagram
  participant U as User
  actor S as Server
  U->>S: request
  S-->>U: response
''';
        final parsedSeq = MermaidCanvasView.debugParse(seq);
        expect(parsedSeq.kind, 'sequence');
        expect(parsedSeq.nodes, hasLength(2));
        expect(parsedSeq.nodes.first.label, 'User');
        expect(parsedSeq.edges, hasLength(2));
        expect(parsedSeq.edges[1].dashed, isTrue);
      },
    );

    test(
      'adversarial edge lines scale linearly and canvas stays <= 8192x8192',
      () {
        double ratio(String Function(int n) build, int baseN) {
          final small = MermaidCanvasView.debugParse(build(baseN)).parseSteps;
          final large = MermaidCanvasView.debugParse(build(baseN * 4))
              .parseSteps;
          return large / small;
        }

        expect(
          ratio((n) => 'flowchart TD\nA${' -- seg' * n}', 1000),
          lessThanOrEqualTo(_kMaxLinearRatio),
        );
        expect(
          ratio((n) => 'flowchart TD\nA ${'-' * n}', 2000),
          lessThanOrEqualTo(_kMaxLinearRatio),
        );
        expect(
          ratio((n) => 'flowchart TD\nA[${'x' * n} --> B', 2000),
          lessThanOrEqualTo(_kMaxLinearRatio),
        );
        expect(
          ratio((n) => 'sequenceDiagram\n${'A${' ' * 16}' * n}', 500),
          lessThanOrEqualTo(_kMaxLinearRatio),
        );

        final wide = StringBuffer('flowchart LR\n');
        final tall = StringBuffer('sequenceDiagram\n');
        for (var i = 0; i < 400; i++) {
          wide.writeln('N$i --> N${i + 1}');
          tall.writeln('P$i->>P${i + 1}: m$i');
        }
        final wideSize = MermaidCanvasView.debugComputeCanvasSize(
          wide.toString(),
        );
        final tallSize = MermaidCanvasView.debugComputeCanvasSize(
          tall.toString(),
        );
        expect(wideSize.width, lessThanOrEqualTo(kMaxMermaidCanvasExtent));
        expect(wideSize.height, lessThanOrEqualTo(kMaxMermaidCanvasExtent));
        expect(tallSize.width, lessThanOrEqualTo(kMaxMermaidCanvasExtent));
        expect(tallSize.height, lessThanOrEqualTo(kMaxMermaidCanvasExtent));
      },
    );
  });

  group('Math AST caps and finite layout guarantees', () {
    testWidgets(
      'caps AST nodes <= 400, matrix cells <= 100, and avoids NaN layout',
      (tester) async {
        String nestedFrac(int depth) => depth <= 0
            ? 'x'
            : r'\frac{' +
                  nestedFrac(depth - 1) +
                  '}{' +
                  nestedFrac(depth - 1) +
                  '}';
        final deepFrac = nestedFrac(10);
        expect(
          MathFolioView.debugCountAstNodes(deepFrac),
          lessThanOrEqualTo(MathFolioView.maxAstNodes),
        );

        final row20 = List<String>.filled(20, 'a').join(' & ');
        final hugeMatrix =
            r'\begin{pmatrix}' +
            List<String>.filled(20, row20).join(r' \\ ') +
            r'\end{pmatrix}';
        expect(
          MathFolioView.debugCountMatrixCells(hugeMatrix),
          lessThanOrEqualTo(MathFolioView.maxMatrixCells),
        );
        expect(
          MathFolioView.debugCountAstNodes(hugeMatrix),
          lessThanOrEqualTo(MathFolioView.maxAstNodes),
        );

        final unclosedMatrices = r'\begin{matrix} x ' * 2000;
        expect(
          MathFolioView.debugCountAstNodes(unclosedMatrices),
          lessThanOrEqualTo(MathFolioView.maxAstNodes),
        );

        await tester.runAsync(() async {
          final file =
              File('assets/fonts/noto-sans-math-regular.ttf').existsSync()
              ? File('assets/fonts/noto-sans-math-regular.ttf')
              : File('apps/bistre_app/assets/fonts/noto-sans-math-regular.ttf');
          await MathFontGate.ensureLoaded(
            source: Future<ByteData>.value(
              ByteData.sublistView(file.readAsBytesSync()),
            ),
          );
          await Future<void>.delayed(Duration.zero);
        });
        await tester.pump();
        final l10n = loadShellCatalogs();
        await tester.pumpWidget(
          Directionality(
            textDirection: TextDirection.ltr,
            child: BistreTheme(
              data: BistreThemeData.warmSepia,
              child: BistreLocalizations(
                controller: l10n,
                child: SingleChildScrollView(
                  child: Column(
                    children: <Widget>[
                      MathFolioView(latex: deepFrac, onCopyLatex: (_) {}),
                      MathFolioView(latex: hugeMatrix, onCopyLatex: (_) {}),
                      MathFolioView(
                        latex: unclosedMatrices,
                        onCopyLatex: (_) {},
                      ),
                      MathFractionBox(
                        numerator: const Text('a'),
                        denominator: const Text('b'),
                        barColor: BistreThemeData.warmSepia.inkPrimary,
                        barHeight: double.nan,
                        gap: double.infinity,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle(const Duration(milliseconds: 250));
        expect(tester.takeException(), isNull);
        for (final el in find.byType(MathFolioView).evaluate()) {
          final sz = el.size!;
          expect(sz.width.isFinite && sz.height.isFinite, isTrue);
        }
        final fracSize = tester.getSize(find.byType(MathFractionBox).last);
        expect(fracSize.width.isFinite && fracSize.height.isFinite, isTrue);
      },
    );
  });

  group('SVG path/polygon caps and non-finite geometry guards', () {
    test(
      'caps polygon vertices and path commands including zero-arg Z floods',
      () {
        final manyVertices = StringBuffer();
        for (var i = 0; i < 5000; i++) {
          manyVertices.write('$i,${i % 10} ');
        }
        final pts = parseSvgPolygonPoints(manyVertices.toString());
        expect(pts.length, kMaxSvgPolygonVertices);

        final zFlood = parseSvgPathData('Z' * 50000);
        expect(debugLastSvgPathCommands, kMaxSvgPathCommands);
        expect(zFlood.getBounds().isFinite, isTrue);

        final lineFlood = StringBuffer('M0 0');
        for (var i = 1; i <= 15000; i++) {
          lineFlood.write(' L$i 1');
        }
        final linePath = parseSvgPathData(lineFlood.toString());
        expect(
          debugLastSvgPathCommands,
          lessThanOrEqualTo(kMaxSvgPathCommands),
        );
        expect(linePath.getBounds().isFinite, isTrue);

        for (final badPath in const <String>[
          'M 1e309 1e309 L 10 10',
          'M 1e308 1e308 l 1e308 1e308',
          'M 1e308 0 S 0 0 1e308 0',
          'M 0 0 A 1e309 1e309 0 0 1 10 10',
        ]) {
          expect(parseSvgPathData(badPath).getBounds().isFinite, isTrue);
        }
      },
    );

    test('SafeSvgPreviewPainter handles non-finite viewBox, canvas size, and 1e309 attributes without throwing', () {
      const badViewBoxes = <String>[
        '<svg viewBox="0 0 Infinity 100"><rect width="10" height="10"/></svg>',
        '<svg viewBox="0 0 -Infinity 100"><rect width="10" height="10"/></svg>',
        '<svg viewBox="NaN 0 100 100"><rect width="10" height="10"/></svg>',
        '<svg viewBox="0 0 0 100"><rect width="10" height="10"/></svg>',
        '<svg viewBox="0 0 -10 -10"><rect width="10" height="10"/></svg>',
        '<svg viewBox="1e309 0 100 100"><rect width="10" height="10"/></svg>',
        '<svg viewBox="1e308 1e308 1e-308 1e-308"><rect width="10" height="10"/></svg>',
      ];
      for (final svg in badViewBoxes) {
        expect(() => _paintSvgSafely(svg), returnsNormally);
      }

      const overflowShapes =
          '<svg viewBox="0 0 100 100">'
          '<rect x="1e309" y="0" width="1e309" height="1e309" rx="1e309" stroke="#111111" stroke-width="1e309"/>'
          '<rect x="1e308" y="0" width="1e308" height="10"/>'
          '<circle cx="1e309" cy="50" r="1e309" stroke="#111111" stroke-width="Infinity"/>'
          '<ellipse cx="50" cy="50" rx="1e308" ry="1e308"/>'
          '<line x1="NaN" y1="Infinity" x2="1e309" y2="-1e309" stroke-width="NaN"/>'
          '<polygon points="0,0 1e309,1e309 10,10" stroke="#111111"/>'
          '<polyline points="0,0 Infinity,NaN 20,20" stroke="#111111"/>'
          '<path d="M 1e309 0 L 10 10 Z" stroke="#111111"/>'
          '</svg>';
      expect(() => _paintSvgSafely(overflowShapes), returnsNormally);

      for (final badSize in const <Size>[
        Size.infinite,
        Size(double.nan, 100),
        Size.zero,
        Size(-10, 100),
      ]) {
        expect(
          () => _paintSvgSafely(
            '<svg viewBox="0 0 100 100"><circle cx="50" cy="50" r="20"/></svg>',
            size: badSize,
          ),
          returnsNormally,
        );
      }
    });
  });
}
