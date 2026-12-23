import 'package:bistre_app/design/controls/bistre_selection_frame.dart';
import 'package:bistre_app/design/controls/press_feedback.dart';
import 'package:bistre_app/design/layout/line_selection.dart';
import 'package:bistre_app/design/overlays/bistre_selection_controls.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/markdown/code_wrap_scope.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/chat/timeline/turn_timeline.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/settings/appearance/appearance_settings_rows.dart';
import 'package:bistre_app/features/settings/library/assistant_icon_tile.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';
import 'selection_quote_cases.dart';

List<String?> _mockClipboard(WidgetTester tester) {
  final box = <String?>[null];
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    SystemChannels.platform,
    (call) async {
      if (call.method == 'Clipboard.setData') {
        box[0] = (call.arguments as Map<Object?, Object?>)['text'] as String?;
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
  return box;
}

Future<void> _pumpSelectable(
  WidgetTester tester,
  Widget child, {
  Key? overlayKey,
  Size size = const Size(800, 900),
  TextSelectionControls? controls,
  SelectableRegionContextMenuBuilder? menuBuilder,
  bool settle = false,
}) => pumpThemed(
  tester,
  Overlay(
    key: overlayKey,
    initialEntries: <OverlayEntry>[
      OverlayEntry(
        builder: (_) => SelectableRegion(
          selectionControls: controls ?? emptyTextSelectionControls,
          contextMenuBuilder: menuBuilder,
          child: child,
        ),
      ),
    ],
  ),
  size: size,
  withOverlay: false,
  settle: settle,
);

Future<String?> _copyAll(
  WidgetTester tester,
  List<String?> clip,
  Finder target,
) async {
  clip[0] = null;
  final el = tester.element(target);
  Actions.invoke(el, const SelectAllTextIntent(SelectionChangedCause.keyboard));
  await tester.pump();
  Actions.invoke(el, CopySelectionTextIntent.copy);
  await tester.pump();
  return clip[0];
}

void main() {
  group('copy and line selection', () {
    testWidgets('copied text keeps its line breaks', (tester) async {
      final code = <String>[for (var i = 1; i <= 10; i++) 'line $i'].join('\n');
      final clip = _mockClipboard(tester);
      await _pumpSelectable(
        tester,
        MarkdownFolioView(
          markdown: 'First paragraph\n\nSecond paragraph\n\n```\n$code\n```',
          onCopyCode: (_) {},
        ),
        settle: true,
      );
      final copied = await _copyAll(
        tester,
        clip,
        find.byType(MarkdownFolioView),
      );
      expect(copied, contains('First paragraph\nSecond paragraph'));
      expect(copied, contains('line 8\nline 9'), reason: 'rows 8/9 apart');
      expect(copied, isNot(contains('lines)')), reason: 'header not copied');
    });

    testWidgets(
      'LineSelection(appendOrder: true) preserves append order across monotonic growth and shrink-regrow',
      (tester) async {
        final clip = _mockClipboard(tester);
        final chunks = ValueNotifier<List<String>>(<String>[
          'chunk 0',
          'chunk 1',
        ]);
        addTearDown(chunks.dispose);
        await _pumpSelectable(
          tester,
          LineSelection(
            appendOrder: true,
            child: ValueListenableBuilder<List<String>>(
              valueListenable: chunks,
              builder: (_, list, _) => Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[for (final item in list) Text(item)],
              ),
            ),
          ),
        );
        for (var i = 2; i <= 5; i++) {
          chunks.value = <String>[...chunks.value, 'chunk $i'];
          await tester.pump();
        }
        expect(
          await _copyAll(tester, clip, find.byType(LineSelection)),
          'chunk 0\nchunk 1\nchunk 2\nchunk 3\nchunk 4\nchunk 5',
        );
        chunks.value = <String>['chunk 0', 'chunk 1'];
        await tester.pump();
        chunks.value = <String>['chunk 0', 'chunk 1', 'chunk A', 'chunk B'];
        await tester.pump();
        expect(
          await _copyAll(tester, clip, find.byType(LineSelection)),
          'chunk 0\nchunk 1\nchunk A\nchunk B',
        );
      },
    );

    testWidgets(
      'LineSelection(appendOrder: true) orders by registration instead of screen geometry',
      (tester) async {
        final clip = _mockClipboard(tester);
        Future<String?> run({required bool appendOrder}) async {
          await _pumpSelectable(
            tester,
            LineSelection(
              appendOrder: appendOrder,
              child: const Column(
                verticalDirection: VerticalDirection.up,
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text('first'),
                  Text('second'),
                  Text('third'),
                ],
              ),
            ),
            overlayKey: ValueKey<bool>(appendOrder),
          );
          tester.binding.scheduleFrame();
          await tester.pump();
          return _copyAll(tester, clip, find.byType(LineSelection));
        }

        expect(await run(appendOrder: true), 'first\nsecond\nthird');
        expect(await run(appendOrder: false), 'third\nsecond\nfirst');
      },
    );

    testWidgets(
      'streaming multi-chunk code fence copies every chunk in order with newlines',
      (tester) async {
        final clip = _mockClipboard(tester);
        final md = ValueNotifier<String>('');
        addTearDown(md.dispose);
        await _pumpSelectable(
          tester,
          SingleChildScrollView(
            child: ValueListenableBuilder<String>(
              valueListenable: md,
              builder: (_, v, _) =>
                  MarkdownFolioView(markdown: v, onCopyCode: (_) {}),
            ),
          ),
        );
        final lines = <String>[for (var i = 1; i <= 25; i++) 'line $i'];
        for (final n in const <int>[4, 12, 25]) {
          md.value = '```dart\n${lines.take(n).join('\n')}\n';
          await tester.pump();
        }
        expect(
          await _copyAll(tester, clip, find.byType(MarkdownFolioView)),
          lines.join('\n'),
        );
      },
    );

    testWidgets(
      'live tail delta does not dirty frozen completed bucket semantics and preserves all text',
      (tester) async {
        final semantics = tester.ensureSemantics();
        final md = ValueNotifier<String>('');
        addTearDown(md.dispose);
        try {
          await _pumpSelectable(
            tester,
            SingleChildScrollView(
              child: ValueListenableBuilder<String>(
                valueListenable: md,
                builder: (_, v, _) =>
                    MarkdownFolioView(markdown: v, onCopyCode: (_) {}),
              ),
            ),
          );
          final lines = <String>[for (var i = 1; i <= 71; i++) 'line $i'];
          md.value = '```rust\n${lines.take(70).join('\n')}\n';
          await tester.pump();

          final bucketZero = find.byKey(const ValueKey<int>(0));
          expect(bucketZero, findsOneWidget);
          final bucketSem = tester.renderObject<RenderSemanticsAnnotations>(
            find
                .descendant(of: bucketZero, matching: find.byType(Semantics))
                .first,
          );
          final frozenNode = bucketSem.debugSemantics;
          expect(frozenNode, isNotNull);
          final frozenParagraphs = tester
              .renderObjectList<RenderParagraph>(
                find.descendant(
                  of: bucketZero,
                  matching: find.byType(RichText),
                ),
              )
              .toList();
          expect(frozenParagraphs.length, 8);

          md.value = '```rust\n${lines.join('\n')}\n';
          await tester.pump(null, EnginePhase.layout);

          expect(bucketSem.debugNeedsSemanticsUpdate, isFalse);
          for (final paragraph in frozenParagraphs) {
            expect(paragraph.debugNeedsSemanticsUpdate, isFalse);
          }

          final owner = bucketSem.owner!;
          owner
            ..flushCompositingBits()
            ..flushPaint()
            ..flushSemantics();
          expect(identical(bucketSem.debugSemantics, frozenNode), isTrue);

          final labels = <String>[];
          bool collect(SemanticsNode node) {
            if (node.label.isNotEmpty) labels.add(node.label);
            node.visitChildren(collect);
            return true;
          }

          owner.semanticsOwner!.rootSemanticsNode!.visitChildren(collect);
          final joined = labels.join('\n');
          final idx1 = joined.indexOf('line 1');
          final idx64 = joined.indexOf('line 64');
          final idx65 = joined.indexOf('line 65');
          final idx71 = joined.indexOf('line 71');
          expect(idx1, greaterThanOrEqualTo(0));
          expect(idx64, greaterThan(idx1));
          expect(idx65, greaterThan(idx64));
          expect(idx71, greaterThan(idx65));
        } finally {
          semantics.dispose();
        }
      },
    );

    testWidgets(
      'CodeChunkColumn keeps live tail RenderParagraph mounted across 8-line commit and copies in order',
      (tester) async {
        final clip = _mockClipboard(tester);
        final md = ValueNotifier<String>('');
        addTearDown(md.dispose);
        await _pumpSelectable(
          tester,
          SingleChildScrollView(
            child: ValueListenableBuilder<String>(
              valueListenable: md,
              builder: (_, v, _) =>
                  MarkdownFolioView(markdown: v, onCopyCode: (_) {}),
            ),
          ),
        );
        final lines = <String>[for (var i = 1; i <= 11; i++) 'line $i'];
        md.value = '```rust\n${lines.take(5).join('\n')}\n';
        await tester.pump();

        final chunkTexts = find.descendant(
          of: find.byType(CodeChunkColumn),
          matching: find.byType(RichText),
        );
        expect(chunkTexts, findsOneWidget);
        final tailBefore = tester.renderObject<RenderParagraph>(chunkTexts);

        md.value = '```rust\n${lines.join('\n')}\n';
        await tester.pump();
        tester.binding.scheduleFrame();
        await tester.pump();

        expect(chunkTexts, findsNWidgets(2));
        final tailAfter = tester.renderObject<RenderParagraph>(chunkTexts.last);
        expect(identical(tailAfter, tailBefore), isTrue);
        expect(
          await _copyAll(tester, clip, find.byType(MarkdownFolioView)),
          lines.join('\n'),
        );
      },
    );
  });

  group('blockquote recursive markdown', () {
    late CodeWrapOverrides overrides;
    setUp(() => overrides = CodeWrapOverrides());
    tearDown(() => overrides.dispose());

    Future<void> pumpQuote(
      WidgetTester tester,
      String markdown, [
      String locale = 'en',
      double scale = 1.0,
      double width = 360,
    ]) => pumpThemed(
      tester,
      CodeWrapScope(
        wrapByDefault: true,
        overrides: overrides,
        child: SingleChildScrollView(
          child: SizedBox(
            width: width,
            child: MarkdownFolioView(markdown: markdown, onCopyCode: (_) {}),
          ),
        ),
      ),
      size: Size(width, 800),
      textScale: scale,
      locale: locale,
      withOverlay: false,
    );

    testWidgets(
      'renders lists, headings, code, and nested quotes across phone, 200%, and RTL',
      (tester) async {
        const richQuote =
            '> ### Quoted heading\n>\n'
            '> - Dash bullet with **bold**\n'
            '> * Star bullet with `inline_code`\n'
            '> + Plus bullet item\n>\n'
            '> 1. Ordered first\n> 2. Ordered second\n>\n'
            '> > Nested quote body\n>\n'
            '> ```dart\n> final x = 42;\n> ```\n';
        for (final (locale, scale, width) in const <(String, double, double)>[
          ('en', 1.0, 360),
          ('en', 2.0, 360),
          ('ar', 1.0, 960),
        ]) {
          await pumpQuote(tester, richQuote, locale, scale, width);
          expect(tester.takeException(), isNull);
          final texts = tester
              .widgetList<RichText>(find.byType(RichText))
              .map((r) => r.text.toPlainText())
              .toList();
          final joined = texts.join('\n');
          expect(texts.where((t) => t == '•').length, 3);
          for (final want in const <String>[
            'Quoted heading',
            'Dash bullet with bold',
            'Star bullet with ',
            'inline_code',
            'Plus bullet item',
            'Ordered first',
            'Ordered second',
            'Nested quote body',
            'final x = 42;',
          ]) {
            expect(joined, contains(want));
          }
          for (final bad in const <String>[
            '### Quoted heading',
            '- Dash bullet',
            '> Nested quote body',
          ]) {
            expect(joined, isNot(contains(bad)));
          }
        }
      },
    );

    testWidgets('deeply nested blockquotes stay bounded without overflowing', (
      tester,
    ) async {
      await pumpQuote(tester, '${'> ' * 12}Deep leaf text');
      expect(tester.takeException(), isNull);
      expect(
        find.textContaining('Deep leaf text', findRichText: true),
        findsOneWidget,
      );
    });
  });

  group('mobile selection toolbar & touch handles', () {
    const toolbar = Size(180, 44);
    Offset toolbarAt(Offset primary, Offset secondary) =>
        computeBistreSelectionToolbarOffset(
          viewportSize: const Size(400, 800),
          toolbarSize: toolbar,
          primaryAnchor: primary,
          secondaryAnchor: secondary,
          topInset: 44,
          bottomInset: 24,
        );

    test('places toolbar above anchor, flips below with 36 px handle clearance, and pins to safe top inset', () {
      final above = toolbarAt(const Offset(200, 300), const Offset(240, 340));
      expect(above.dy + toolbar.height, lessThanOrEqualTo(284));
      expect(above.dy, greaterThanOrEqualTo(52));

      final below = toolbarAt(const Offset(200, 70), const Offset(240, 120));
      expect(below.dy, greaterThanOrEqualTo(156));
      expect(below.dy + toolbar.height, lessThanOrEqualTo(800 - 24 - 8));

      final pinned = toolbarAt(const Offset(200, 60), const Offset(200, 760));
      expect(pinned.dy, closeTo(52, 0.01));
    });

    testWidgets(
      'touch handles have 32x32 opaque hit target and centered anchor',
      (tester) async {
        final controls = BistreSelectionControls();
        expect(controls.getHandleSize(20), const Size(32, 32));
        expect(
          controls.getHandleAnchor(TextSelectionHandleType.left, 20),
          const Offset(16, 4),
        );
        await pumpThemed(
          tester,
          Builder(
            builder: (ctx) => Center(
              child: controls.buildHandle(
                ctx,
                TextSelectionHandleType.left,
                20,
              ),
            ),
          ),
          withOverlay: false,
        );
        expect(tester.getSize(find.byType(SizedBox).first), const Size(32, 32));
      },
    );
  });

  testWidgets(
    'hovering button text inside SelectableRegion keeps click cursor while drag still selects text',
    (tester) async {
      final clip = _mockClipboard(tester);
      const steps = <TurnTimelineStep>[
        ToolTimelineStep(
          entry: ToolActivityEntry(
            id: 'call_1',
            toolName: 'web_search',
            summary: 'Search web query',
            status: 'completed',
            durationMs: 32000,
          ),
        ),
      ];
      await _pumpSelectable(
        tester,
        Align(
          alignment: AlignmentDirectional.topStart,
          child: Padding(
            padding: const EdgeInsetsDirectional.all(24),
            child: SizedBox(
              width: 600,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                spacing: 12,
                children: <Widget>[
                  UnifiedThinkingToolDrawer(
                    steps: steps,
                    totalDurationMs: 32000,
                    onCopyCode: (_) {},
                  ),
                  EngravedButton(
                    label: '53 Sources',
                    compact: true,
                    onPressed: () {},
                  ),
                  const EngravedButton(
                    label: 'Disabled Action',
                    compact: true,
                    onPressed: null,
                  ),
                  InkChip(
                    label: 'Filter Chip',
                    selected: false,
                    onSelected: () {},
                  ),
                  PressableArea(
                    label: 'Result Row',
                    onPressed: () {},
                    child: const InkText('Result Row'),
                  ),
                  const InkText('Regular selectable prose'),
                ],
              ),
            ),
          ),
        ),
        size: const Size(900, 700),
        controls: BistreSelectionControls(),
        menuBuilder: buildBistreSelectableContextMenu,
        settle: true,
      );

      final pointer = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await pointer.addPointer(location: Offset.zero);
      addTearDown(pointer.removePointer);

      for (final (target, expected) in <(Finder, MouseCursor)>[
        (find.text('53 Sources'), SystemMouseCursors.click),
        (find.text('Disabled Action'), SystemMouseCursors.basic),
        (find.text('Filter Chip'), SystemMouseCursors.click),
        (find.text('Result Row'), SystemMouseCursors.click),
        (
          find.textContaining('Explored 1 web search'),
          SystemMouseCursors.click,
        ),
        (find.text('Regular selectable prose'), SystemMouseCursors.text),
      ]) {
        await pointer.moveTo(tester.getCenter(target));
        await tester.pump();
        expect(
          RendererBinding.instance.mouseTracker.debugDeviceActiveCursor(1),
          expected,
        );
      }

      final rect = tester.getRect(find.text('53 Sources'));
      await pointer.down(Offset(rect.left + 2, rect.center.dy));
      await pointer.moveTo(Offset(rect.right - 2, rect.center.dy));
      await pointer.up();
      await tester.pump();
      Actions.invoke(
        tester.element(find.text('53 Sources')),
        CopySelectionTextIntent.copy,
      );
      await tester.pump();
      expect(clip[0], isNotNull);
      expect(clip[0], contains('Sources'));
    },
  );

  Border frameBorder(WidgetTester tester, Finder root) {
    final box = find.descendant(
      of: root,
      matching: find.byWidgetPredicate(
        (w) =>
            w is DecoratedBox &&
            w.decoration is BoxDecoration &&
            (w.decoration as BoxDecoration).border is Border,
      ),
    );
    return (tester.widget<DecoratedBox>(box.first).decoration as BoxDecoration)
            .border!
        as Border;
  }

  Finder checkIconsIn(Finder root) => find.descendant(
    of: root,
    matching: find.byWidgetPredicate(
      (w) => w is BistreIcon && w.icon == BistreUiIcon.check,
    ),
  );

  testWidgets(
    'BistreSelectionFrame and Settings pickers show 2px border, check icon, and 36x36/48dp tile target',
    (tester) async {
      final emojiController = TextEditingController();
      final emojiFocusNode = FocusNode();
      addTearDown(emojiController.dispose);
      addTearDown(emojiFocusNode.dispose);

      await pumpFresh(
        tester,
        Builder(
          builder: (context) => SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                AccentSwatchPill(
                  label: 'Wax',
                  swatch: BistreThemeData.warmSepia.accentWax,
                  selected: true,
                  onTap: () {},
                ),
                AccentSwatchPill(
                  label: 'Brass',
                  swatch: BistreThemeData.warmSepia.accentBrass,
                  selected: false,
                  onTap: () {},
                ),
                ThemePresetChoices(
                  activePresetId: 'day',
                  l10n: BistreLocalizations.of(context),
                  onSelectPreset: (_) {},
                ),
                AssistantIconPickerRow(
                  iconSlug: AssistantPresetIcon.values.first.storedSlug,
                  open: true,
                  emojiController: emojiController,
                  emojiFocusNode: emojiFocusNode,
                  onToggleOpen: () {},
                  onSelectPreset: (_) {},
                  onEmojiChanged: (_) {},
                ),
              ],
            ),
          ),
        ),
      );

      final selPill = find.widgetWithText(AccentSwatchPill, 'Wax');
      final unselPill = find.widgetWithText(AccentSwatchPill, 'Brass');
      expect(
        find.descendant(
          of: selPill,
          matching: find.byType(BistreSelectionFrame),
        ),
        findsOneWidget,
      );
      expect(frameBorder(tester, selPill).top.width, 2.0);
      expect(checkIconsIn(selPill), findsOneWidget);
      expect(frameBorder(tester, unselPill).top.width, 1.0);
      expect(checkIconsIn(unselPill), findsNothing);

      final presets = find.byType(ThemePresetChoices);
      expect(
        find.descendant(
          of: presets,
          matching: find.byType(BistreSelectionFrame),
        ),
        findsNWidgets(BistreThemePreset.presets.length),
      );
      expect(checkIconsIn(presets), findsOneWidget);

      final iconRow = find.byType(AssistantIconPickerRow);
      Finder iconFrame({required bool selected}) => find.descendant(
        of: iconRow,
        matching: find.byWidgetPredicate(
          (w) => w is BistreSelectionFrame && w.selected == selected,
        ),
      );
      final selFrame = iconFrame(selected: true);
      final unselFrame = iconFrame(selected: false).first;
      expect(selFrame, findsOneWidget);
      expect(tester.getSize(selFrame), const Size.square(36));
      final expander = tester.widget<TapTargetExpander>(
        find.ancestor(of: selFrame, matching: find.byType(TapTargetExpander)),
      );
      expect(expander.minSize, greaterThanOrEqualTo(48));
      expect(frameBorder(tester, selFrame).top.width, 2.0);
      expect(checkIconsIn(selFrame), findsOneWidget);
      expect(frameBorder(tester, unselFrame).top.width, 1.0);
      expect(checkIconsIn(unselFrame), findsNothing);
    },
  );

  registerSelectionQuoteCases();
}
