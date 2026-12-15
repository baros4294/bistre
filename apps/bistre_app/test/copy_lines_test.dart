import 'package:bistre_app/design/layout/line_selection.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';

/// Copying selected reply text keeps the line breaks between paragraphs, list items and
/// code rows; long code paints in separate rows that must not run together.
void main() {
  testWidgets('copied text keeps its line breaks', (tester) async {
    final code = [for (var i = 1; i <= 10; i++) 'line $i'].join('\n');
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
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(size: Size(800, 900)),
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: BistreLocalizations(
            controller: loadShellCatalogs(),
            child: BistreTheme(
              data: BistreThemeData.warmSepia,
              child: Overlay(
                initialEntries: [
                  OverlayEntry(
                    builder: (_) => SelectableRegion(
                      selectionControls: emptyTextSelectionControls,
                      child: MarkdownFolioView(
                        markdown:
                            'First paragraph\n\nSecond paragraph\n\n```\n$code\n```',
                        onCopyCode: (_) {},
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
    await tester.pumpAndSettle();
    final inside = tester.element(find.byType(MarkdownFolioView));
    Actions.invoke(
      inside,
      const SelectAllTextIntent(SelectionChangedCause.keyboard),
    );
    await tester.pump();
    Actions.invoke(inside, CopySelectionTextIntent.copy);
    await tester.pump();
    expect(copied, contains('First paragraph\nSecond paragraph'));
    expect(
      copied,
      contains('line 8\nline 9'),
      reason: 'rows 8 and 9 paint apart',
    );
    expect(
      copied,
      isNot(contains('lines)')),
      reason: 'code card header line must not be copied with selected text',
    );
  });

  testWidgets(
    'LineSelection(appendOrder: true) preserves append order across monotonic growth and shrink-regrow',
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

      final chunks = ValueNotifier<List<String>>(<String>[
        'chunk 0',
        'chunk 1',
      ]);
      addTearDown(chunks.dispose);

      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(size: Size(800, 900)),
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: Overlay(
              initialEntries: [
                OverlayEntry(
                  builder: (_) => SelectableRegion(
                    selectionControls: emptyTextSelectionControls,
                    child: LineSelection(
                      appendOrder: true,
                      child: ValueListenableBuilder<List<String>>(
                        valueListenable: chunks,
                        builder: (_, list, _) => Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [for (final item in list) Text(item)],
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      for (var i = 2; i <= 5; i++) {
        chunks.value = <String>[...chunks.value, 'chunk $i'];
        await tester.pump();
      }

      Future<String?> copyAll() async {
        copied = null;
        final inside = tester.element(find.byType(LineSelection));
        Actions.invoke(
          inside,
          const SelectAllTextIntent(SelectionChangedCause.keyboard),
        );
        await tester.pump();
        Actions.invoke(inside, CopySelectionTextIntent.copy);
        await tester.pump();
        return copied;
      }

      expect(
        await copyAll(),
        'chunk 0\nchunk 1\nchunk 2\nchunk 3\nchunk 4\nchunk 5',
      );

      // Shrink and append fresh chunks: registration order still joins top-to-bottom.
      chunks.value = <String>['chunk 0', 'chunk 1'];
      await tester.pump();
      chunks.value = <String>['chunk 0', 'chunk 1', 'chunk A', 'chunk B'];
      await tester.pump();
      expect(await copyAll(), 'chunk 0\nchunk 1\nchunk A\nchunk B');
    },
  );

  testWidgets(
    'LineSelection(appendOrder: true) orders by registration instead of screen geometry',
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

      Future<String?> selectAndCopy({required bool appendOrder}) async {
        copied = null;
        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(size: Size(800, 900)),
            child: Directionality(
              textDirection: TextDirection.ltr,
              child: Overlay(
                key: ValueKey<bool>(appendOrder),
                initialEntries: [
                  OverlayEntry(
                    builder: (_) => SelectableRegion(
                      selectionControls: emptyTextSelectionControls,
                      child: LineSelection(
                        appendOrder: appendOrder,
                        child: const Column(
                          verticalDirection: VerticalDirection.up,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text('first'),
                            Text('second'),
                            Text('third'),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
        // Nested SelectionContainers (Text -> LineSelection -> SelectableRegion)
        // queue the outer registration via addPostFrameCallback after microtasks;
        // schedule a frame so that post-frame callback flushes in the test harness.
        tester.binding.scheduleFrame();
        await tester.pump();
        final inside = tester.element(find.byType(LineSelection));
        Actions.invoke(
          inside,
          const SelectAllTextIntent(SelectionChangedCause.keyboard),
        );
        await tester.pump();
        Actions.invoke(inside, CopySelectionTextIntent.copy);
        await tester.pump();
        return copied;
      }

      expect(
        await selectAndCopy(appendOrder: true),
        'first\nsecond\nthird',
        reason:
            'appendOrder uses registration order without screen-rect sorting',
      );
      expect(
        await selectAndCopy(appendOrder: false),
        'third\nsecond\nfirst',
        reason: 'default mode sorts by visual top-to-bottom geometry',
      );
    },
  );

  testWidgets(
    'streaming multi-chunk code fence copies every chunk in order with newlines',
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

      final l10n = loadShellCatalogs();
      final markdown = ValueNotifier<String>('');
      addTearDown(markdown.dispose);

      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(size: Size(800, 900)),
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: BistreLocalizations(
              controller: l10n,
              child: BistreTheme(
                data: BistreThemeData.warmSepia,
                child: Overlay(
                  initialEntries: [
                    OverlayEntry(
                      builder: (_) => SelectableRegion(
                        selectionControls: emptyTextSelectionControls,
                        child: SingleChildScrollView(
                          child: ValueListenableBuilder<String>(
                            valueListenable: markdown,
                            builder: (_, value, _) => MarkdownFolioView(
                              markdown: value,
                              onCopyCode: (_) {},
                            ),
                          ),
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

      final allLines = [for (var i = 1; i <= 25; i++) 'line $i'];
      for (final count in const <int>[4, 12, 25]) {
        markdown.value = '```dart\n${allLines.take(count).join('\n')}\n';
        await tester.pump();
      }

      final inside = tester.element(find.byType(MarkdownFolioView));
      Actions.invoke(
        inside,
        const SelectAllTextIntent(SelectionChangedCause.keyboard),
      );
      await tester.pump();
      Actions.invoke(inside, CopySelectionTextIntent.copy);
      await tester.pump();

      expect(copied, allLines.join('\n'));
    },
  );
}
