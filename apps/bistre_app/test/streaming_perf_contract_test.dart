import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/timeline/live_run_status_bar.dart';
import 'package:bistre_app/features/shell/controller/live_turn_notifier.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';

void main() {
  testWidgets(
    'incremental streaming prose + code parse produces identical output and stays cache-bounded',
    (tester) async {
      MarkdownFolioView.debugClearParseCache();

      const fullDoc = '''# Heading One

First paragraph with **bold**, *italic*, `inlineCode()`, and [a link](https://example.invalid).

- Bullet item one
- Bullet item two

> Quoted editorial line with \$x^2 + 1\$.

| Col A | Col B |
| --- | ---: |
| 10 | 20 |

```dart
void main() {
  print('hello');
}
```

Final concluding paragraph after code fence.''';

      // Feed 25-char chunks simulating live SSE prose + code fence arrival.
      final buf = StringBuffer();
      for (var i = 0; i < fullDoc.length; i += 25) {
        final end = (i + 25).clamp(0, fullDoc.length);
        buf.write(fullDoc.substring(i, end));
        MarkdownFolioView.debugParse(buf.toString());
      }

      // Bounded cache holds at most a few frames, never one copy per delta.
      expect(MarkdownFolioView.debugParseCacheEntries, lessThanOrEqualTo(4));
      expect(
        MarkdownFolioView.debugParseCacheChars,
        lessThanOrEqualTo(MarkdownFolioView.parseCacheMaxChars),
      );

      // Render final document and confirm every block kind mounts cleanly.
      final l10n = loadShellCatalogs();
      await tester.pumpWidget(
        BistreLocalizations(
          controller: l10n,
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: BistreTheme(
              data: BistreThemeData.warmSepia,
              child: SingleChildScrollView(
                child: MarkdownFolioView(markdown: fullDoc, onCopyCode: (_) {}),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      // Let KaTeX font loading finish before widget tree disposal.
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('Heading One'), findsOneWidget);
      expect(find.text('Col A'), findsOneWidget);
      expect(find.textContaining('Final concluding paragraph'), findsOneWidget);
    },
  );

  testWidgets(
    'streaming 40 prose deltas updates LiveTurnNotifier with zero FolioController rebuilds',
    (tester) async {
      final app = await ShellHarness.pump(tester);
      final tid = app.controller.activeThread!.id;

      app.gateway.emit(RunStartedEvent(threadId: tid, nodeId: 'stream-n1'));
      await tester.pump();

      var controllerNotifications = 0;
      void onCtrl() => controllerNotifications++;
      app.controller.addListener(onCtrl);
      addTearDown(() => app.controller.removeListener(onCtrl));

      for (var i = 0; i < 40; i++) {
        app.gateway.emit(
          DeltaBatchEvent(
            threadId: tid,
            nodeId: 'stream-n1',
            textDelta: 'chunk $i ',
          ),
        );
      }
      await tester.pump(const Duration(milliseconds: 20));
      app.controller.liveTurn.flush();
      await tester.pump();

      expect(
        controllerNotifications,
        0,
        reason: 'Streaming deltas must isolate to leaf LiveTurnNotifier only',
      );
      expect(app.controller.liveTurn.value?.text, contains('chunk 39'));
    },
  );

  test('LiveTurnNotifier accumulates large chunk streams cleanly with StringBuffer', () {
    final notifier = LiveTurnNotifier();
    notifier.start('t1', 'n1');
    for (var i = 0; i < 500; i++) {
      notifier.appendText('t1', 'word$i ');
      notifier.appendThinking('t1', 'step$i ');
    }
    notifier.flush();
    expect(notifier.value?.text, contains('word499'));
    expect(notifier.value?.thinking, contains('step499'));
    notifier.dispose();
  });

  test('LiveTurnNotifier incremental word counts match full scan across splits, Unicode whitespace, seed, start, and clear', () {
    final notifier = LiveTurnNotifier();
    addTearDown(notifier.dispose);

    notifier.start('t1', 'n1');
    expect(notifier.value?.textWordCount, 0);
    expect(notifier.value?.thinkingWordCount, 0);
    expect(notifier.value?.resolvedTextWordCount, 0);
    expect(notifier.value?.resolvedThinkingWordCount, 0);

    const textDeltas = <(String, int)>[
      ('   ', 0),
      ('\t\r\n', 0),
      ('hel', 1),
      ('lo', 1),
      ('  ', 1),
      ('wo', 2),
      ('rld', 2),
      ('\u00A0', 2),
      ('next', 3),
      ('\u2003\u3000', 3),
      ('final', 4),
      ('\uFEFF', 4),
      ('end', 5),
    ];
    for (final (delta, expected) in textDeltas) {
      notifier.appendText('t1', delta);
      final turn = notifier.value!;
      expect(turn.textWordCount, expected);
      expect(turn.textWordCount, countLiveTurnWords(turn.text));
      expect(turn.thinkingWordCount, 0);
    }

    const thinkingDeltas = <(String, int)>[
      ('th', 1),
      ('ink', 1),
      ('\u2028', 1),
      ('mo', 2),
      ('re', 2),
    ];
    for (final (delta, expected) in thinkingDeltas) {
      notifier.appendThinking('t1', delta);
      final turn = notifier.value!;
      expect(turn.thinkingWordCount, expected);
      expect(turn.thinkingWordCount, countLiveTurnWords(turn.thinking));
      expect(turn.textWordCount, 5);
    }

    const unicodeSpaces = <int>[
      0x09,
      0x0A,
      0x0B,
      0x0C,
      0x0D,
      0x20,
      0x00A0,
      0x1680,
      0x2000,
      0x2001,
      0x2002,
      0x2003,
      0x2004,
      0x2005,
      0x2006,
      0x2007,
      0x2008,
      0x2009,
      0x200A,
      0x2028,
      0x2029,
      0x202F,
      0x205F,
      0x3000,
      0xFEFF,
    ];
    for (final unit in unicodeSpaces) {
      final ws = String.fromCharCode(unit);
      expect(countLiveTurnWords(ws), 0, reason: 'U+${unit.toRadixString(16)}');
      expect(
        countLiveTurnWords('a${ws}b'),
        2,
        reason: 'U+${unit.toRadixString(16)}',
      );
    }

    // seed() sets both counts and boundary state so a mid-word continuation never double-counts.
    notifier.seed(text: 'alpha be', thinking: 'step o');
    expect(notifier.value?.textWordCount, 2);
    expect(notifier.value?.thinkingWordCount, 2);
    notifier.appendText('t1', 'ta gamma');
    notifier.appendThinking('t1', 'ne two');
    expect(notifier.value?.textWordCount, 3);
    expect(notifier.value?.thinkingWordCount, 3);

    // start() after a turn ending mid-word resets both counts and the in-word flag.
    notifier.start('t1', 'n2');
    expect(notifier.value?.textWordCount, 0);
    expect(notifier.value?.thinkingWordCount, 0);
    notifier.appendText('t1', 'fresh');
    expect(notifier.value?.textWordCount, 1);

    // clear() resets active value and internal counters cleanly.
    notifier.clear();
    expect(notifier.value, isNull);
    notifier.start('t2', 'n3');
    notifier.appendText('t2', 'after');
    expect(notifier.value?.textWordCount, 1);
  });

  test('LiveTurn.copyWith clears stale word counts when text or thinking changes without an explicit count', () {
    const base = LiveTurn(
      threadId: 't1',
      nodeId: 'n1',
      text: 'one two',
      thinking: 'hmm',
      textWordCount: 2,
      thinkingWordCount: 1,
    );

    final textChanged = base.copyWith(text: 'a b c d');
    expect(textChanged.textWordCount, isNull);
    expect(textChanged.resolvedTextWordCount, 4);
    expect(textChanged.thinkingWordCount, 1);

    final thinkingChanged = base.copyWith(thinking: 'x y z');
    expect(thinkingChanged.thinkingWordCount, isNull);
    expect(thinkingChanged.resolvedThinkingWordCount, 3);
    expect(thinkingChanged.textWordCount, 2);

    final metaOnly = base.copyWith(runStartedAtMs: 12345);
    expect(metaOnly.textWordCount, 2);
    expect(metaOnly.thinkingWordCount, 1);

    final explicit = base.copyWith(text: 'one two three', textWordCount: 3);
    expect(explicit.textWordCount, 3);

    const uncached = LiveTurn(
      threadId: 't1',
      nodeId: 'n1',
      text: '  hi\u3000there ',
      thinking: 'one\ntwo',
    );
    expect(uncached.textWordCount, isNull);
    expect(uncached.resolvedTextWordCount, 2);
    expect(uncached.resolvedThinkingWordCount, 2);
  });

  testWidgets(
    'LiveTurnNotifier maintains exact incremental word counts during paced and throttled VSync frames',
    (tester) async {
      final live = LiveTurnNotifier()..shouldPace = () => true;
      addTearDown(live.dispose);
      live.start('t1', 'n1');
      const fullText = 'alpha beta gamma delta epsilon';
      const fullThinking = 'first second third';
      live.appendText('t1', fullText);
      live.appendThinking('t1', fullThinking);

      var partialFrames = 0;
      for (var i = 0; i < 60; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        final turn = live.value!;
        expect(turn.textWordCount, countLiveTurnWords(turn.text));
        expect(turn.thinkingWordCount, countLiveTurnWords(turn.thinking));
        if (turn.text.isNotEmpty && turn.text.length < fullText.length) {
          partialFrames++;
        }
        if (turn.text == fullText && turn.thinking == fullThinking) break;
      }
      expect(partialFrames, greaterThan(0));
      expect(live.value?.text, fullText);
      expect(live.value?.textWordCount, 5);
      expect(live.value?.thinking, fullThinking);
      expect(live.value?.thinkingWordCount, 3);

      // Low-memory throttled unpaced mode also accumulates across frames without double-counting.
      live.shouldPace = () => false;
      live
        ..minInterval = const Duration(milliseconds: 33)
        ..start('t1', 'n2');
      live.appendText('t1', 'hel');
      await tester.pump(const Duration(milliseconds: 16));
      expect(live.value?.textWordCount, 1);
      live.appendText('t1', 'lo wo');
      await tester.pump(const Duration(milliseconds: 40));
      expect(live.value?.textWordCount, 2);
      live.appendText('t1', 'rld');
      await tester.pump(const Duration(milliseconds: 40));
      expect(live.value?.text, 'hello world');
      expect(live.value?.textWordCount, 2);
    },
  );

  testWidgets(
    'InlineLiveRunStatus displays live word count and stays excluded from text selection',
    (tester) async {
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String?;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      final app = await ShellHarness.pump(tester);
      final tid = app.controller.activeThread!.id;
      app.gateway.emit(RunStartedEvent(threadId: tid, nodeId: 'live-status-1'));
      app.gateway.emit(
        DeltaBatchEvent(
          threadId: tid,
          nodeId: 'live-status-1',
          textDelta: 'one tw',
        ),
      );
      app.gateway.emit(
        DeltaBatchEvent(
          threadId: tid,
          nodeId: 'live-status-1',
          textDelta: 'o three',
        ),
      );
      await tester.pump(const Duration(milliseconds: 20));
      app.controller.liveTurn.flush();
      await tester.pump();

      final expectedWords = app.t(
        L10nKey.chatStatusWordCount,
        <String, Object?>{'count': 3},
      );
      expect(
        find.descendant(
          of: find.byType(InlineLiveRunStatus),
          matching: find.textContaining(expectedWords),
        ),
        findsOneWidget,
      );

      // Selecting all in a SelectableRegion wrapping InlineLiveRunStatus must skip status text.
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(size: Size(800, 600)),
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: BistreLocalizations(
              controller: app.l10n,
              child: BistreTheme(
                data: BistreThemeData.warmSepia,
                child: Overlay(
                  initialEntries: [
                    OverlayEntry(
                      builder: (_) => SelectableRegion(
                        selectionControls: emptyTextSelectionControls,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text('Selectable body'),
                            ListenableBuilder(
                              listenable: app.controller,
                              builder: (_, _) => InlineLiveRunStatus(
                                controller: app.controller,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final inside = tester.element(find.text('Selectable body'));
      Actions.invoke(
        inside,
        const SelectAllTextIntent(SelectionChangedCause.keyboard),
      );
      await tester.pump();
      Actions.invoke(inside, CopySelectionTextIntent.copy);
      await tester.pump();

      expect(copied, 'Selectable body');
      expect(copied, isNot(contains(expectedWords)));

      app.gateway.emit(
        RunFinishedEvent(
          threadId: tid,
          nodeId: 'live-status-1',
          cancelled: false,
        ),
      );
      await tester.pumpAndSettle();
    },
  );
}
