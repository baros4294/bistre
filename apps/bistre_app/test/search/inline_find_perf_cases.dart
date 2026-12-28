import 'dart:async';
import 'dart:math' as math;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/feed/folio_passage_item.dart';
import 'package:bistre_app/features/chat/feed/search_highlight_spans.dart';
import 'package:bistre_app/features/chat/overlays/message_nav_rail.dart';
import 'package:bistre_app/features/shell/controller/shell_search_coordinator.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

({
  int smallMatchCount,
  int largeMatchCount,
  int minSmallUs,
  int minLargeUs,
  List<int> smallSamples,
  List<int> largeSamples,
})
_measureInlineFindScaling(
  List<EngineNode> smallNodes,
  List<EngineNode> largeNodes,
) {
  (int, int) runOnce(List<EngineNode> nodes) {
    final sw = Stopwatch()..start();
    final matches = buildInlineFindMatches(
      visibleNodes: nodes,
      ftsHits: const <EngineSearchHit>[],
      query: 'e',
    );
    sw.stop();
    return (matches.length, sw.elapsedMicroseconds);
  }

  // Warm up both sizes so JIT compilation and heap growth settle before timing.
  for (var i = 0; i < 2; i++) {
    runOnce(smallNodes);
    runOnce(largeNodes);
  }

  var smallMatchCount = 0;
  var largeMatchCount = 0;
  final smallSamples = <int>[];
  final largeSamples = <int>[];
  for (var i = 0; i < 7; i++) {
    if (i.isEven) {
      final small = runOnce(smallNodes);
      final large = runOnce(largeNodes);
      smallMatchCount = small.$1;
      largeMatchCount = large.$1;
      smallSamples.add(small.$2);
      largeSamples.add(large.$2);
    } else {
      final large = runOnce(largeNodes);
      final small = runOnce(smallNodes);
      largeMatchCount = large.$1;
      smallMatchCount = small.$1;
      largeSamples.add(large.$2);
      smallSamples.add(small.$2);
    }
  }
  return (
    smallMatchCount: smallMatchCount,
    largeMatchCount: largeMatchCount,
    minSmallUs: smallSamples.reduce(math.min),
    minLargeUs: largeSamples.reduce(math.min),
    smallSamples: smallSamples,
    largeSamples: largeSamples,
  );
}

void registerInlineFindPerfTests() {
  group('inline find counting, scaling, and rebuild isolation', () {
    test('countSearchMatches and compiled counting match findSearchMatchRanges across edge cases', () {
      const cases = <(String, String)>[
        ('alpha Alpha ALPHA', 'alpha'),
        ('aaaaa', 'aa'),
        ('ababa babab aba', 'aba'),
        ('foo bar baz', 'baz foo'),
        ('foobar foo bar', 'foo foobar'),
        ('Äpfel und äpfel', 'äpfel'),
        ('Σίγμα σίγμα', 'σίγμα'),
        ('no match here', 'xyz'),
        ('   ', '   '),
        ('non empty', ''),
        ('', 'needle'),
      ];
      for (final (text, query) in cases) {
        final expected = findSearchMatchRanges(text, query).length;
        expect(countSearchMatches(text, query), expected);
        final compiled = compileSearchQuery(query);
        final compiledCount = compiled == null
            ? 0
            : countCompiledSearchMatches(text, compiled);
        expect(compiledCount, expected);
      }
    });

    test('buildInlineFindMatches preserves chronological order, unloaded hits, and linear scaling', () {
      final ordered = buildInlineFindMatches(
        visibleNodes: const <EngineNode>[
          EngineNode(
            id: 'b-same-ts',
            threadId: 't1',
            role: 'assistant',
            content: 'hit one and hit two',
            createdAtMs: 200,
          ),
          EngineNode(
            id: 'a-same-ts',
            threadId: 't1',
            role: 'user',
            content: 'hit three',
            createdAtMs: 200,
          ),
          EngineNode(
            id: 'tool-skip',
            threadId: 't1',
            role: 'tool',
            content: 'hit ignored',
            createdAtMs: 150,
          ),
          EngineNode(
            id: 'early-loaded',
            threadId: 't1',
            role: 'user',
            content: 'hit zero',
            createdAtMs: 100,
          ),
        ],
        ftsHits: const <EngineSearchHit>[
          EngineSearchHit(
            nodeId: 'u-b',
            threadId: 't1',
            role: 'assistant',
            snippet: 'hit',
            createdAtMs: 150,
          ),
          EngineSearchHit(
            nodeId: 'u-a',
            threadId: 't1',
            role: 'user',
            snippet: 'hit',
            createdAtMs: 150,
          ),
          EngineSearchHit(
            nodeId: 'early-loaded',
            threadId: 't1',
            role: 'user',
            snippet: 'hit',
            createdAtMs: 100,
          ),
        ],
        query: 'hit',
      );
      expect(
        ordered.map((m) => '${m.nodeId}:${m.occurrenceInNode}:${m.isLoaded}'),
        const <String>[
          'early-loaded:0:true',
          'u-a:0:false',
          'u-b:0:false',
          'b-same-ts:0:true',
          'b-same-ts:1:true',
          'a-same-ts:0:true',
        ],
      );

      List<EngineNode> makeThread(int repeats) => List<EngineNode>.generate(
        60,
        (i) => EngineNode(
          id: 'n-$i',
          threadId: 't-scale',
          role: i.isEven ? 'user' : 'assistant',
          content: 'edge element example ' * repeats,
          createdAtMs: 1000 + i,
        ),
      );
      final smallNodes = makeThread(100);
      final largeNodes = makeThread(400);
      final timing = _measureInlineFindScaling(smallNodes, largeNodes);

      expect(timing.smallMatchCount, 60 * 100 * 7);
      expect(timing.largeMatchCount, 60 * 400 * 7);
      expect(
        timing.minLargeUs,
        lessThan(timing.minSmallUs * 8 + 10000),
        reason:
            'Expected linear scaling for 4x input: '
            'minSmallUs=${timing.minSmallUs}, minLargeUs=${timing.minLargeUs}, '
            'smallSamples=${timing.smallSamples}, '
            'largeSamples=${timing.largeSamples}',
      );
    });

    testWidgets(
      'Inline find debounces rapid keystrokes, skips redundant FTS publish, and isolates feed rebuilds',
      (t) async {
        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        final thread = gw.seedThread(title: 'Isolation', updatedAtMs: 9000);
        String? parent;
        final matchingIds = <String>{};
        for (var i = 0; i < 6; i++) {
          final content = i == 1 || i == 4
              ? 'target needle occurrence in message $i'
              : 'plain unrelated message body $i';
          final node = gw.seedNode(
            threadId: thread.id,
            role: i.isEven ? 'user' : 'assistant',
            parentId: parent,
            content: content,
          );
          if (i == 1 || i == 4) matchingIds.add(node.id);
          parent = node.id;
        }

        await withShell(t, gw: gw, (s) async {
          final c = s.controller;
          c.toggleSearchPanel();
          await pumpFrames(t, 4);
          expect(find.byType(MessageNavRail), findsOneWidget);

          var searchNotifications = 0;
          void countNotify() => searchNotifications++;
          c.search.addListener(countNotify);

          // Rapid keystrokes coalesce behind the 50 ms inline scan debounce.
          unawaited(c.updateSearch('n'));
          unawaited(c.updateSearch('ne'));
          unawaited(c.updateSearch('nee'));
          unawaited(c.updateSearch('needle'));
          expect(c.threadSearchController.searchMatches, isEmpty);
          await t.pump(const Duration(milliseconds: 55));
          expect(c.threadSearchController.searchMatches.length, 2);
          final countAfterInline = searchNotifications;

          // FTS5 finishes with no unloaded hits: no redundant second publish.
          await t.pump(const Duration(milliseconds: 120));
          expect(searchNotifications, countAfterInline);
          await pumpFrames(t, 4);

          var feedRebuilds = 0;
          var navRailRebuilds = 0;
          var nonMatchingPassageRebuilds = 0;
          var highlightScopeRebuilds = 0;
          final prevOnRebuild = debugOnRebuildDirtyWidget;
          debugOnRebuildDirtyWidget = (Element e, bool builtOnce) {
            if (e.widget is FolioMessageFeed) feedRebuilds++;
            if (e.widget is MessageNavRail) navRailRebuilds++;
            if (e.widget case final PassageItem p) {
              if (!matchingIds.contains(p.node.id)) {
                nonMatchingPassageRebuilds++;
              }
            }
            if (e.widget is SearchHighlightScope) highlightScopeRebuilds++;
            prevOnRebuild?.call(e, builtOnce);
          };
          try {
            // Search notifications update only affected SearchHighlightScope nodes.
            c.search.step(1);
            await pumpFrames(t, 4);
            c.search.step(-1);
            await pumpFrames(t, 4);
            unawaited(c.updateSearch('occurrence', revealMatch: false));
            await t.pump(const Duration(milliseconds: 180));
            await pumpFrames(t, 4);
            await c.updateSearch('');
            await pumpFrames(t, 4);
            expect(c.threadSearchController.searchMatches, isEmpty);
          } finally {
            debugOnRebuildDirtyWidget = prevOnRebuild;
            c.search.removeListener(countNotify);
          }

          expect(feedRebuilds, 0);
          expect(navRailRebuilds, 0);
          expect(nonMatchingPassageRebuilds, 0);
          expect(highlightScopeRebuilds, greaterThan(0));
        });
      },
    );
  });
}
