import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/markdown/markdown_preprocess.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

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

void main() {
  group('span-aware TeX delimiter normalization', () {
    test('parseBlocks keeps TeX delimiters literal in inline code and backtick/tilde fences while converting prose TeX', () {
      const md = r'''
Run `grep '\(foo\)'` and `\[bar\]` or `` `\(baz\)` and \[qux\] `` now.

```sh
echo '\(tick_inline\)'
echo '\[tick_display\]'
```

~~~sh
echo '\(tilde_inline\)'
echo '\[tilde_display\]'
~~~

Prose \(a + b\) and existing $e = mc^2$.

\[c^2 + d^2\]
''';
      final blocks = MarkdownFolioView.parseBlocks(md, cacheResult: false);
      final firstInlines = (blocks[0]['inlines']! as List<Object?>)
          .cast<Map<String, Object?>>();
      final inlineCodes = [
        for (final n in firstInlines)
          if (n['kind'] == 'code') n['code'] as String,
      ];
      expect(inlineCodes, <String>[
        r"grep '\(foo\)'",
        r'\[bar\]',
        r'`\(baz\)` and \[qux\]',
      ]);

      final codeBlocks = [
        for (final b in blocks)
          if (b['kind'] == 'code_block') b['code'] as String,
      ];
      expect(codeBlocks, hasLength(2));
      expect(codeBlocks[0], contains(r'\(tick_inline\)'));
      expect(codeBlocks[0], contains(r'\[tick_display\]'));
      expect(codeBlocks[1], contains(r'\(tilde_inline\)'));
      expect(codeBlocks[1], contains(r'\[tilde_display\]'));

      final proseBlock = blocks.firstWhere(
        (b) =>
            b['kind'] == 'paragraph' &&
            (b['inlines']! as List<Object?>).any(
              (n) => (n! as Map<String, Object?>)['kind'] == 'latex',
            ),
      );
      final latexInlines = [
        for (final n
            in (proseBlock['inlines']! as List<Object?>)
                .cast<Map<String, Object?>>())
          if (n['kind'] == 'latex') n['expression'] as String,
      ];
      expect(latexInlines, <String>['a + b', 'e = mc^2']);

      final displayBlocks = [
        for (final b in blocks)
          if (b['kind'] == 'latex_block') b['expression'] as String,
      ];
      expect(displayBlocks, <String>['c^2 + d^2']);
    });

    test('normalizeTexDelimiters isolates unclosed backticks to their paragraph and handles escaped backticks', () {
      const md =
          'Unclosed `backtick here\n\nNext paragraph \\(x + 1\\) and \\`\\(y\\)\\`.';
      final normalized = normalizeTexDelimiters(md);
      expect(normalized, contains(r'$x + 1$'));
      expect(normalized, contains(r'$y$'));

      final pathological = StringBuffer();
      for (var i = 1; i <= 120; i++) {
        pathological.write('${'`' * i} a ');
      }
      pathological.write(r'\(z\)');
      expect(normalizeTexDelimiters(pathological.toString()), endsWith(r'$z$'));
    });
  });

  group('balanced-punctuation bare URL trimming', () {
    testWidgets(
      'bare URLs strip trailing sentence punctuation while keeping balanced Wikipedia parentheses and brackets',
      (tester) async {
        final opened = <String>[];
        const md =
            'Check https://example.com/a. Also https://example.com/b, '
            'https://example.com/c: https://example.com/d; '
            'https://example.com/e! https://example.com/f? '
            '"https://example.com/g" '
            '(https://en.wikipedia.org/wiki/Rust_(programming_language)). '
            '[https://example.com/arr[0]].';

        await pumpThemed(
          tester,
          SingleChildScrollView(
            child: MarkdownFolioView(
              markdown: md,
              onCopyCode: (_) {},
              onOpenLink: opened.add,
            ),
          ),
          size: const Size(640, 800),
          withOverlay: false,
          settle: true,
        );

        final links = find.byType(PressableArea);
        expect(links, findsNWidgets(9));
        for (var i = 0; i < 9; i++) {
          await tester.tap(links.at(i));
          await tester.pump();
        }

        expect(opened, <String>[
          'https://example.com/a',
          'https://example.com/b',
          'https://example.com/c',
          'https://example.com/d',
          'https://example.com/e',
          'https://example.com/f',
          'https://example.com/g',
          'https://en.wikipedia.org/wiki/Rust_(programming_language)',
          'https://example.com/arr[0]',
        ]);

        final outerRichText = tester
            .widgetList<RichText>(find.byType(RichText))
            .first
            .text
            .toPlainText();
        expect(outerRichText, contains('. Also '));
        expect(outerRichText, contains('). '));
        expect(outerRichText, contains('].'));
      },
    );
  });

  group('table cell semantics', () {
    testWidgets(
      'table body cells expose column header context without duplicating text and preserve link tap semantics',
      (tester) async {
        final handle = tester.ensureSemantics();
        final opened = <String>[];
        try {
          await pumpThemed(
            tester,
            SingleChildScrollView(
              child: MarkdownFolioView(
                markdown: '''
| Name | Source |
| - | - |
| Alpha | [Rust Docs](https://doc.rust-lang.org) |
| Beta | See https://example.com/ref. |
''',
                onCopyCode: (_) {},
                onOpenLink: opened.add,
              ),
            ),
            size: const Size(640, 800),
            withOverlay: false,
            settle: true,
          );

          final nodes = _collectSemantics(tester);
          final alphaNode = nodes.firstWhere(
            (n) => n.label.contains('Name') && n.label.contains('Alpha'),
          );
          expect(
            alphaNode.label.indexOf('Alpha'),
            alphaNode.label.lastIndexOf('Alpha'),
          );
          expect(
            alphaNode.label.indexOf('Name'),
            alphaNode.label.lastIndexOf('Name'),
          );

          final rustDocsLink = nodes.firstWhere((n) {
            final data = n.getSemanticsData();
            return data.flagsCollection.isLink &&
                data.hasAction(SemanticsAction.tap) &&
                n.label.contains('Rust Docs');
          });
          expect(rustDocsLink.label, contains('Source'));

          final hasSourceBareLink = nodes.any((n) {
            if (!n.label.contains('Source')) return false;
            var found = false;
            void check(SemanticsNode node) {
              final data = node.getSemanticsData();
              if (data.flagsCollection.isLink &&
                  data.hasAction(SemanticsAction.tap) &&
                  node.label.contains('https://example.com/ref')) {
                found = true;
              }
              node.visitChildren((c) {
                check(c);
                return true;
              });
            }

            check(n);
            return found;
          });
          expect(hasSourceBareLink, isTrue);

          await tester.tap(find.text('Rust Docs'));
          await tester.pump();
          expect(opened, <String>['https://doc.rust-lang.org']);
        } finally {
          handle.dispose();
        }
      },
    );
  });

  group('localized untitled details block', () {
    testWidgets(
      'renders localized L10nKey across English, RTL Arabic, light/dark sepia, and 200% text scale',
      (tester) async {
        const md = '''
<details>

Hidden details body.

</details>
''';
        final enL10n = await pumpThemed(
          tester,
          SingleChildScrollView(
            child: MarkdownFolioView(markdown: md, onCopyCode: (_) {}),
          ),
          withOverlay: false,
          settle: true,
        );
        expect(tester.takeException(), isNull);
        expect(
          find.text(enL10n.t(L10nKey.chatDetailsDefaultSummary)),
          findsOneWidget,
        );

        final darkL10n = await pumpThemed(
          tester,
          SingleChildScrollView(
            child: MarkdownFolioView(markdown: md, onCopyCode: (_) {}),
          ),
          theme: BistreThemeData.warmDark,
          textScale: 2.0,
          size: const Size(360, 800),
          withOverlay: false,
          settle: true,
        );
        expect(tester.takeException(), isNull);
        expect(
          find.text(darkL10n.t(L10nKey.chatDetailsDefaultSummary)),
          findsOneWidget,
        );

        final arL10n = await pumpThemed(
          tester,
          SingleChildScrollView(
            child: MarkdownFolioView(markdown: md, onCopyCode: (_) {}),
          ),
          locale: 'ar',
          textScale: 2.0,
          size: const Size(360, 800),
          withOverlay: false,
          settle: true,
        );
        expect(tester.takeException(), isNull);
        final arLabel = arL10n.t(L10nKey.chatDetailsDefaultSummary);
        expect(arLabel, isNot('Details'));
        expect(find.text(arLabel), findsOneWidget);
        expect(find.text('Details'), findsNothing);

        await tester.tap(find.text(arLabel));
        await tester.pumpAndSettle();
        expect(find.text('Hidden details body.'), findsOneWidget);
      },
    );
  });
}
