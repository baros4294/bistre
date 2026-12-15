import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/plain_preview.dart';
import 'package:bistre_app/features/chat/markdown/code_wrap_scope.dart';
import 'package:bistre_app/features/chat/markdown/markdown_block_parser.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/markdown/markdown_inline_parser.dart';
import 'package:bistre_app/features/chat/markdown/math_folio_view.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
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

  Widget host(
    String markdown, {
    ValueChanged<String>? onOpenLink,
    bool isStreaming = false,
    bool renderMath = true,
    TextDirection direction = TextDirection.ltr,
    double textScale = 1.0,
    double width = 640,
  }) => MediaQuery(
    data: MediaQueryData(
      size: Size(width, 900),
      textScaler: TextScaler.linear(textScale),
    ),
    child: BistreLocalizations(
      controller: l10n,
      child: Directionality(
        textDirection: direction,
        child: BistreTheme(
          data: BistreThemeData.warmSepia,
          child: CodeWrapScope(
            wrapByDefault: false,
            overrides: overrides,
            child: SingleChildScrollView(
              child: SizedBox(
                width: width,
                child: MarkdownFolioView(
                  markdown: markdown,
                  onCopyCode: (_) {},
                  onOpenLink: onOpenLink,
                  isStreaming: isStreaming,
                  renderMath: renderMath,
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );

  group('inline AST edge cases', () {
    test(
      'nested bold, italic, strikethrough, and inline code resolve cleanly',
      () {
        final nodes = parseMarkdownInlines(
          '**bold with *italic* and `code` inside** and ***both*** and ~~**gone**~~',
        );
        final firstStrong = nodes.whereType<MdStrong>().single;
        expect(firstStrong.children.whereType<MdEmphasis>(), hasLength(1));
        expect(firstStrong.children.whereType<MdCodeSpan>(), hasLength(1));
        // CommonMark §6.2 parses `***both***` as `<em><strong>both</strong></em>`.
        final triple = nodes.whereType<MdEmphasis>().single;
        expect(triple.children.whereType<MdStrong>(), hasLength(1));
        final strike = nodes.whereType<MdStrikethrough>().single;
        expect(strike.children.whereType<MdStrong>(), hasLength(1));
      },
    );

    test(
      'underscores respect CommonMark intraword rule and 2 * 3 * 4 stays plain',
      () {
        final intraword = parseMarkdownInlines(
          'snake_case_identifier and _italic_ and __bold__',
        );
        expect(intraword.whereType<MdEmphasis>(), hasLength(1));
        expect(intraword.whereType<MdStrong>(), hasLength(1));
        final firstText = (intraword.first as MdText).text;
        expect(firstText, contains('snake_case_identifier'));

        final arithmetic = parseMarkdownInlines('Compute 2 * 3 * 4 = 24');
        expect(arithmetic, hasLength(1));
        expect((arithmetic.first as MdText).text, 'Compute 2 * 3 * 4 = 24');
      },
    );

    test(
      'multi-backtick code spans, escapes, and HTML entities decode accurately',
      () {
        final codeNodes = parseMarkdownInlines(
          'Use `` `backticks` `` and \\*escaped\\* &amp; &ndash; &copy; &#39;',
        );
        final code = codeNodes.whereType<MdCodeSpan>().single;
        expect(code.code, '`backticks`');
        final plain = codeNodes.whereType<MdText>().map((t) => t.text).join();
        expect(plain, contains('*escaped*'));
        expect(plain, contains('&'));
        expect(plain, contains('\u2013'));
        expect(plain, contains('\u00A9'));
        expect(plain, contains("'"));
        expect(codeNodes.whereType<MdEmphasis>(), isEmpty);
      },
    );

    test('links handle balanced parentheses, titles, reference defs, bare autolinks, and images', () {
      final refs = <String, MdLinkDef>{
        'doc': const MdLinkDef(
          url: 'https://doc.rust-lang.org/std/',
          title: 'Std',
        ),
      };
      final nodes = parseMarkdownInlines(
        '[Rust](https://en.wikipedia.org/wiki/Rust_(programming_language) "Wiki"), '
        '[**Std**][doc], visit https://example.com/path_(1). ![Diagram](https://example.com/a.png)',
        refs: refs,
      );
      final links = nodes.whereType<MdLink>().toList();
      expect(links, hasLength(3));
      expect(
        links[0].url,
        'https://en.wikipedia.org/wiki/Rust_(programming_language)',
      );
      expect(links[1].url, 'https://doc.rust-lang.org/std/');
      expect(links[1].children.whereType<MdStrong>(), hasLength(1));
      expect(links[2].url, 'https://example.com/path_(1)');
      final img = nodes.whereType<MdImage>().single;
      expect(img.alt, 'Diagram');
      expect(img.url, 'https://example.com/a.png');
    });

    test('currency guards protect prices while real TeX math parses with Unicode scripts', () {
      final currency = parseMarkdownInlines(
        r'Costs $10 to $20, $10-$20, $5,000 ($10,000), or $19.99/mo, while $x^2 + \alpha_i$ is math.',
      );
      final mathNodes = currency.whereType<MdInlineMath>().toList();
      expect(mathNodes, hasLength(1));
      expect(mathNodes.single.latex, r'x^2 + \alpha_i');
      expect(MathFolioView.renderInlineUnicode(r'x^2 + \alpha_i'), 'x² + αᵢ');
      expect(
        MathFolioView.renderInlineUnicode(r'\frac{1}{2} + \sqrt{x}'),
        '1/2 + √x',
      );
    });

    test(
      'streaming tail stabilizer hides partial links and closes dangling bold',
      () {
        expect(
          stabilizeStreamingTail('Reading **important point'),
          'Reading **important point**',
        );
        expect(
          stabilizeStreamingTail('Open [Bistre Docs](https://github.com/bar'),
          'Open Bistre Docs',
        );
      },
    );
  });

  group('block AST edge cases', () {
    test(
      '4-backtick fences and tilde fences preserve inner 3-backtick blocks',
      () {
        const md = '''
````markdown
```rust
fn main() {}
```
````

~~~python title="demo.py"
# comment
print("ok")
~~~
''';
        final parsed = parseMarkdownBlocksWithBoundary(md);
        final codes = parsed.blocks.whereType<MdCodeBlock>().toList();
        expect(codes, hasLength(2));
        expect(codes[0].language, 'markdown');
        expect(codes[0].code, contains('```rust'));
        expect(codes[1].language, 'python');
        expect(codes[1].code, contains('print("ok")'));
      },
    );

    test(
      'H1-H6, Setext headings, and non-heading hashtags parse accurately',
      () {
        const md = '''
Setext H1
===

Setext H2
---

#### Heading Four ##

###### Heading Six

Keep #include and #1 inside one paragraph
#not-a-heading continues cleanly.
''';
        final parsed = parseMarkdownBlocksWithBoundary(md);
        final headings = parsed.blocks.whereType<MdHeading>().toList();
        expect(headings.map((h) => (h.level, h.text)), <Object>[
          (1, 'Setext H1'),
          (2, 'Setext H2'),
          (4, 'Heading Four'),
          (6, 'Heading Six'),
        ]);
        final para = parsed.blocks.whereType<MdParagraph>().single;
        expect(para.text, contains('#include'));
        expect(para.text, contains('#not-a-heading'));
      },
    );

    test(
      'GFM table parser preserves escaped pipes and pipes inside inline code',
      () {
        const md = r'''
| Type | Syntax | Notes |
| - | :-: | -: |
| Union | `string | number` | Escaped \| pipe |
''';
        final parsed = parseMarkdownBlocksWithBoundary(md);
        final table = parsed.blocks.whereType<MdTable>().single;
        expect(table.headers, <String>['Type', 'Syntax', 'Notes']);
        expect(table.alignments, <TextAlign>[
          TextAlign.start,
          TextAlign.center,
          TextAlign.end,
        ]);
        expect(table.rows.single, <String>[
          'Union',
          '`string | number`',
          'Escaped | pipe',
        ]);
      },
    );

    test(
      'nested lists, task checkboxes, callouts, and details parse structurally',
      () {
        const md = '''
- [x] Ship parser
  - Nested child item
- [ ] Verify gallery

> [!WARNING]
> Check edge cases carefully.

<details>
<summary>More info</summary>

Hidden **body** text.

</details>
''';
        final parsed = parseMarkdownBlocksWithBoundary(md);
        final list = parsed.blocks.whereType<MdList>().single;
        expect(list.items, hasLength(2));
        expect(list.items[0].checked, isTrue);
        expect(list.items[0].blocks.whereType<MdList>(), hasLength(1));
        expect(list.items[1].checked, isFalse);

        final quote = parsed.blocks.whereType<MdQuote>().single;
        expect(quote.calloutKind, MdCalloutKind.warning);

        final details = parsed.blocks.whereType<MdDetails>().single;
        expect(details.summary, 'More info');
        expect(details.blocks.whereType<MdParagraph>(), hasLength(1));
      },
    );

    test('language-aware syntax highlighter does not color C/Rust # lines as comments', () {
      final rustSpan = highlightCodeSpans(
        '#[derive(Debug)]\nfn main() {}',
        BistreThemeData.warmSepia,
        language: 'rust',
      );
      final palette = BistreSyntaxPalette.forId(
        BistreThemeData.warmSepia.syntaxThemeId,
        isDark: false,
      );
      final rustCommentSpans = (rustSpan.children ?? const <InlineSpan>[])
          .whereType<TextSpan>()
          .where((s) => s.style?.color == palette.comment)
          .toList();
      expect(rustCommentSpans, isEmpty);

      final pySpan = highlightCodeSpans(
        '# python comment\nx = 1',
        BistreThemeData.warmSepia,
        language: 'python',
      );
      final pyCommentSpans = (pySpan.children ?? const <InlineSpan>[])
          .whereType<TextSpan>()
          .where((s) => s.style?.color == palette.comment)
          .toList();
      expect(pyCommentSpans, isNotEmpty);
    });

    test('markdownToPlainText handles nested emphasis, balanced-paren links, and 4-tick fences', () {
      const md =
          'See [**Rust**](https://en.wikipedia.org/wiki/Rust_(programming_language)) and \\*lit\\*.\n\n````md\n```rs\nfn a() {}\n```\n````';
      final plain = markdownToPlainText(md);
      expect(plain, contains('See Rust and *lit*.'));
      expect(plain, contains('```rs'));
      expect(plain, contains('fn a() {}'));
    });
  });

  group('MarkdownFolioView widget rendering edge cases', () {
    testWidgets(
      'renders H4 inline code, nested lists, task boxes, rich table cells, callouts, and details without overflow',
      (tester) async {
        String? openedUrl;
        const md = '''
#### Heading with `code` and **bold**

- [x] Done task with [Rust](https://en.wikipedia.org/wiki/Rust_(programming_language))
  - Nested sub-item with ***bold italic***
- [ ] Pending task

| Feature | Expression |
| - | -: |
| **Union** | `a | b`<br>and [ref][r1] |

> [!TIP]
> Quotes keep *italic* visually distinct from body text.

<details>
<summary>Toggle details</summary>

Revealed body inside details.

</details>

[r1]: https://example.invalid/spec
''';
        for (final cfg in <(double, double, TextDirection)>[
          (640, 1.0, TextDirection.ltr),
          (360, 2.0, TextDirection.ltr),
          (640, 1.0, TextDirection.rtl),
        ]) {
          await tester.pumpWidget(
            host(
              md,
              onOpenLink: (u) => openedUrl = u,
              width: cfg.$1,
              textScale: cfg.$2,
              direction: cfg.$3,
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          expect(find.text(l10n.t(L10nKey.chatCalloutTip)), findsOneWidget);
          expect(find.text('Toggle details'), findsOneWidget);
        }

        // Open the `<details>` disclosure and verify its inner paragraph appears.
        await tester.tap(find.text('Toggle details'));
        await tester.pumpAndSettle();
        expect(find.text('Revealed body inside details.'), findsOneWidget);

        // Tap a balanced-paren link via its TextSpan recognizer.
        final richTexts = tester.widgetList<RichText>(find.byType(RichText));
        TapGestureRecognizer? foundRec;
        void scan(InlineSpan span) {
          if (span is TextSpan) {
            if (span.text == 'Rust' &&
                span.recognizer is TapGestureRecognizer) {
              foundRec = span.recognizer as TapGestureRecognizer;
            }
            span.children?.forEach(scan);
          }
        }

        for (final rt in richTexts) {
          scan(rt.text);
        }
        expect(foundRec, isNotNull);
        foundRec!.onTap?.call();
        expect(
          openedUrl,
          'https://en.wikipedia.org/wiki/Rust_(programming_language)',
        );
      },
    );

    testWidgets(
      'isStreaming stabilizes unclosed bold without showing raw asterisks',
      (tester) async {
        await tester.pumpWidget(
          host('Answer: **still typing this conclusion', isStreaming: true),
        );
        await tester.pump();
        final text = tester
            .widgetList<RichText>(find.byType(RichText))
            .map((r) => r.text.toPlainText())
            .join();
        expect(text, contains('still typing this conclusion'));
        expect(text, isNot(contains('**')));
      },
    );
  });
}
