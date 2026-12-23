import 'package:bistre_app/design/overlays/bistre_selection_controls.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/composer/composer_asides.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/screen/split_secondary_pane.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

Future<void> _selectAndOpenContextMenu(
  WidgetTester tester,
  Finder target,
) async {
  final rect = tester.getRect(target);
  final y = rect.height > 28 ? rect.top + 10 : rect.center.dy;
  final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
  await mouse.addPointer(location: Offset(rect.left + 2, y));
  await mouse.down(Offset(rect.left + 2, y));
  await mouse.moveTo(Offset(rect.right - 2, y));
  await mouse.up();
  await mouse.removePointer();
  await tester.pump();

  final rightClick = await tester.createGesture(
    kind: PointerDeviceKind.mouse,
    buttons: kSecondaryMouseButton,
  );
  final clickAt = Offset(rect.center.dx, y);
  await rightClick.addPointer(location: clickAt);
  await rightClick.down(clickAt);
  await rightClick.up();
  await rightClick.removePointer();
  await tester.pump();
}

void registerSelectionQuoteCases() {
  group('selection quote action', () {
    testWidgets(
      'BistreSelectableRegion shows Quote when text is selected, quotes full passage, and dismisses toolbar',
      (tester) async {
        final quoted = <String>[];
        const passage = 'Highlighted passage for quoting directly';
        await pumpThemed(
          tester,
          BistreSelectableRegion(
            onQuoteSelection: quoted.add,
            child: const Center(child: InkText(passage)),
          ),
          size: const Size(800, 600),
          settle: true,
        );

        await _selectAndOpenContextMenu(tester, find.text(passage));
        expect(find.text('Copy'), findsOneWidget);
        expect(find.text('Quote'), findsOneWidget);

        await tester.tap(find.text('Quote'));
        await tester.pump();
        expect(quoted, hasLength(1));
        expect(quoted.single, contains('Highlighted passage'));
        expect(find.text('Quote'), findsNothing);
      },
    );

    testWidgets(
      'Non-message buildBistreSelectableContextMenu and empty/whitespace selection omit Quote',
      (tester) async {
        const sample = 'Diagnostic log output';
        await pumpThemed(
          tester,
          const BistreSelectableRegion(child: Center(child: InkText(sample))),
          size: const Size(800, 600),
          settle: true,
        );
        await _selectAndOpenContextMenu(tester, find.text(sample));
        expect(find.text('Copy'), findsOneWidget);
        expect(find.text('Quote'), findsNothing);

        String? selected = '   \n\t  ';
        await pumpFresh(
          tester,
          SelectableRegion(
            selectionControls: BistreSelectionControls(),
            contextMenuBuilder: buildBistreSelectableContextMenuWithQuote(
              selectedText: () => selected,
              onQuote: (_) {},
            ),
            child: const Center(child: InkText('Whitespace selection test')),
          ),
          size: const Size(800, 600),
          settle: true,
        );
        await _selectAndOpenContextMenu(
          tester,
          find.text('Whitespace selection test'),
        );
        expect(find.text('Copy'), findsOneWidget);
        expect(find.text('Quote'), findsNothing);

        selected = null;
        await _selectAndOpenContextMenu(
          tester,
          find.text('Whitespace selection test'),
        );
        expect(find.text('Quote'), findsNothing);
      },
    );

    testWidgets(
      'quoteSelectedText preserves >96 chars and newlines, caps at 4000, and formats multi-line blockquote on submit',
      (tester) async {
        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        final ctrl = FolioController(
          gateway: gw,
          defaultThreadTitle: 'New chat',
        );
        addTearDown(ctrl.dispose);
        await ctrl.bootstrap('/tmp/bistre-quote-test');

        final longPassage =
            'Line one ${'alpha ' * 20}\r\nLine two ${'beta ' * 10}';
        expect(longPassage.length, greaterThan(96));

        ctrl.quoteSelectedText('   \n  ');
        expect(ctrl.quotedExcerpt, isNull);

        ctrl.quoteSelectedText(longPassage);
        expect(
          ctrl.quotedExcerpt,
          'Line one ${'alpha ' * 20}\nLine two ${'beta ' * 10}'.trim(),
        );

        await ctrl.submitPassage('Explain both lines');
        final sent =
            gw.callsTo('sendAndStreamReply').last.named['userContent']!
                as String;
        expect(
          sent,
          '> Line one ${'alpha ' * 20}\n'
                      '> Line two ${'beta ' * 10}'
                  .trim() +
              '\n\nExplain both lines',
        );

        ctrl.replyToPassage(longPassage);
        expect(ctrl.quotedExcerpt!.length, lessThanOrEqualTo(97));
        expect(ctrl.quotedExcerpt, endsWith('…'));

        ctrl.quoteSelectedText('a' * 4500);
        expect(ctrl.quotedExcerpt!.length, 4001);
        expect(ctrl.quotedExcerpt, endsWith('…'));
      },
    );

    testWidgets(
      'buildComposerQuoteBanner collapses multi-line quotes into a single-line preview',
      (tester) async {
        await pumpThemed(
          tester,
          Builder(
            builder: (context) => buildComposerQuoteBanner(
              context,
              quote: 'First line\n\nSecond line\r\nThird line',
              onClear: () {},
            ),
          ),
          size: const Size(600, 120),
          settle: true,
        );
        expect(
          find.textContaining('First line Second line Third line'),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'FolioMessageFeed and SplitSecondaryPane quote selected passages into composer and focus it',
      (tester) async {
        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        final primary = gw.seedThread(title: 'Primary', updatedAtMs: 2000);
        const primaryPassage =
            'Primary passage that is deliberately well over ninety-six characters long so full quoting is verified without clipping.';
        gw.seedNode(
          threadId: primary.id,
          role: 'assistant',
          content: primaryPassage,
        );
        final secondary = gw.seedThread(title: 'Reference', updatedAtMs: 1000);
        const secondaryPassage =
            'Secondary split-pane passage that is also over ninety-six characters long to verify quoting across panes cleanly.';
        gw.seedNode(
          threadId: secondary.id,
          role: 'assistant',
          content: secondaryPassage,
        );

        await withShell(tester, gw: gw, (s) async {
          s.controller.setSplitSecondaryThread(secondary.id);
          await pumpFrames(tester);

          final feed = tester.widget<FolioMessageFeed>(
            find.byType(FolioMessageFeed),
          );
          final split = tester.widget<SplitSecondaryPane>(
            find.byType(SplitSecondaryPane),
          );
          expect(feed.onQuoteSelection, isNotNull);
          expect(split.onQuoteSelection, isNotNull);

          final composer = tester.widget<FolioComposer>(
            find.byType(FolioComposer),
          );
          composer.focusNode.unfocus();
          await pumpFrames(tester);

          feed.onQuoteSelection!(primaryPassage);
          await pumpFrames(tester);
          expect(s.controller.quotedExcerpt, primaryPassage);
          expect(composer.focusNode.hasFocus, isTrue);

          composer.focusNode.unfocus();
          await pumpFrames(tester);

          final splitText = find.descendant(
            of: find.byType(SplitSecondaryPane),
            matching: find.textContaining('Secondary split-pane passage'),
          );
          await _selectAndOpenContextMenu(tester, splitText);
          expect(find.text('Quote'), findsOneWidget);
          await tester.tap(find.text('Quote'));
          await pumpFrames(tester);

          expect(
            s.controller.quotedExcerpt,
            contains('Secondary split-pane passage'),
          );
          expect(composer.focusNode.hasFocus, isTrue);
        });
      },
    );
  });
}
