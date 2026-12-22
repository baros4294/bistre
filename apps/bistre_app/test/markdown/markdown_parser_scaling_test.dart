import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show Tristate;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_interactive.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/design/theme/math_font_gate.dart';
import 'package:bistre_app/features/chat/markdown/code_syntax_highlighter.dart';
import 'package:bistre_app/features/chat/markdown/markdown_block_parser.dart';
import 'package:bistre_app/features/chat/markdown/markdown_cards.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/markdown/markdown_inline_parser.dart';
import 'package:bistre_app/features/chat/markdown/markdown_streaming_fast_paths.dart';
import 'package:bistre_app/features/chat/markdown/math_folio_view.dart';
import 'package:bistre_app/features/chat/markdown/math_fraction_layout.dart';
import 'package:bistre_app/features/chat/markdown/math_spoken_semantics.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/studio/runs_dock_panel.dart';
import 'package:bistre_app/features/studio/studio_overview_sections.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/settings_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

bool _mathFontLoaded = false;

Future<void> _ensureMathFont(WidgetTester tester) async {
  if (_mathFontLoaded) return;
  await tester.runAsync(() async {
    final file = File('assets/fonts/noto-sans-math-regular.ttf').existsSync()
        ? File('assets/fonts/noto-sans-math-regular.ttf')
        : File('apps/bistre_app/assets/fonts/noto-sans-math-regular.ttf');
    await MathFontGate.ensureLoaded(
      source: Future<ByteData>.value(
        ByteData.sublistView(file.readAsBytesSync()),
      ),
    );
  });
  _mathFontLoaded = true;
}

const double _kMaxLinearRatio = 6.0;

List<String> _spanSignatures(List<MdSpanBlock> blocks) => <String>[
  for (final b in blocks)
    '${b.content.kind.name}:${b.start}:${b.end}:${b.content.raw}:${b.content.meta}',
];

double _inlineWorkRatio(String Function(int n) build, int baseN) {
  parseMarkdownInlines(build(baseN));
  final small = debugLastInlineParseWorkSteps;
  parseMarkdownInlines(build(baseN * 4));
  final large = debugLastInlineParseWorkSteps;
  return large / small;
}

double _blockWorkRatio(String Function(int n) build, int baseN) {
  parseMarkdownSpanBlocks(build(baseN));
  final small = debugLastBlockParseWorkSteps;
  parseMarkdownSpanBlocks(build(baseN * 4));
  final large = debugLastBlockParseWorkSteps;
  return large / small;
}

void main() {
  group('inline adversarial scaling', () {
    test(
      'unclosed angle brackets and HTML comments scale linearly at 64 KiB',
      () {
        final anglePayload = '<' * 50000;
        final angleNodes = parseMarkdownInlines(anglePayload);
        expect(angleNodes.whereType<MdText>().single.text.length, 50000);
        expect(
          _inlineWorkRatio((n) => '<' * n, 4000),
          lessThanOrEqualTo(_kMaxLinearRatio),
        );

        final commentPayload = 'x ${'<!-- ' * 8000}';
        final commentNodes = parseMarkdownInlines(commentPayload);
        expect(commentNodes, isNotEmpty);
        expect(
          _inlineWorkRatio((n) => 'x ${'<!-- ' * n}', 2000),
          lessThanOrEqualTo(_kMaxLinearRatio),
        );

        final unclosedTagPayload = '<b>' * 16000;
        expect(parseMarkdownInlines(unclosedTagPayload), isNotEmpty);
        expect(
          _inlineWorkRatio((n) => '<b>' * n, 2000),
          lessThanOrEqualTo(_kMaxLinearRatio),
        );
      },
    );

    test(
      'unclosed dollar math, brackets, backticks, and bare URLs scale linearly',
      () {
        final dollarPayload = 'a \$ ' * 20000;
        expect(parseMarkdownInlines(dollarPayload), isNotEmpty);
        expect(
          _inlineWorkRatio((n) => 'a \$ ' * n, 4000),
          lessThanOrEqualTo(_kMaxLinearRatio),
        );
        expect(
          _inlineWorkRatio((n) => 'a \$\$ ' * n, 2000),
          lessThanOrEqualTo(_kMaxLinearRatio),
        );
        expect(
          _inlineWorkRatio((n) => r'a \( ' * n, 2000),
          lessThanOrEqualTo(_kMaxLinearRatio),
        );
        expect(
          _inlineWorkRatio((n) => '[' * n, 4000),
          lessThanOrEqualTo(_kMaxLinearRatio),
        );
        expect(
          _inlineWorkRatio((n) => '[a](b' * n, 2000),
          lessThanOrEqualTo(_kMaxLinearRatio),
        );
        expect(
          _inlineWorkRatio((n) => 'https://example.test/${')' * n}', 2000),
          lessThanOrEqualTo(_kMaxLinearRatio),
        );

        final stabilized = stabilizeStreamingTail(r'$1 ' * 15000);
        expect(stabilized.length, 45000);
      },
    );

    test(
      'emphasis delimiter bombs scale linearly without quadratic splicing',
      () {
        expect(parseMarkdownInlines('*a ' * 15000), isNotEmpty);
        expect(
          _inlineWorkRatio((n) => '*a ' * n, 3000),
          lessThanOrEqualTo(_kMaxLinearRatio),
        );
        expect(parseMarkdownInlines('_a *b ' * 8000), isNotEmpty);
        expect(
          _inlineWorkRatio((n) => '_a *b ' * n, 2000),
          lessThanOrEqualTo(_kMaxLinearRatio),
        );

        final matched = parseMarkdownInlines('*a* ' * 15000);
        expect(matched.whereType<MdEmphasis>(), hasLength(15000));
        expect(
          _inlineWorkRatio((n) => '*a* ' * n, 2000),
          lessThanOrEqualTo(_kMaxLinearRatio),
        );
        expect(
          _inlineWorkRatio((n) => 'a**a a*a ' * n, 1500),
          lessThanOrEqualTo(_kMaxLinearRatio),
        );
      },
    );
  });

  group('block, table, list, and syntax highlighter scaling', () {
    test('unclosed details and HTML comment blocks scale linearly', () {
      final detailsPayload = '<details>\n' * 4000;
      final detailsParsed = parseMarkdownBlocksWithBoundary(detailsPayload);
      expect(detailsParsed.blocks, hasLength(1));
      expect(
        _blockWorkRatio((n) => '<details>\n' * n, 1000),
        lessThanOrEqualTo(_kMaxLinearRatio),
      );

      final commentBlock = '<!-- \n' * 8000;
      final commentParsed = parseMarkdownBlocksWithBoundary(commentBlock);
      expect(commentParsed.blocks, isEmpty);
      expect(
        _blockWorkRatio((n) => '<!-- \n' * n, 2000),
        lessThanOrEqualTo(_kMaxLinearRatio),
      );
    });

    test('GFM tables enforce hard column, row, and cell caps linearly', () {
      final wideRow = '|a' * 5000;
      final wideSep = '|-' * 5000;
      final wideParsed = parseMarkdownBlocksWithBoundary(
        '$wideRow\n$wideSep\n',
      );
      expect(wideParsed.blocks.whereType<MdTable>(), isEmpty);
      expect(
        splitGfmTableRow(wideRow).length,
        lessThanOrEqualTo(kMaxGfmTableColumns + 1),
      );
      expect(
        _blockWorkRatio((n) => '${'|a' * n}\n${'|-' * n}\n', 1000),
        lessThanOrEqualTo(_kMaxLinearRatio),
      );

      String buildTallTable(int rows) =>
          '| A | B |\n| --- | --- |\n${'| 1 | 2 |\n' * rows}';
      final tallParsed = parseMarkdownBlocksWithBoundary(buildTallTable(5000));
      final tallTable = tallParsed.blocks.whereType<MdTable>().single;
      expect(tallTable.headers, hasLength(2));
      expect(tallTable.rows.length, lessThanOrEqualTo(kMaxGfmTableRows));
      expect(
        tallTable.rows.length * tallTable.headers.length,
        lessThanOrEqualTo(kMaxGfmTableCells),
      );
      expect(
        _blockWorkRatio(buildTallTable, 1000),
        lessThanOrEqualTo(_kMaxLinearRatio),
      );

      final cols32 = '|c' * 32;
      final sep32 = '|-' * 32;
      final wideCellTable = parseMarkdownBlocksWithBoundary(
        '$cols32|\n$sep32|\n${'$cols32|\n' * 200}',
      ).blocks.whereType<MdTable>().single;
      expect(
        wideCellTable.rows.length * wideCellTable.headers.length,
        lessThanOrEqualTo(kMaxGfmTableCells),
      );
    });

    test('list blank-line lookahead bombs scale linearly', () {
      String buildBlankContinuation(int blanks) => '- a\n${'\n' * blanks}  b\n';
      final parsed = parseMarkdownBlocksWithBoundary(
        buildBlankContinuation(5000),
      );
      final list = parsed.blocks.whereType<MdList>().single;
      expect(list.tight, isFalse);
      expect(list.items.single.blocks, hasLength(2));
      expect(
        _blockWorkRatio(buildBlankContinuation, 1000),
        lessThanOrEqualTo(_kMaxLinearRatio),
      );

      String buildLooseSibling(int blanks) => '- a\n${'\n' * blanks}- b\n';
      final siblingList = parseMarkdownBlocksWithBoundary(
        buildLooseSibling(5000),
      ).blocks.whereType<MdList>().single;
      expect(siblingList.items, hasLength(2));
      expect(
        _blockWorkRatio(buildLooseSibling, 1000),
        lessThanOrEqualTo(_kMaxLinearRatio),
      );
    });

    test('syntax highlighter handles unclosed block comments and escaped quotes linearly', () {
      clearSyntaxHighlightCaches();
      const theme = BistreThemeData.warmSepia;

      int highlightWork(String src) {
        highlightCodeSpans(src, theme, language: 'rust', cacheResult: false);
        return debugLastHighlightWorkSteps;
      }

      final blockComment = '/* ' * 20000;
      final span = highlightCodeSpans(
        blockComment,
        theme,
        language: 'rust',
        cacheResult: false,
      );
      expect(span.toPlainText(), blockComment);
      final cSmall = highlightWork('/* ' * 4000);
      final cLarge = highlightWork('/* ' * 16000);
      expect(cLarge / cSmall, lessThanOrEqualTo(_kMaxLinearRatio));

      final quotePayload = r'\" ' * 20000;
      final qSpan = highlightCodeSpans(
        quotePayload,
        theme,
        language: 'rust',
        cacheResult: false,
      );
      expect(qSpan.toPlainText(), quotePayload);
      final qSmall = highlightWork(r'\" ' * 4000);
      final qLarge = highlightWork(r'\" ' * 16000);
      expect(qLarge / qSmall, lessThanOrEqualTo(_kMaxLinearRatio));
      clearSyntaxHighlightCaches();
    });
  });

  group('incremental streaming boundary and linearity invariants', () {
    test('double-blank indented code, double-blank loose list, and mid-doc CRLF edits match one-shot parse', () {
      const boundaryDocs = <String>[
        '    indented1\n\n\n    indented2\n\nTail paragraph.\n',
        '- item1\n\n\n- item2\n\nTrailing paragraph.\n',
      ];
      for (final doc in boundaryDocs) {
        final parser = IncrementalMarkdownParser();
        var version = 0;
        var last = const <MdSpanBlock>[];
        for (var i = 0; i < doc.length; i += 5) {
          final end = (i + 5).clamp(0, doc.length);
          last = parser.appendDelta(
            streamId: 'boundary',
            version: ++version,
            delta: doc.substring(i, end),
          );
        }
        expect(
          _spanSignatures(last),
          _spanSignatures(parseMarkdownSpanBlocks(doc).spans),
        );
      }

      final crlfBoundary = IncrementalMarkdownParser();
      crlfBoundary.updateStream(
        streamId: 'crlf',
        version: 1,
        text: '# Heading\rBody',
      );
      const afterLfInsert = '# Heading\r\nBody';
      final splitRes = crlfBoundary.updateStream(
        streamId: 'crlf',
        version: 2,
        text: afterLfInsert,
      );
      expect(
        _spanSignatures(splitRes),
        _spanSignatures(parseMarkdownSpanBlocks(afterLfInsert).spans),
      );

      final midEdit = IncrementalMarkdownParser();
      midEdit.updateStream(
        streamId: 'mid',
        version: 1,
        text: '# Title\r\n\r\nBody paragraph',
      );
      const inserted = '# Ti\r\ntle\r\n\r\nBody paragraph extended';
      final editedRes = midEdit.updateStream(
        streamId: 'mid',
        version: 2,
        text: inserted,
      );
      expect(
        _spanSignatures(editedRes),
        _spanSignatures(parseMarkdownSpanBlocks(inserted).spans),
      );
    });

    test(
      '64 KiB streaming appends scale linearly and respect parser cache caps',
      () {
        int runAppendStream(int blocks) {
          final parser = IncrementalMarkdownParser();
          const body =
              'Paragraph with [link](https://example.test) and `code`.\n\n';
          for (var i = 1; i <= blocks; i++) {
            parser.appendDelta(
              streamId: 'scale',
              version: i,
              delta: '$i: $body',
            );
          }
          expect(parser.caches.totalEntries, lessThanOrEqualTo(2048));
          return parser.debugTotalWorkSteps;
        }

        final smallWork = runAppendStream(300);
        final largeWork = runAppendStream(1200);
        expect(largeWork / smallWork, lessThanOrEqualTo(_kMaxLinearRatio));

        int runUpdateStream(int blocks) {
          final parser = IncrementalMarkdownParser();
          final buf = StringBuffer();
          const body = 'Streamed paragraph block with **bold** text.\n\n';
          for (var i = 1; i <= blocks; i++) {
            buf.write('$i: $body');
            parser.updateStream(
              streamId: 'full',
              version: i,
              text: buf.toString(),
            );
          }
          expect(parser.caches.totalEntries, lessThanOrEqualTo(2048));
          return parser.debugTotalWorkSteps;
        }

        final uSmall = runUpdateStream(300);
        final uLarge = runUpdateStream(1200);
        expect(uLarge / uSmall, lessThanOrEqualTo(_kMaxLinearRatio));
      },
    );
  });

  group('math AST spoken semantics serialization and bounds', () {
    BistreLocalizationController catalogFor(String locale) =>
        loadShellCatalogs()..setLocale(locale);

    test('serializes fractions, roots, scripts, symbols, and matrices in en, vi, ar', () {
      final en = catalogFor('en');
      final vi = catalogFor('vi');
      final ar = catalogFor('ar');

      expect(
        MathFolioView.renderInlineSpoken(r'x^2 + \sqrt{\frac{a}{b}}', en),
        'x squared plus square root of a over b',
      );
      expect(
        MathFolioView.renderInlineSpoken(r'y^3 - z^n + a_i', en),
        'y cubed minus z to the power of n plus a subscript i',
      );
      expect(
        MathFolioView.renderInlineSpoken(r'x_i^2', en),
        'x subscript i, to the power of 2',
      );
      expect(
        MathFolioView.renderInlineSpoken(
          r'\alpha \leq \beta \implies \infty',
          en,
        ),
        'alpha less than or equal to beta implies infinity',
      );
      expect(
        MathFolioView.renderInlineSpoken(r'\sqrt{c^2 + 1}', en),
        'square root of c squared plus 1, end root',
      );
      expect(
        MathFolioView.renderInlineSpoken(r'\frac{\frac{a}{b}}{c}', en),
        'fraction, a over b over c, end fraction',
      );

      const matrixTex = r'\begin{pmatrix} a & b \\ c & d \end{pmatrix}';
      expect(
        MathFolioView.renderInlineSpoken(matrixTex, en),
        '2 by 2 matrix: row 1: a, b; row 2: c, d',
      );
      expect(
        MathFolioView.renderInlineSpoken(matrixTex, vi),
        'ma trận 2 nhân 2: hàng 1: a, b; hàng 2: c, d',
      );
      expect(
        MathFolioView.renderInlineSpoken(matrixTex, ar),
        'مصفوفة 2 في 2: صف 1: a, b; صف 2: c, d',
      );
      expect(MathFolioView.renderInlineSpoken(r'\frac{a}{b}', vi), 'a trên b');
      expect(
        MathFolioView.renderInlineSpoken(r'\sqrt{x}', vi),
        'căn bậc hai của x',
      );
      expect(
        MathFolioView.renderInlineSpoken(r'x_i^n', vi),
        'x chỉ số dưới i, mũ n',
      );
      expect(MathFolioView.renderInlineSpoken(r'\frac{a}{b}', ar), 'a على b');
      expect(
        MathFolioView.renderInlineSpoken(r'\sqrt{x}', ar),
        'الجذر التربيعي لـ x',
      );
      expect(
        MathFolioView.renderInlineSpoken(r'x_i^n', ar),
        'x مؤشر سفلي i، أس n',
      );
    });

    test('localizes math symbol overrides and uppercase Greek letters in ar and vi', () {
      final en = catalogFor('en');
      final ar = catalogFor('ar');
      final vi = catalogFor('vi');

      const nodes = <MathNode>[MathTextNode('∫ Γ + Δ ≤ ∞ ⇒ ∀ x ∈ ℝ')];
      expect(
        serializeMathAstToSpoken(nodes, en),
        'integral capital gamma plus capital delta less than or equal to infinity implies for all x element of real numbers',
      );
      final arSpoken = serializeMathAstToSpoken(nodes, ar);
      expect(arSpoken, contains('تكامل'));
      expect(arSpoken, contains('gamma كبير'));
      expect(arSpoken, contains('delta كبير'));
      expect(arSpoken, contains('أصغر من أو يساوي'));
      expect(arSpoken, contains('ما لا نهاية'));
      expect(arSpoken, contains('يستلزم'));
      expect(arSpoken, contains('لكل'));
      expect(arSpoken, contains('ينتمي إلى'));
      expect(arSpoken, contains('الأعداد الحقيقية'));
      expect(arSpoken, isNot(contains('capital')));
      expect(arSpoken, isNot(contains('integral')));

      final viSpoken = serializeMathAstToSpoken(nodes, vi);
      expect(viSpoken, contains('tích phân'));
      expect(viSpoken, contains('gamma viết hoa'));
      expect(viSpoken, contains('delta viết hoa'));
      expect(viSpoken, contains('nhỏ hơn hoặc bằng'));
      expect(viSpoken, contains('vô cực'));
      expect(viSpoken, contains('suy ra'));
      expect(viSpoken, contains('với mọi'));
      expect(viSpoken, contains('thuộc'));
      expect(viSpoken, contains('số thực'));
      expect(viSpoken, isNot(contains('capital')));
      expect(viSpoken, isNot(contains('integral')));
    });

    test('enforces depth, AST node, matrix cell caps and empty fallback', () {
      final en = catalogFor('en');

      expect(
        serializeMathAstToSpoken(const <MathNode>[], en),
        en.t(L10nKey.chatMathSpokenFormulaFallback),
      );

      List<MathNode> deep = const <MathNode>[MathTextNode('x')];
      for (var i = 0; i < kMaxMathSpokenDepth + 8; i++) {
        deep = <MathNode>[
          MathFracNode(const <MathNode>[MathTextNode('1')], deep),
        ];
      }
      final deepSpoken = serializeMathAstToSpoken(deep, en);
      expect(deepSpoken, isNotEmpty);
      expect(deepSpoken, contains('over'));

      final wideNodes = List<MathNode>.generate(
        kMaxMathAstNodes + 50,
        (i) => MathTextNode('v$i'),
      );
      final wideSpoken = serializeMathAstToSpoken(wideNodes, en);
      expect(wideSpoken, contains('v0'));
      expect(wideSpoken, isNot(contains('v${kMaxMathAstNodes + 49}')));

      final bigRows = List<List<List<MathNode>>>.generate(
        20,
        (r) => List<List<MathNode>>.generate(
          10,
          (c) => <MathNode>[MathTextNode('m${r}_$c')],
        ),
      );
      final matrixSpoken = serializeMathAstToSpoken(<MathNode>[
        MathMatrixNode(bigRows),
      ], en);
      expect(matrixSpoken, contains('10 by 10 matrix'));
      expect(matrixSpoken, isNot(contains('m15_0')));
    });
  });

  group('MathFolioView and MdInlineMath spoken semantics', () {
    List<String> collectLabels(SemanticsNode root) {
      final labels = <String>[];
      void walk(SemanticsNode node) {
        final text = node.label.trim();
        if (text.isNotEmpty) labels.add(text);
        node.visitChildren((child) {
          walk(child);
          return true;
        });
      }

      walk(root);
      return labels;
    }

    testWidgets(
      'display mode exposes spoken label with excludeSemantics and keeps Copy LaTeX separate',
      (tester) async {
        await _ensureMathFont(tester);
        final handle = tester.ensureSemantics();
        try {
          String? copied;
          final l10n = await pumpThemed(
            tester,
            MathFolioView(
              latex: r'x^2 + \sqrt{\frac{a}{b}}',
              onCopyLatex: (v) => copied = v,
            ),
            withOverlay: false,
          );

          final labels = collectLabels(
            tester.getSemantics(find.byType(MathFolioView)),
          );
          expect(labels, contains('x squared plus square root of a over b'));
          expect(labels, isNot(contains('√')));
          expect(labels, isNot(contains('a')));

          final copyFinder = find.byType(BistreIconButton);
          final copyLabel = l10n.t(L10nKey.chatMathCopyLatex);
          final copyNode = tester.getSemantics(
            find.descendant(
              of: copyFinder,
              matching: find.bySemanticsLabel(copyLabel),
            ),
          );
          expect(copyNode.label, copyLabel);
          expect(copyNode.getSemanticsData().flagsCollection.isButton, isTrue);

          await tester.tap(copyFinder);
          await tester.pump();
          expect(copied, r'x^2 + \sqrt{\frac{a}{b}}');
          await tester.pump(const Duration(milliseconds: 1500));
        } finally {
          handle.dispose();
        }
      },
    );

    testWidgets(
      'inline MathFolioView and MdInlineMath expose localized spoken labels in en, vi, and ar',
      (tester) async {
        await _ensureMathFont(tester);
        final handle = tester.ensureSemantics();
        try {
          for (final (locale, fracLabel, inlineLabel)
              in const <(String, String, String)>[
                ('en', 'a over b', 'x squared plus a subscript i'),
                ('vi', 'a trên b', 'x bình phương cộng a chỉ số dưới i'),
                ('ar', 'a على b', 'x تربيع زائد a مؤشر سفلي i'),
              ]) {
            await pumpThemed(
              tester,
              Column(
                children: <Widget>[
                  MathFolioView(
                    latex: r'\frac{a}{b}',
                    displayMode: false,
                    onCopyLatex: (_) {},
                  ),
                  MarkdownFolioView(
                    markdown: r'Formula $x^2 + a_i$ inside prose.',
                    onCopyCode: (_) {},
                  ),
                ],
              ),
              locale: locale,
              withOverlay: false,
            );

            final inlineMathNode = tester.getSemantics(
              find.byType(MathFolioView),
            );
            expect(inlineMathNode.label, fracLabel);
            expect(inlineMathNode.childrenCount, 0);

            final richText = tester.widget<Text>(
              find.descendant(
                of: find.byType(InlineRichText),
                matching: find.byType(Text),
              ),
            );
            final mathSpan = (richText.textSpan! as TextSpan).children!
                .whereType<TextSpan>()
                .firstWhere((s) => s.semanticsLabel != null);
            expect(mathSpan.semanticsLabel, inlineLabel);

            final proseLabels = collectLabels(
              tester.getSemantics(find.byType(InlineRichText)),
            ).join(' ');
            expect(proseLabels, contains(inlineLabel));
          }
        } finally {
          handle.dispose();
        }
      },
    );

    testWidgets(
      'MathFolioView exposes bounded non-empty semantics for pathological nested LaTeX',
      (tester) async {
        await _ensureMathFont(tester);
        final handle = tester.ensureSemantics();
        try {
          final deepFrac =
              '${List<String>.filled(40, r'\frac{1}{').join()}x${List<String>.filled(40, '}').join()}';
          await pumpThemed(
            tester,
            MathFolioView(latex: deepFrac, onCopyLatex: (_) {}),
            withOverlay: false,
          );
          final labels = collectLabels(
            tester.getSemantics(find.byType(MathFolioView)),
          );
          expect(labels.any((l) => l.contains('over')), isTrue);
          expect(tester.takeException(), isNull);
        } finally {
          handle.dispose();
        }
      },
    );
  });

  testWidgets(
    'RunsDockPanel and StudioGoalSection expose header semantics cleanly',
    (tester) async {
      final handle = tester.ensureSemantics();
      final gw = wireShareCodeGateway();
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.bootstrap('/tmp/bistre_studio_headers');
      final l10n = loadShellCatalogs();
      Finder ink(String s) =>
          find.byWidgetPredicate((w) => w is InkText && w.data == s);
      try {
        await pumpFresh(
          tester,
          RunsDockPanel(controller: ctrl),
          size: const Size(360, 900),
          settle: true,
        );
        expect(
          tester
              .getSemantics(ink(l10n.t(L10nKey.studioTitle)))
              .getSemanticsData()
              .flagsCollection
              .isHeader,
          isTrue,
        );

        final nextReqTitle = l10n.t(L10nKey.studioTabPrompt);
        final sectionBtn = find.ancestor(
          of: ink(nextReqTitle),
          matching: find.byType(PressableArea),
        );
        final collapsed = tester.getSemantics(sectionBtn).getSemanticsData();
        expect(collapsed.flagsCollection.isHeader, isTrue);
        expect(collapsed.flagsCollection.isButton, isTrue);
        expect(collapsed.flagsCollection.isExpanded, Tristate.isFalse);
        expect(collapsed.label, nextReqTitle);

        await tester.tap(sectionBtn);
        await tester.pumpAndSettle();
        final expanded = tester.getSemantics(sectionBtn).getSemanticsData();
        expect(expanded.flagsCollection.isHeader, isTrue);
        expect(expanded.flagsCollection.isExpanded, Tristate.isTrue);
        expect(expanded.label, nextReqTitle);

        await pumpFresh(
          tester,
          StudioGoalSection(
            goal: const EngineThreadGoal(
              objective: 'Ship heading semantics',
              completed: false,
              checkCount: 1,
              updatedAtMs: 1000,
            ),
            onClear: () {},
          ),
          size: const Size(360, 400),
          settle: true,
        );
        expect(
          tester
              .getSemantics(ink(l10n.t(L10nKey.studioSectionGoals)))
              .getSemanticsData()
              .flagsCollection
              .isHeader,
          isTrue,
        );
      } finally {
        handle.dispose();
      }
    },
  );
}
