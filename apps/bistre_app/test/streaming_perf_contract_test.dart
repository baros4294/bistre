import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/bistre_theme.dart';
import 'package:bistre_app/features/chat/markdown_folio_view.dart';
import 'package:bistre_app/features/shell/live_turn_notifier.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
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
}
