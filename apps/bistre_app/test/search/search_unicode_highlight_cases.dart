import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/search_highlight_spans.dart';
import 'package:bistre_app/features/shell/chrome/global_search_hit_card.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

List<String> _highlightedTexts(
  List<InlineSpan> spans,
  Color expectedBackground,
) {
  final out = <String>[];
  for (final span in spans) {
    if (span is TextSpan &&
        span.text != null &&
        span.style?.backgroundColor == expectedBackground) {
      out.add(span.text!);
    }
  }
  return out;
}

List<String> _widgetHighlightedTexts(
  WidgetTester t,
  Finder root,
  Color expectedBackground,
) {
  final out = <String>[];
  for (final rt in t.widgetList<RichText>(
    find.descendant(of: root, matching: find.byType(RichText)),
  )) {
    rt.text.visitChildren((span) {
      if (span is TextSpan &&
          span.text != null &&
          span.style?.backgroundColor == expectedBackground) {
        out.add(span.text!);
      }
      return true;
    });
  }
  return out;
}

void registerSearchUnicodeHighlightTests() {
  group(
    'Unicode offset-mapped search highlighting and wrapping card header',
    () {
      test('maps Turkish U+0130, German U+1E9E, Greek sigma, and surrogate pairs to exact original UTF-16 ranges', () {
        const cases = <(String, String, List<String>)>[
          ('\u0130stanbul', 'bul', <String>['bul']),
          (
            '\u0130stanbul \u0130zmir',
            '\u0130stanbul',
            <String>['\u0130stanbul'],
          ),
          ('\u0130\u0130end', 'end', <String>['end']),
          ('STRA\u1E9EE', 'strasse', <String>['STRA\u1E9EE']),
          ('STRA\u1E9EE', 'e', <String>['E']),
          ('Stra\u00DFe', 'ss', <String>['\u00DF']),
          ('STRA\u1E9EE', 's', <String>['S', '\u1E9E']),
          (
            '\u039B\u038C\u0393\u039F\u03A3',
            '\u03BB\u03CC\u03B3\u03BF\u03C2',
            <String>['\u039B\u038C\u0393\u039F\u03A3'],
          ),
          ('\u03BB\u03CC\u03B3\u03BF\u03C2', '\u03A3', <String>['\u03C2']),
          (
            '\u{1F525} \u0130stanbul \u{1F680}',
            '\u{1F680}',
            <String>['\u{1F680}'],
          ),
          ('cafe\u0301 \u0130stanbul', 'cafe', <String>['cafe\u0301']),
        ];

        for (final (text, query, expected) in cases) {
          final ranges = findSearchMatchRanges(text, query);
          final matched = <String>[
            for (final r in ranges) text.substring(r.start, r.end),
          ];
          expect(matched, expected, reason: 'text="$text" query="$query"');
          expect(countSearchMatches(text, query), expected.length);
          final compiled = compileSearchQuery(query)!;
          expect(countCompiledSearchMatches(text, compiled), expected.length);
        }
      });

      test('splitHighlightedTextSpans preserves exact original text and never splits surrogate pairs', () {
        const theme = BistreThemeData.warmSepia;
        final base = BistreTypography.bodyProse(
          theme.inkPrimary,
          config: theme.typography,
        );
        const fixtures = <(String, String, List<String>)>[
          ('\u0130stanbul ferry to \u0130zmir', 'ferry', <String>['ferry']),
          ('Alte STRA\u1E9EE 42', 'strasse', <String>['STRA\u1E9EE']),
          (
            '\u039F\u03B4\u03C5\u03C3\u03C3\u03B5\u03CD\u03C2',
            '\u03A3',
            <String>['\u03C3', '\u03C3', '\u03C2'],
          ),
          ('\u{1F525} \u0130stanbul \u{1F680} end', 'end', <String>['end']),
        ];

        for (final (text, query, expected) in fixtures) {
          final split = splitHighlightedTextSpans(
            text,
            base,
            theme,
            SearchHighlightSpec(query: query, focusedOccurrenceIndex: 0),
          );
          expect(split.matchCount, expected.length);
          final reconstructed = split.spans
              .whereType<TextSpan>()
              .map((s) => s.text ?? '')
              .join();
          expect(reconstructed, text);
          expect(_highlightedTexts(split.spans, theme.accentWax), [
            expected.first,
          ]);
        }
      });

      testWidgets(
        'GlobalSearchHitCard highlights Unicode snippets safely without RangeError',
        (t) async {
          final gw = RecordingStubGateway(seedConnectedOpenAi: true);
          final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Chat');
          addTearDown(ctrl.dispose);
          await ctrl.lifecycleController.bootstrap('memory');
          const theme = BistreThemeData.warmSepia;
          const hits = <(String, String, String)>[
            ('\u0130stanbul ferry terminal', 'terminal', 'terminal'),
            ('Alte STRA\u1E9EE 42', 'strasse', 'STRA\u1E9EE'),
            (
              '\u039B\u038C\u0393\u039F\u03A3 \u03C4\u03B5\u03BB\u03BF\u03C2',
              '\u03BB\u03CC\u03B3\u03BF\u03C2',
              '\u039B\u038C\u0393\u039F\u03A3',
            ),
            ('\u{1F525} \u0130stanbul \u{1F680}', '\u{1F680}', '\u{1F680}'),
          ];

          await pumpFresh(
            t,
            Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < hits.length; i++)
                  GlobalSearchHitCard(
                    key: ValueKey<int>(i),
                    controller: ctrl,
                    hit: EngineSearchHit(
                      nodeId: 'n-$i',
                      threadId: 't-1',
                      threadTitle: 'Unicode Thread $i',
                      role: 'assistant',
                      snippet: hits[i].$1,
                      createdAtMs: 1710411660000,
                    ),
                    isSelected: i == 0,
                    use24Hour: false,
                    query: hits[i].$2,
                    onHoverEnter: () {},
                    onTap: () {},
                  ),
              ],
            ),
            size: const Size(640, 800),
          );

          expect(t.takeException(), isNull);
          for (var i = 0; i < hits.length; i++) {
            expect(
              _widgetHighlightedTexts(
                t,
                find.byKey(ValueKey<int>(i)),
                theme.selectionFill,
              ),
              [hits[i].$3],
            );
          }
        },
      );

      testWidgets(
        'GlobalSearchHitCard wraps header metadata cleanly at 360px width and 200% text scale',
        (t) async {
          final gw = RecordingStubGateway(seedConnectedOpenAi: true);
          final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Chat');
          addTearDown(ctrl.dispose);
          await ctrl.lifecycleController.bootstrap('memory');
          const title = 'Refactor SQLite WAL actor checkpoints';
          final hit = EngineSearchHit(
            nodeId: 'n-wrap',
            threadId: 't-wrap',
            threadTitle: title,
            role: 'assistant',
            snippet: 'How should we keep \u0130stanbul WAL checkpoints fast?',
            createdAtMs: DateTime(2026, 3, 14, 10, 21).millisecondsSinceEpoch,
          );

          final l10n = await pumpFresh(
            t,
            Align(
              alignment: Alignment.topCenter,
              child: SizedBox(
                width: 360,
                child: GlobalSearchHitCard(
                  controller: ctrl,
                  hit: hit,
                  isSelected: true,
                  use24Hour: false,
                  query: 'WAL',
                  onHoverEnter: () {},
                  onTap: () {},
                ),
              ),
            ),
            size: const Size(360, 640),
            textScale: 2.0,
          );

          expect(t.takeException(), isNull);
          final titleFinder = find.text(title);
          final roleFinder = find.text(l10n.t(L10nKey.shellRoleAssistant));
          final timestampFinder = find.textContaining('2026-03-14');
          expect(titleFinder, findsOneWidget);
          expect(roleFinder, findsOneWidget);
          expect(timestampFinder, findsOneWidget);
          expect(t.getSize(titleFinder).width, greaterThan(120));
          expect(
            t.getTopLeft(roleFinder).dy,
            greaterThanOrEqualTo(t.getBottomLeft(titleFinder).dy),
          );
        },
      );

      test('stripMarkdownSnippet removes raw Markdown syntax while preserving prose, snake_case, and Unicode', () {
        expect(
          stripMarkdownSnippet(
            '## Clean Single-Writer WAL Pattern\n\n'
            'Isolating **writes** with `PRAGMA wal_checkpoint` and '
            '[SQLite docs](https://sqlite.org) keeps _fast_ reads.\n'
            '- **Writer**: `READ_WRITE` handle\n'
            '> Quoted ~~old~~ note with snake_case_id and \u0130stanbul',
          ),
          'Clean Single-Writer WAL Pattern \u00B7 '
          'Isolating writes with PRAGMA wal_checkpoint and SQLite docs keeps fast reads. '
          'Writer: READ_WRITE handle '
          'Quoted old note with snake_case_id and \u0130stanbul',
        );
        expect(stripMarkdownSnippet('```rust\nlet x = 1;\n```'), 'let x = 1;');
        expect(stripMarkdownSnippet(''), '');
      });

      testWidgets(
        'GlobalSearchHitCard strips Markdown markers while highlighting matched terms',
        (t) async {
          final gw = RecordingStubGateway(seedConnectedOpenAi: true);
          final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Chat');
          addTearDown(ctrl.dispose);
          await ctrl.lifecycleController.bootstrap('memory');
          const theme = BistreThemeData.warmSepia;

          await pumpFresh(
            t,
            GlobalSearchHitCard(
              controller: ctrl,
              hit: const EngineSearchHit(
                nodeId: 'n-md',
                threadId: 't-md',
                threadTitle: 'SQLite WAL',
                role: 'assistant',
                snippet: '## Clean **WAL** Pattern\n\nUse `wal_checkpoint`.',
                createdAtMs: 1710411660000,
              ),
              isSelected: true,
              use24Hour: false,
              query: 'WAL',
              onHoverEnter: () {},
              onTap: () {},
            ),
            size: const Size(640, 240),
          );

          expect(t.takeException(), isNull);
          final renderedText = t
              .widgetList<RichText>(find.byType(RichText))
              .map((rt) => rt.text.toPlainText())
              .join('\n');
          expect(
            renderedText,
            contains('Clean WAL Pattern \u00B7 Use wal_checkpoint.'),
          );
          expect(renderedText, isNot(contains('##')));
          expect(renderedText, isNot(contains('**')));
          expect(renderedText, isNot(contains('`')));
          expect(
            _widgetHighlightedTexts(
              t,
              find.byType(GlobalSearchHitCard),
              theme.selectionFill,
            ),
            <String>['WAL', 'wal'],
          );
        },
      );
    },
  );
}
