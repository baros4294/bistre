import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/overlays/context_menu.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/streaming_frame_scheduler.dart';
import 'package:bistre_app/features/chat/markdown/code_chunk_controller.dart';
import 'package:bistre_app/features/chat/markdown/code_syntax_highlighter.dart';
import 'package:bistre_app/features/chat/markdown/code_wrap_scope.dart';
import 'package:bistre_app/features/chat/markdown/markdown_block_parser.dart';
import 'package:bistre_app/features/chat/markdown/markdown_cards.dart';
import 'package:bistre_app/features/chat/markdown/markdown_code_card.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/markdown/markdown_inline_parser.dart';
import 'package:bistre_app/features/chat/markdown/markdown_streaming.dart';
import 'package:bistre_app/features/chat/markdown/markdown_streaming_fast_paths.dart';
import 'package:bistre_app/features/chat/markdown/svg_preview_painter.dart';
import 'package:bistre_app/features/chat/overlays/floating_voice_pill.dart';
import 'package:bistre_app/features/shell/chrome/tab_switcher_modal.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

/// Streaming Markdown regressions (Spec 08 "Code Fences"): line chunking, shell reuse,
/// parse cache bounds, incremental AST parity, tail stabilization, and 120 Hz pacing.
void main() {
  late BistreLocalizationController l10n;
  late CodeWrapOverrides overrides;

  setUp(() {
    l10n = loadShellCatalogs();
    overrides = CodeWrapOverrides();
  });
  tearDown(() => overrides.dispose());

  Widget host(
    String markdown, {
    BistreThemeData theme = BistreThemeData.warmSepia,
    bool foldCodeBlocks = false,
    ValueChanged<String>? onCopyCode,
    void Function(String, String)? onSaveCode,
  }) => BistreLocalizations(
    controller: l10n,
    child: Directionality(
      textDirection: l10n.textDirection,
      child: BistreTheme(
        data: theme,
        child: CodeWrapScope(
          wrapByDefault: false,
          overrides: overrides,
          child: SingleChildScrollView(
            child: MarkdownFolioView(
              markdown: markdown,
              foldCodeBlocks: foldCodeBlocks,
              onCopyCode: onCopyCode ?? (_) {},
              onSaveCode: onSaveCode,
            ),
          ),
        ),
      ),
    ),
  );

  Finder hScroll() => find.byWidgetPredicate(
    (w) => w is SingleChildScrollView && w.scrollDirection == Axis.horizontal,
  );
  Finder codeParagraphs() =>
      find.descendant(of: hScroll(), matching: find.byType(RichText));
  Finder btn(L10nKey key) => find.byWidgetPredicate(
    (w) => w is BistreIconButton && w.semanticsLabel == l10n.t(key),
  );
  String codeOf(String body) => '```rust\n$body';
  String codeHeader(String lang, int count) => l10n.t(
    L10nKey.chatCodeHeader,
    <String, Object?>{'language': lang, 'count': count},
  );

  group('streaming code fences & cached card shell', () {
    testWidgets('long fences render as exact line chunks', (tester) async {
      final code = List<String>.generate(
        100,
        (i) => 'let v$i = $i;',
      ).join('\n');
      await tester.pumpWidget(host('${codeOf(code)}\n```\n'));
      final chunks = tester.widgetList<RichText>(codeParagraphs()).toList();
      expect(chunks, hasLength((100 / kCodeChunkLines).ceil()));
      expect(chunks.map((c) => c.text.toPlainText()).join('\n'), code);
      expect(tester.takeException(), isNull);
    });

    testWidgets('finished chunks are reused while the fence streams', (
      tester,
    ) async {
      final buf = StringBuffer();
      for (var i = 0; i < kCodeChunkLines + 4; i++) {
        buf.write('let v$i = $i;\n');
      }
      await tester.pumpWidget(host(codeOf(buf.toString())));
      final firstBefore = tester.widgetList<RichText>(codeParagraphs()).first;
      final paragraphBefore = tester.renderObject(codeParagraphs().first);

      buf.write('let grown = 1;\n');
      await tester.pumpWidget(host(codeOf(buf.toString())));
      final firstAfter = tester.widgetList<RichText>(codeParagraphs()).first;
      expect(identical(firstBefore, firstAfter), isTrue);
      expect(
        identical(paragraphBefore, tester.renderObject(codeParagraphs().first)),
        isTrue,
      );
      expect(
        tester.widgetList<RichText>(codeParagraphs()).last.text.toPlainText(),
        contains('let grown = 1;'),
      );
    });

    test('CodeChunkController.syncFromRope performs zero resets across 220 monotonic rope deltas', () {
      const theme = BistreThemeData.warmSepia;
      final acc = ChunkedTextAccumulator();
      final otherAcc = ChunkedTextAccumulator()..append('let other = 0;\n');
      final ctrl = CodeChunkController();
      LiveTextRope? firstRope;
      Widget? firstChunk;

      for (var i = 0; i < 220; i++) {
        acc.append('let a_$i = $i;\nlet b_$i = ${i + 1};\n');
        final rope = acc.snapshot();
        firstRope ??= rope;
        expect(rope.sameSource(firstRope), isTrue);
        ctrl.syncFromRope(
          rope,
          0,
          rope.length,
          theme,
          false,
          language: 'rust',
          isOpen: true,
        );
        if (firstChunk == null && ctrl.completedChunks.isNotEmpty) {
          firstChunk = ctrl.completedChunks.first;
        }
      }
      expect(ctrl.resetVersion, 0);
      expect(ctrl.completedChunks.length, greaterThanOrEqualTo(50));
      expect(identical(ctrl.completedChunks.first, firstChunk), isTrue);
      expect(firstRope!.sameSource(otherAcc.snapshot()), isFalse);
      expect(firstRope.sameSource(null), isFalse);

      // Accumulator reset, style changes, and string prefix truncation increment resetVersion.
      acc.reset();
      acc.append(List<String>.generate(12, (i) => 'let r_$i = $i;\n').join());
      final resetRope = acc.snapshot();
      expect(resetRope.sameSource(firstRope), isFalse);
      ctrl.syncFromRope(
        resetRope,
        0,
        resetRope.length,
        theme,
        false,
        language: 'rust',
        isOpen: true,
      );
      expect(ctrl.resetVersion, 1);

      ctrl.syncFromRope(
        resetRope,
        0,
        resetRope.length,
        theme,
        true,
        language: 'rust',
        isOpen: true,
      );
      expect(ctrl.resetVersion, 2);

      final truncated = List<String>.generate(
        10,
        (i) => 'let alt_$i = $i;\n',
      ).join();
      ctrl.syncFromString(
        truncated,
        0,
        truncated.length,
        theme,
        true,
        language: 'rust',
        isOpen: false,
      );
      expect(ctrl.resetVersion, 3);
    });

    testWidgets(
      'CompletedCodeChunks preserves frozen 64-line RepaintBoundary buckets across appends',
      (tester) async {
        final acc = ChunkedTextAccumulator();
        Widget buildCard(LiveTextRope rope, {BistreThemeData? theme}) =>
            BistreLocalizations(
              controller: l10n,
              child: Directionality(
                textDirection: TextDirection.ltr,
                child: BistreTheme(
                  data: theme ?? BistreThemeData.warmSepia,
                  child: CodeWrapScope(
                    wrapByDefault: false,
                    overrides: overrides,
                    child: SingleChildScrollView(
                      child: FencedCodeCard(
                        language: 'rust',
                        code: '',
                        sourceRope: rope,
                        codeEnd: rope.length,
                        isOpen: true,
                        onCopyCode: (_) {},
                      ),
                    ),
                  ),
                ),
              ),
            );

        for (var i = 0; i < 136; i++) {
          acc.append('let line_$i = compute($i);\n');
        }
        await tester.pumpWidget(buildCard(acc.snapshot()));

        final b0Finder = find.byKey(const ValueKey<int>(0));
        final b1Finder = find.byKey(const ValueKey<int>(1));
        final b0Before = tester.widget<RepaintBoundary>(b0Finder);
        final b1Before = tester.widget<RepaintBoundary>(b1Finder);
        final b0RenderBefore = tester.renderObject(b0Finder);
        final b1RenderBefore = tester.renderObject(b1Finder);

        for (var batch = 0; batch < 9; batch++) {
          for (var j = 0; j < 8; j++) {
            final idx = 136 + batch * 8 + j;
            acc.append('let line_$idx = compute($idx);\n');
          }
          await tester.pumpWidget(buildCard(acc.snapshot()));
        }

        expect(
          identical(b0Before, tester.widget<RepaintBoundary>(b0Finder)),
          isTrue,
        );
        expect(
          identical(b0RenderBefore, tester.renderObject(b0Finder)),
          isTrue,
        );
        expect(
          identical(b1Before, tester.widget<RepaintBoundary>(b1Finder)),
          isTrue,
        );
        expect(
          identical(b1RenderBefore, tester.renderObject(b1Finder)),
          isTrue,
        );
        expect(find.byKey(const ValueKey<int>(2)), findsOneWidget);

        // Theme change invalidates resetVersion and rebuilds frozen buckets.
        await tester.pumpWidget(
          buildCard(acc.snapshot(), theme: BistreThemeData.warmDark),
        );
        expect(
          identical(b0Before, tester.widget<RepaintBoundary>(b0Finder)),
          isFalse,
        );
      },
    );

    testWidgets('a closing fence ends the streaming fast path', (tester) async {
      var md = codeOf('fn a() {}\n');
      await tester.pumpWidget(host(md));
      await tester.pumpWidget(host(md = '$md``'));
      await tester.pumpWidget(host(md = '$md`\nAfter the fence.'));
      expect(find.text('After the fence.', findRichText: true), findsOneWidget);
      final code = tester
          .widgetList<RichText>(codeParagraphs())
          .map((c) => c.text.toPlainText())
          .join('\n');
      expect(code, 'fn a() {}');
    });

    testWidgets(
      'cached code card shell preserves header controls across streaming deltas',
      (tester) async {
        final buf = StringBuffer();
        for (var i = 0; i < 10; i++) {
          buf.write('let line_$i = compute_value($i);\n');
        }
        await tester.pumpWidget(
          host(codeOf(buf.toString()), onSaveCode: (_, _) {}),
        );

        final menuBefore = tester.widget<ContextMenuRegion>(
          find.byType(ContextMenuRegion),
        );
        final buttonsBefore = tester
            .widgetList<BistreIconButton>(find.byType(BistreIconButton))
            .toList();
        expect(buttonsBefore, hasLength(4));
        expect(find.text(codeHeader('rust', 10)), findsOneWidget);

        for (var i = 10; i < 15; i++) {
          buf.write('let line_$i = compute_value($i);\n');
        }
        await tester.pumpWidget(
          host(codeOf(buf.toString()), onSaveCode: (_, _) {}),
        );

        final menuAfter = tester.widget<ContextMenuRegion>(
          find.byType(ContextMenuRegion),
        );
        final buttonsAfter = tester
            .widgetList<BistreIconButton>(find.byType(BistreIconButton))
            .toList();
        expect(
          identical(menuBefore, menuAfter),
          isTrue,
          reason: 'streaming deltas must reuse the cached code card shell',
        );
        expect(buttonsAfter, hasLength(buttonsBefore.length));
        for (var i = 0; i < buttonsBefore.length; i++) {
          expect(
            identical(buttonsBefore[i], buttonsAfter[i]),
            isTrue,
            reason: 'header action button $i must stay cached across deltas',
          );
        }
        expect(find.text(codeHeader('rust', 15)), findsOneWidget);
        expect(
          tester.widgetList<RichText>(codeParagraphs()).last.text.toPlainText(),
          contains('let line_14 = compute_value(14);'),
        );
      },
    );

    testWidgets(
      'cached code card shell handles wrap, fold, copy, and save actions',
      (tester) async {
        String? copiedCode;
        String? savedCode;
        String? savedLang;

        Future<void> pumpCard(
          String md, {
          bool fold = false,
          bool save = true,
        }) => tester.pumpWidget(
          host(
            md,
            foldCodeBlocks: fold,
            onCopyCode: (code) => copiedCode = code,
            onSaveCode: save
                ? (code, lang) {
                    savedCode = code;
                    savedLang = lang;
                  }
                : null,
          ),
        );

        var body =
            'fn alpha() -> i32 { 1 }\nfn beta() -> i32 { 2 }\nfn gamma() -> i32 { 3 }\n';
        await pumpCard(codeOf(body));

        expect(hScroll(), findsOneWidget);
        await tester.tap(btn(L10nKey.chatCodeWrap));
        await tester.pump();
        expect(hScroll(), findsNothing);
        expect(
          tester.widget<BistreIconButton>(btn(L10nKey.chatCodeNoWrap)).active,
          isTrue,
        );
        final wrapped = tester
            .widgetList<RichText>(
              find.descendant(
                of: find.byType(ContextMenuRegion),
                matching: find.byType(RichText),
              ),
            )
            .firstWhere((r) => r.text.toPlainText().contains('fn alpha()'));
        expect(wrapped.softWrap, isTrue);

        await tester.tap(btn(L10nKey.chatCodeFold));
        await tester.pumpAndSettle();
        expect(btn(L10nKey.chatCodeUnfold), findsOneWidget);
        expect(
          find.textContaining('fn alpha()', findRichText: true),
          findsNothing,
        );
        await tester.tap(btn(L10nKey.chatCodeUnfold));
        await tester.pumpAndSettle();
        expect(
          find.textContaining('fn alpha()', findRichText: true),
          findsOneWidget,
        );

        await pumpCard(codeOf(body), fold: true);
        await tester.pumpAndSettle();
        expect(btn(L10nKey.chatCodeUnfold), findsOneWidget);
        await pumpCard(codeOf(body));
        await tester.pumpAndSettle();

        body = '${body}fn delta() -> i32 { 4 }\n';
        await pumpCard(codeOf(body));
        await tester.tap(btn(L10nKey.chatCodeCopy));
        await tester.pump();
        expect(copiedCode, contains('fn delta()'));
        expect(btn(L10nKey.chatActionCopied), findsOneWidget);
        await tester.pump(const Duration(milliseconds: 1500));
        expect(btn(L10nKey.chatCodeCopy), findsOneWidget);

        await tester.tap(btn(L10nKey.chatCodeSave));
        await tester.pump();
        expect(savedCode, contains('fn delta()'));
        expect(savedLang, 'rust');

        await pumpCard(codeOf(body), save: false);
        expect(btn(L10nKey.chatCodeSave), findsNothing);
      },
    );

    testWidgets(
      'cached code card updates on theme, locale, and streaming SVG preview',
      (tester) async {
        const body =
            'fn alpha() -> i32 { 1 }\nfn beta() -> i32 { 2 }\nfn gamma() -> i32 { 3 }\nfn delta() -> i32 { 4 }\n';
        Future<void> pumpCard(
          String md, {
          BistreThemeData theme = BistreThemeData.warmSepia,
        }) => tester.pumpWidget(host(md, theme: theme));

        await pumpCard(codeOf(body), theme: BistreThemeData.warmDark);
        final cardDec =
            tester
                    .widgetList<DecoratedBox>(
                      find.descendant(
                        of: find.byType(ContextMenuRegion),
                        matching: find.byType(DecoratedBox),
                      ),
                    )
                    .first
                    .decoration
                as BoxDecoration;
        expect(cardDec.color, BistreThemeData.warmDark.codeCardSurface);
        expect(
          (cardDec.border as Border?)?.top.color,
          BistreThemeData.warmDark.borderHairline,
        );

        l10n.setLocale('ar');
        await pumpCard(codeOf(body), theme: BistreThemeData.warmDark);
        expect(btn(L10nKey.chatCodeCopy), findsOneWidget);
        expect(btn(L10nKey.chatCodeFold), findsOneWidget);
        expect(btn(L10nKey.chatCodeWrap), findsOneWidget);
        expect(
          tester.widget<InkText>(find.byType(InkText)).data,
          codeHeader(l10n.isolateLtr('rust'), 4),
        );
        l10n.setLocale('en');

        var svg =
            '<svg viewBox="0 0 100 100"><circle cx="20" cy="20" r="10" fill="#8B5014"/>';
        await pumpCard('```svg\n$svg');
        await tester.tap(find.text(l10n.t(L10nKey.chatSvgPreview)));
        await tester.pump();
        expect(find.text(l10n.t(L10nKey.chatSvgSource)), findsOneWidget);
        SafeSvgPreviewPainter svgPainter() =>
            tester
                    .widget<CustomPaint>(
                      find.byWidgetPredicate(
                        (w) =>
                            w is CustomPaint &&
                            w.painter is SafeSvgPreviewPainter,
                      ),
                    )
                    .painter!
                as SafeSvgPreviewPainter;

        expect(svgPainter().svgSource, contains('<circle'));
        svg = '$svg<rect x="40" y="40" width="20" height="20"/></svg>';
        await pumpCard('```svg\n$svg');
        expect(svgPainter().svgSource, contains('<rect'));

        await tester.tap(find.text(l10n.t(L10nKey.chatSvgSource)));
        await tester.pump();
        expect(find.text(l10n.t(L10nKey.chatSvgPreview)), findsOneWidget);
        expect(
          find.textContaining('<rect', findRichText: true),
          findsOneWidget,
        );
      },
    );
  });

  group('parse cache, incremental AST, and 120 Hz scheduler', () {
    test('a streaming reply leaves one cached copy, not one per frame', () {
      MarkdownFolioView.debugClearParseCache();
      final paragraph = 'A sentence that keeps the reply going. ' * 20;
      final buf = StringBuffer();
      for (var i = 0; i < 300; i++) {
        buf.write('$paragraph\n\n');
        MarkdownFolioView.debugParse(buf.toString());
      }
      expect(MarkdownFolioView.debugParseCacheEntries, lessThanOrEqualTo(2));
      expect(
        MarkdownFolioView.debugParseCacheChars,
        lessThanOrEqualTo(MarkdownFolioView.parseCacheMaxChars),
      );
    });

    test(
      'the parse cache stays within its size even for many large messages',
      () {
        MarkdownFolioView.debugClearParseCache();
        for (var i = 0; i < 400; i++) {
          MarkdownFolioView.debugParse('message $i\n\n${'x' * 40000}');
        }
        expect(
          MarkdownFolioView.debugParseCacheChars,
          lessThanOrEqualTo(MarkdownFolioView.parseCacheMaxChars),
        );
      },
    );

    test(
      'incremental streaming AST matches one-shot full parse across archetypes',
      () {
        const traces = <String>[
          '# Title\n\nIntro paragraph with **bold** and `code`.\n\n```rust\nfn main() {\n    println!("hi");\n}\n```\n\nDone.',
          'List:\n\n- [x] first item\n- [ ] second item\n- third item\n- fourth item\n- fifth item',
          'Table:\n\n| Name | Score |\n| --- | ---: |\n| Alpha | 10 |\n| Beta | 20 |\n| Gamma | 30 |',
          '> First quote paragraph.\n>\n> Second quote paragraph.\n>\n> Third quote paragraph.',
          'Check [docs][ref] and math:\n\n\$\$E = mc^2\$\$\n\n[ref]: https://example.com "Docs"',
          '<details><summary>Open me</summary>\n\nHidden **body** paragraph.\n\n</details>',
        ];
        for (final full in traces) {
          MarkdownFolioView.debugClearParseCache();
          ParsedMarkdownDoc? lastDoc;
          for (var end = 7; end < full.length; end += 11) {
            lastDoc = MarkdownFolioView.debugParse(full.substring(0, end));
          }
          lastDoc = MarkdownFolioView.debugParse(full);
          final oneShot = parseMarkdownBlocksWithBoundary(full);
          expect(
            mdBlockListStructEqual(lastDoc.blocks, oneShot.blocks),
            isTrue,
            reason: 'Streaming AST mismatch for:\n$full',
          );
        }
      },
    );

    test('stabilizeTrailingBlocks constructs open MdMathBlock with latex and preserves MdTable.rawMarkdown', () {
      final mathStable = stabilizeTrailingBlocks(const <MdBlock>[
        MdParagraph(text: r'$$ E = mc^2'),
      ]);
      expect(mathStable.single, isA<MdMathBlock>());
      final mathBlock = mathStable.single as MdMathBlock;
      expect(mathBlock.latex, 'E = mc^2');
      expect(mathBlock.open, isTrue);

      MarkdownFolioView.debugClearParseCache();
      const tblFull =
          'Intro\n\n| A | B |\n| --- | --- |\n| 1 | 2 |\n| 3 | 4 |\n| 5 | 6 |';
      final step1 = MarkdownFolioView.debugParse(
        'Intro\n\n| A | B |\n| --- | --- |\n| 1 | 2 |\n| 3 | 4 |',
      );
      final step2 = MarkdownFolioView.debugParse(tblFull);
      expect(identical(step1.blocks.first, step2.blocks.first), isTrue);
      final tbl = step2.blocks.last as MdTable;
      expect(
        tbl.rawMarkdown,
        '| A | B |\n| --- | --- |\n| 1 | 2 |\n| 3 | 4 |\n| 5 | 6 |',
      );
      expect(
        identical((step1.blocks.last as MdTable).rows.first, tbl.rows.first),
        isTrue,
      );
    });

    test('stabilizeStreamingTail guards currency and closes dangling inline syntax', () {
      expect(
        stabilizeStreamingTail(r'Cost is $12.50 today'),
        r'Cost is $12.50 today',
      );
      expect(stabilizeStreamingTail('Hello **world'), 'Hello **world**');
      expect(stabilizeStreamingTail('Inline `code'), 'Inline `code`');
      expect(stabilizeStreamingTail('See [Bistre](https://ex'), 'See Bistre');
    });

    test('safeUtf16Length handles surrogate pairs, clamping, and normal code units', () {
      const emoji = 'Hi \u{1F600}!';
      expect(safeUtf16Length(0, emoji.length, emoji.codeUnitAt), 0);
      expect(safeUtf16Length(2, emoji.length, emoji.codeUnitAt), 2);
      expect(safeUtf16Length(3, emoji.length, emoji.codeUnitAt), 3);
      expect(safeUtf16Length(4, emoji.length, emoji.codeUnitAt), 5);
      expect(safeUtf16Length(5, emoji.length, emoji.codeUnitAt), 5);
      expect(safeUtf16Length(6, emoji.length, emoji.codeUnitAt), 6);
      expect(safeUtf16Length(-5, emoji.length, emoji.codeUnitAt), 0);
      expect(safeUtf16Length(99, emoji.length, emoji.codeUnitAt), emoji.length);
      expect(safeUtf16Length(3, 0, ''.codeUnitAt), 0);
      const trailingHigh = 'a\uD83D';
      expect(
        safeUtf16Length(2, trailingHigh.length, trailingHigh.codeUnitAt),
        2,
      );
    });

    test('IncrementalMarkdownParser matches full parse across streams and edge probes', () {
      List<String> sig(List<MdSpanBlock> blocks) => <String>[
        for (final b in blocks)
          '${b.content.kind.name}:${b.start}:${b.end}:${b.content.raw}:${b.content.meta}',
      ];
      const mixedDoc =
          '# Title\n\nPara with **bold** and `code`.\n\n```rust\nfn a() {}\n```\n\n'
          '> Quote line\n\n- one\n- two\n\n| A | B |\n|---|---|\n| 1 | 2 |\n\n\$\$\nx^2\n\$\$\n';
      const docs = <String>[
        mixedDoc,
        '    indented1\n\n\n    indented2\n\nTail\n',
        '- item1\n\n\n- item2\n\nAfter\n',
      ];
      for (final doc in docs) {
        final parser = IncrementalMarkdownParser();
        var version = 0;
        var parsed = const <MdSpanBlock>[];
        for (var i = 0; i < doc.length; i += 7) {
          final end = (i + 7).clamp(0, doc.length);
          parsed = parser.appendDelta(
            streamId: 'doc',
            version: ++version,
            delta: doc.substring(i, end),
          );
        }
        expect(sig(parsed), sig(parseMarkdownSpanBlocks(doc).spans));
      }

      // Mid-document CRLF split probe after a frozen heading.
      final crlfParser = IncrementalMarkdownParser();
      crlfParser.updateStream(
        streamId: 's1',
        version: 1,
        text: '# Title\r\n\r\nBody line',
      );
      const edited = '# Title\r\n\nBody line edited';
      final crlfBlocks = crlfParser.updateStream(
        streamId: 's1',
        version: 2,
        text: edited,
      );
      expect(sig(crlfBlocks), sig(parseMarkdownSpanBlocks(edited).spans));

      // 64 KB bounded cache size and reset().
      final bigParser = IncrementalMarkdownParser();
      const chunk =
          'Paragraph block with [link](https://example.test) and `code`.\n\n';
      var ver = 0;
      final buf = StringBuffer();
      while (buf.length < 64 * 1024) {
        final piece = '${++ver}: $chunk';
        buf.write(piece);
        bigParser.appendDelta(streamId: 'big', version: ver, delta: piece);
      }
      expect(bigParser.caches.totalEntries, lessThanOrEqualTo(2048));
      bigParser.reset();
      expect(bigParser.caches.totalEntries, 0);
    });

    testWidgets(
      'InlineRichText cache stays >=80% with fresh onOpenLink and codeSpanCache caps bytes',
      (tester) async {
        InlineRichTextState.debugResetCacheStats();
        const md =
            'Read [Guide](https://example.test) with **strong** and `code`.';
        final links = <String>[];
        for (var i = 0; i < 15; i++) {
          await tester.pumpWidget(
            Directionality(
              textDirection: TextDirection.ltr,
              child: BistreTheme(
                data: BistreThemeData.warmSepia,
                child: BistreLocalizations(
                  controller: l10n,
                  child: MarkdownFolioView(
                    markdown: md,
                    onCopyCode: (_) {},
                    onOpenLink: (u) => links.add('$i:$u'),
                  ),
                ),
              ),
            ),
          );
        }
        // Static MarkdownFolioView reuses its cached subtree across parent rebuilds.
        expect(InlineRichTextState.debugCacheMisses, 1);

        // Direct InlineRichText rebuilds under changing MdDisplay closures still hit >= 80%.
        InlineRichTextState.debugResetCacheStats();
        for (var i = 0; i < 15; i++) {
          await tester.pumpWidget(
            Directionality(
              textDirection: TextDirection.ltr,
              child: BistreTheme(
                data: BistreThemeData.warmSepia,
                child: BistreLocalizations(
                  controller: l10n,
                  child: MdDisplay(
                    renderMath: true,
                    onOpenLink: (u) => links.add('$i:$u'),
                    refs: const <String, MdLinkDef>{},
                    child: const InlineRichText(
                      text: md,
                      baseStyle: TextStyle(fontSize: 15),
                    ),
                  ),
                ),
              ),
            ),
          );
        }
        final hits = InlineRichTextState.debugCacheHits;
        final misses = InlineRichTextState.debugCacheMisses;
        expect(hits + misses, greaterThanOrEqualTo(15));
        expect(hits / (hits + misses), greaterThanOrEqualTo(0.80));

        // Code span cache enforces hard byte cap and distinguishes (lang, source) keys.
        clearSyntaxHighlightCaches();
        const theme = BistreThemeData.warmSepia;
        final rustSpan = highlightCodeSpans(
          'fn x() { let a = 1; }',
          theme,
          language: 'rust',
        );
        final pySpan = highlightCodeSpans(
          'fn x() { let a = 1; }',
          theme,
          language: 'python',
        );
        expect(identical(rustSpan, pySpan), isFalse);
        final block = 'let v = 42;\n' * 1500;
        for (var i = 0; i < 160; i++) {
          highlightCodeSpans('// $i\n$block', theme, language: 'rust');
        }
        expect(
          debugCodeSpanCacheBytes,
          lessThanOrEqualTo(kMaxCodeSpanCacheBytes),
        );
        expect(debugCodeSpanCacheEntries, lessThanOrEqualTo(256));
        clearSyntaxHighlightCaches();
      },
    );

    test('resolveCodeBaseStyle caches per theme and invalidates on theme change or cache clear', () {
      clearSyntaxHighlightCaches();
      const light = BistreThemeData.warmSepia;
      const dark = BistreThemeData.warmDark;

      final lightFirst = resolveCodeBaseStyle(light);
      final lightSecond = resolveCodeBaseStyle(light);
      expect(identical(lightFirst, lightSecond), isTrue);

      final span = highlightCodeSpans('let x = 1;', light, language: 'rust');
      expect(identical(span.style, lightFirst), isTrue);

      final darkFirst = resolveCodeBaseStyle(dark);
      final darkSecond = resolveCodeBaseStyle(dark);
      expect(darkFirst.color, isNot(lightFirst.color));
      expect(identical(darkFirst, darkSecond), isTrue);

      clearSyntaxHighlightCaches();
      final lightAfterClear = resolveCodeBaseStyle(light);
      expect(identical(lightAfterClear, lightFirst), isFalse);
      expect(lightAfterClear, lightFirst);
      clearSyntaxHighlightCaches();
    });
  });

  testWidgets(
    'TabSwitcherModal and FloatingVoicePill keep StreamingPulseDot decorative',
    (tester) async {
      final sem = tester.ensureSemantics();
      try {
        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        final t1 = gw.seedThread(title: 'Alpha Notes', updatedAtMs: 2000);
        final t2 = gw.seedThread(title: 'Beta Draft', updatedAtMs: 1000);
        final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New');
        addTearDown(() async {
          ctrl.dispose();
          await gw.shutdown();
        });
        await ctrl.bootstrap('memory');
        await ctrl.selectThread(t2.id);
        await ctrl.selectThread(t1.id);
        gw.emit(RunStartedEvent(threadId: t2.id, nodeId: 'run-beta'));
        ctrl.media.dictatingActive = true;

        final l10n = await pumpFresh(
          tester,
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 500,
                height: 320,
                child: TabSwitcherModal(
                  controller: ctrl,
                  isWide: true,
                  onClose: () {},
                ),
              ),
              FloatingVoicePill(controller: ctrl),
            ],
          ),
        );
        await tester.pump();

        List<String> labelsOf(SemanticsNode root) {
          final out = <String>[];
          void visit(SemanticsNode n) {
            if (n.label.isNotEmpty) out.add(n.label);
            n.visitChildren((c) {
              visit(c);
              return true;
            });
          }

          visit(root);
          return out;
        }

        final replyingBg = l10n.t(L10nKey.shellTabsReplyingBackground);
        final modalLabels = labelsOf(
          tester.getSemantics(find.byType(TabSwitcherModal)),
        );
        expect(modalLabels.where((l) => l.contains(replyingBg)).length, 1);

        final voiceLabels = labelsOf(
          tester.getSemantics(find.byType(FloatingVoicePill)),
        );
        expect(
          voiceLabels
              .where((l) => l.contains(l10n.t(L10nKey.voicePillListening)))
              .length,
          1,
        );
      } finally {
        sem.dispose();
      }
    },
  );
}
