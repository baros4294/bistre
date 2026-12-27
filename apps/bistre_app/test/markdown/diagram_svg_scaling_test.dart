import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/focusable_horizontal_scroller.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_decorations.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/design/theme/lazy_font_gate.dart';
import 'package:bistre_app/features/chat/markdown/code_block_surface.dart';
import 'package:bistre_app/features/chat/markdown/code_wrap_scope.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/markdown/math_folio_view.dart';
import 'package:bistre_app/features/chat/markdown/math_fraction_layout.dart';
import 'package:bistre_app/features/chat/markdown/mermaid_canvas_view.dart';
import 'package:bistre_app/features/chat/markdown/mermaid_diagram_model.dart';
import 'package:bistre_app/features/chat/markdown/render_code_block_surface.dart';
import 'package:bistre_app/features/chat/markdown/svg_preview_painter.dart';
import 'package:bistre_app/features/shell/chrome/command_palette.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_sections.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/settings_fixtures.dart' show seedProjectGateway;
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

Widget _withKeyboardHost(Widget child) => Shortcuts(
  shortcuts: WidgetsApp.defaultShortcuts,
  child: Actions(
    actions: WidgetsApp.defaultActions,
    child: FocusScope(
      autofocus: true,
      child: FocusTraversalGroup(child: child),
    ),
  ),
);

List<SemanticsNode> _collectSemantics(WidgetTester tester) {
  final root =
      tester.binding.renderViews.first.owner?.semanticsOwner?.rootSemanticsNode;
  final out = <SemanticsNode>[];
  void walk(SemanticsNode node) {
    out.add(node);
    node.visitChildren((child) {
      walk(child);
      return true;
    });
  }

  if (root != null) walk(root);
  return out;
}

bool _hasFocusRing(WidgetTester tester, Finder scope) {
  const theme = BistreThemeData.warmSepia;
  return tester
      .widgetList<DecoratedBox>(
        find.descendant(of: scope, matching: find.byType(DecoratedBox)),
      )
      .any((box) {
        final dec = box.decoration;
        if (dec is! BoxDecoration || dec.border is! Border) return false;
        final top = (dec.border! as Border).top;
        return top.width == kDualFocusOuterWidth &&
            top.color == focusRingColor(theme);
      });
}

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
          await LazyFontGate.math.ensureLoaded(
            sources: [
              Future<ByteData>.value(
                ByteData.sublistView(file.readAsBytesSync()),
              ),
            ],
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

  group('non-text content alternatives and keyboard horizontal scrollers', () {
    testWidgets(
      'MermaidCanvasView and SVG preview expose localized image labels',
      (tester) async {
        final handle = tester.ensureSemantics();
        try {
          final l10n = loadShellCatalogs();
          expect(
            extractSvgAccessibleLabel(
              '<svg><title>Flow &amp; Map</title><desc>Details</desc></svg>',
              'fallback',
            ),
            'Flow & Map',
          );
          expect(
            extractSvgAccessibleLabel(
              '<svg><desc>Only description</desc></svg>',
              'fallback',
            ),
            'Only description',
          );
          expect(
            extractSvgAccessibleLabel('<svg><rect/></svg>', 'fallback'),
            'fallback',
          );

          await pumpThemed(
            tester,
            SingleChildScrollView(
              child: MarkdownFolioView(
                markdown: '''
```mermaid
flowchart TD
  A[Start] --> B[End]
```

```svg
<svg viewBox="0 0 100 100"><title>Signal chart</title><rect x="0" y="0" width="50" height="50"/></svg>
```
''',
                onCopyCode: (_) {},
              ),
            ),
            size: const Size(520, 800),
            withOverlay: false,
            settle: true,
          );

          await tester.tap(find.text(l10n.t(L10nKey.chatSvgPreview)));
          await tester.pumpAndSettle();

          final imageLabels = <String>[
            for (final n in _collectSemantics(tester))
              if (n.getSemanticsData().flagsCollection.isImage) n.label,
          ];
          expect(
            imageLabels,
            contains(
              l10n.t(L10nKey.chatMermaidA11ySummary, <String, Object?>{
                'kind': l10n.t(L10nKey.chatMermaidKindFlowchartTd),
                'nodes': 2,
                'edges': 1,
              }),
            ),
          );
          expect(imageLabels, contains('Signal chart'));
        } finally {
          handle.dispose();
        }
      },
    );

    testWidgets('AttachmentViewerModal exposes filename and image semantics', (
      tester,
    ) async {
      final handle = tester.ensureSemantics();
      try {
        final dir = Directory.systemTemp.createTempSync('bistre_a11y_img_');
        addTearDown(() async {
          PaintingBinding.instance.imageCache.clear();
          await tester.runAsync(() async {
            await Future<void>.delayed(Duration.zero);
            if (dir.existsSync()) dir.deleteSync(recursive: true);
          });
        });
        final png = File('${dir.path}${Platform.pathSeparator}diagram.png')
          ..writeAsBytesSync(base64Decode(kTinyPngBase64));
        await tester.runAsync(() async {
          await pumpAttachmentViewer(
            tester,
            ComposerAttachment(
              id: 'img-1',
              name: 'diagram.png',
              mimeType: 'image/png',
              path: png.path,
              sizeBytes: png.lengthSync(),
              isImage: true,
            ),
          );
        });
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(() => Future<void>.delayed(Duration.zero));
          await tester.pump();
          final raw = find.byType(RawImage);
          if (raw.evaluate().isNotEmpty &&
              tester.widget<RawImage>(raw.first).image != null) {
            break;
          }
        }
        final viewerImageLabels = <String>[
          for (final n in _collectSemantics(tester))
            if (n.getSemanticsData().flagsCollection.isImage) n.label,
        ];
        expect(viewerImageLabels, contains('diagram.png'));
      } finally {
        handle.dispose();
      }
    });

    testWidgets(
      'FocusableHorizontalScroller accepts Tab focus only when overflowing and scrolls with Left, Right, Home, and End',
      (tester) async {
        final wideCtrl = ScrollController();
        final narrowCtrl = ScrollController();
        addTearDown(() {
          wideCtrl.dispose();
          narrowCtrl.dispose();
        });

        await pumpThemed(
          tester,
          _withKeyboardHost(
            SizedBox(
              width: 240,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  FocusableHorizontalScroller(
                    controller: narrowCtrl,
                    child: const SizedBox(width: 120, height: 24),
                  ),
                  FocusableHorizontalScroller(
                    controller: wideCtrl,
                    child: const SizedBox(width: 900, height: 24),
                  ),
                ],
              ),
            ),
          ),
          size: const Size(320, 400),
          withOverlay: false,
          settle: true,
        );

        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        expect(
          _hasFocusRing(tester, find.byType(FocusableHorizontalScroller).last),
          isTrue,
        );
        expect(
          _hasFocusRing(tester, find.byType(FocusableHorizontalScroller).first),
          isFalse,
        );

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pumpAndSettle();
        expect(wideCtrl.offset, greaterThan(0));

        await tester.sendKeyEvent(LogicalKeyboardKey.end);
        await tester.pumpAndSettle();
        expect(wideCtrl.offset, closeTo(wideCtrl.position.maxScrollExtent, 1));

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
        await tester.pumpAndSettle();
        expect(wideCtrl.offset, lessThan(wideCtrl.position.maxScrollExtent));

        await tester.sendKeyEvent(LogicalKeyboardKey.home);
        await tester.pumpAndSettle();
        expect(wideCtrl.offset, closeTo(0, 1));
      },
    );

    testWidgets(
      'wide GfmTableCard, MarkdownCodeCard, MermaidCanvasView, and MathFolioView scroll via keyboard',
      (tester) async {
        await tester.runAsync(() async {
          final file =
              File('assets/fonts/noto-sans-math-regular.ttf').existsSync()
              ? File('assets/fonts/noto-sans-math-regular.ttf')
              : File('apps/bistre_app/assets/fonts/noto-sans-math-regular.ttf');
          await LazyFontGate.math.ensureLoaded(
            sources: [
              Future<ByteData>.value(
                ByteData.sublistView(file.readAsBytesSync()),
              ),
            ],
          );
          await Future<void>.delayed(Duration.zero);
        });
        await tester.pump();

        final overrides = CodeWrapOverrides();
        addTearDown(overrides.dispose);
        final wideLine = 'final longIdentifier = "${'x' * 120}";';
        await pumpThemed(
          tester,
          _withKeyboardHost(
            CodeWrapScope(
              wrapByDefault: false,
              overrides: overrides,
              child: SingleChildScrollView(
                child: SizedBox(
                  width: 320,
                  child: MarkdownFolioView(
                    markdown:
                        '''
| ColA | ColB | ColC | ColD | ColE |
| - | - | - | - | - |
| LongValueAlpha12345 | LongValueBeta12345 | LongValueGamma12345 | LongValueDelta12345 | LongValueEpsilon12345 |

```dart
$wideLine
```

```mermaid
flowchart LR
  A[First Node] --> B[Second Node] --> C[Third Node] --> D[Fourth Node] --> E[Fifth Node]
```

\$\$a_1 + a_2 + a_3 + a_4 + a_5 + a_6 + a_7 + a_8 + a_9 + a_{10} + a_{11} + a_{12} + a_{13} + a_{14} + a_{15}\$\$
''',
                    onCopyCode: (_) {},
                  ),
                ),
              ),
            ),
          ),
          size: const Size(320, 900),
          withOverlay: false,
          settle: true,
        );

        final scrollers = find.byType(FocusableHorizontalScroller);
        expect(scrollers, findsNWidgets(3));
        for (var i = 0; i < 3; i++) {
          final scroller = scrollers.at(i);
          final focusNode = tester
              .widget<FocusableActionDetector>(
                find.descendant(
                  of: scroller,
                  matching: find.byType(FocusableActionDetector),
                ),
              )
              .focusNode!;
          expect(focusNode.canRequestFocus, isTrue);
          focusNode.requestFocus();
          await tester.pump();
          await tester.sendKeyEvent(LogicalKeyboardKey.end);
          await tester.pumpAndSettle();
          final scrollView = tester.widget<SingleChildScrollView>(
            find.descendant(
              of: scroller,
              matching: find.byType(SingleChildScrollView),
            ),
          );
          expect(scrollView.controller!.offset, greaterThan(0));
        }
        final codeSurface = find.byType(CodeBlockSurface);
        expect(codeSurface, findsOneWidget);
        final codeFocusNode = tester
            .widget<FocusableActionDetector>(
              find.descendant(
                of: codeSurface,
                matching: find.byType(FocusableActionDetector),
              ),
            )
            .focusNode!;
        expect(codeFocusNode.canRequestFocus, isTrue);
        codeFocusNode.requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.end);
        await tester.pumpAndSettle();
        final codeRo = tester.renderObject<RenderCodeBlockSurface>(
          find.byType(CodeBlockRenderSurface),
        );
        expect(codeRo.debugScrollOffsetX(), greaterThan(0));
      },
    );
  });

  testWidgets('Sidebar and CommandPalette visual headings expose isHeader', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    final gw = seedProjectGateway().$1;
    final pinned = gw.seedThread(
      title: 'Pinned thread',
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    gw.threads[gw.threads.indexOf(pinned)] = EngineThread(
      id: pinned.id,
      workspaceId: pinned.workspaceId,
      title: pinned.title,
      mode: pinned.mode,
      createdAtMs: pinned.createdAtMs,
      updatedAtMs: pinned.updatedAtMs,
      isPinned: true,
    );
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });
    await ctrl.lifecycleController.bootstrap(
      '/tmp/bistre_sidebar_palette_headers',
    );
    await ctrl.submitPassage('Pinned reply check');
    if (ctrl.visibleBranchNodes.isNotEmpty) {
      await ctrl.threadBranchController.togglePinNode(
        ctrl.visibleBranchNodes.first.id,
      );
    }
    final l10n = loadShellCatalogs();
    Finder ink(String s) =>
        find.byWidgetPredicate((w) => w is InkText && w.data == s);
    bool isHdr(Finder f) =>
        tester.getSemantics(f).getSemanticsData().flagsCollection.isHeader;
    try {
      await pumpFresh(
        tester,
        ListenableBuilder(
          listenable: ctrl,
          builder: (_, _) =>
              FolioSidebar(controller: ctrl, onSelectThreadComplete: () {}),
        ),
        size: const Size(320, 900),
        settle: true,
      );
      expect(isHdr(ink(l10n.t(L10nKey.appTitle))), isTrue);
      expect(isHdr(ink(l10n.t(L10nKey.sidebarGroupToday))), isTrue);

      ctrl.setSidebarTab(SidebarTab.pinned);
      await tester.pumpAndSettle();
      expect(
        isHdr(
          find.descendant(
            of: find.byType(SidebarPinnedList),
            matching: ink(l10n.t(L10nKey.sidebarTabChat)),
          ),
        ),
        isTrue,
      );
      expect(
        isHdr(
          find.descendant(
            of: find.byType(SidebarPinnedList),
            matching: ink(l10n.t(L10nKey.chatPinnedRepliesTitle)),
          ),
        ),
        isTrue,
      );

      await pumpFresh(
        tester,
        CommandPalette(
          controller: ctrl,
          onTriggerFindInChat: () {},
          onTriggerSearch: () {},
          onToggleSidebar: () {},
        ),
        size: const Size(960, 720),
        settle: true,
      );
      expect(isHdr(ink(l10n.t(L10nKey.paletteSectionActions))), isTrue);
    } finally {
      handle.dispose();
    }
  });
}
