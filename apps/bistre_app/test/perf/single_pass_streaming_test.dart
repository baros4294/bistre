import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/anchored_feed_viewport.dart';
import 'package:bistre_app/features/chat/feed/streaming_frame_scheduler.dart';
import 'package:bistre_app/features/chat/markdown/code_wrap_scope.dart';
import 'package:bistre_app/features/chat/markdown/markdown_code_card.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/markdown/markdown_streaming_body.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

void main() {
  testWidgets(
    'AnchoredFeedViewport runs single-pass layout for <= 420 px growth and falls back above 420 px',
    (tester) async {
      final controller = AnchoredFeedScrollController(
        shouldAnchorToBottom: (_, _) => true,
      );
      final tailHeight = ValueNotifier<double>(120.0);
      addTearDown(controller.dispose);
      addTearDown(tailHeight.dispose);

      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: SizedBox(
            width: 600,
            height: 400,
            child: AnchoredFeedScrollView(
              controller: controller,
              slivers: [
                SliverList.builder(
                  itemCount: 8,
                  itemBuilder: (_, i) => i < 7
                      ? const SizedBox(height: 120)
                      : ValueListenableBuilder<double>(
                          valueListenable: tailHeight,
                          builder: (_, h, _) => SizedBox(height: h),
                        ),
                ),
                const SliverToBoxAdapter(child: SizedBox(height: 68)),
              ],
            ),
          ),
        ),
      );

      final pos = controller.position;
      pos.jumpTo(pos.maxScrollExtent);
      await tester.pump();
      final viewport = tester.renderObject<RenderAnchoredFeedViewport>(
        find.byType(AnchoredFeedViewport),
      );

      // Growth <= 420 px settles in a single RenderViewportBase layout pass.
      tailHeight.value += 140.0;
      await tester.pump();
      expect(viewport.debugLastLayoutPassCount, 1);
      expect(pos.pixels, closeTo(pos.maxScrollExtent, 0.5));

      tailHeight.value += kFeedScrollCacheExtent;
      await tester.pump();
      expect(viewport.debugLastLayoutPassCount, 1);
      expect(pos.pixels, closeTo(pos.maxScrollExtent, 0.5));

      // Growth > 420 px falls back to standard two-pass viewport layout.
      tailHeight.value += kFeedScrollCacheExtent + 80.0;
      await tester.pump();
      expect(viewport.debugLastLayoutPassCount, 2);
      expect(pos.pixels, closeTo(pos.maxScrollExtent, 0.5));
    },
  );

  testWidgets(
    'open code fence re-shapes only the active line without rebuilding prior completed lines in the same chunk',
    (tester) async {
      final l10n = loadShellCatalogs();
      final overrides = CodeWrapOverrides();
      addTearDown(overrides.dispose);
      final acc = ChunkedTextAccumulator()
        ..append('let line_0 = 0;\nlet line_1 = 1;\nlet active');

      Widget buildCard(LiveTextRope rope, {required bool isOpen}) =>
          BistreLocalizations(
            controller: l10n,
            child: Directionality(
              textDirection: TextDirection.ltr,
              child: BistreTheme(
                data: BistreThemeData.warmSepia,
                child: CodeWrapScope(
                  wrapByDefault: false,
                  overrides: overrides,
                  child: SingleChildScrollView(
                    child: FencedCodeCard(
                      language: 'rust',
                      code: '',
                      sourceRope: rope,
                      codeEnd: rope.length,
                      isOpen: isOpen,
                      onCopyCode: (_) {},
                    ),
                  ),
                ),
              ),
            ),
          );

      await tester.pumpWidget(buildCard(acc.snapshot(), isOpen: true));
      final scopeBefore = tester.widget<CodeBodyScope>(
        find.byType(CodeBodyScope),
      );
      final richTexts = find.descendant(
        of: find.byType(CodeChunkColumn),
        matching: find.byType(RichText),
      );
      expect(richTexts, findsNWidgets(2));
      final pendingWidgetBefore = tester.widget<RichText>(richTexts.first);
      final pendingRenderBefore = tester.renderObject(richTexts.first);

      // Stream tokens onto the active line with no newline: only activeLine updates.
      acc.append(' = compute(42);');
      await tester.pumpWidget(buildCard(acc.snapshot(), isOpen: true));
      final scopeAfter = tester.widget<CodeBodyScope>(
        find.byType(CodeBodyScope),
      );
      expect(scopeAfter.tailVersion, scopeBefore.tailVersion);
      expect(
        scopeAfter.activeLineVersion,
        greaterThan(scopeBefore.activeLineVersion),
      );
      expect(
        identical(
          pendingWidgetBefore,
          tester.widget<RichText>(richTexts.first),
        ),
        isTrue,
      );
      expect(
        identical(pendingRenderBefore, tester.renderObject(richTexts.first)),
        isTrue,
      );
      expect(
        tester.widget<RichText>(richTexts.last).text.toPlainText(),
        'let active = compute(42);',
      );

      // Close fence with 10 total lines -> exact ceil(10 / 8) == 2 chunks.
      acc.append('\n');
      for (var i = 3; i < 10; i++) {
        acc.append('let line_$i = $i;\n');
      }
      await tester.pumpWidget(buildCard(acc.snapshot(), isOpen: false));
      expect(richTexts, findsNWidgets((10 / kCodeChunkLines).ceil()));
    },
  );

  testWidgets(
    'MarkdownStreamingBody keeps FencedCodeCard State and RenderObject on close without GlobalKey and skips committed prefix layout',
    (tester) async {
      final l10n = loadShellCatalogs();
      final overrides = CodeWrapOverrides();
      addTearDown(overrides.dispose);
      final acc = ChunkedTextAccumulator()
        ..append(
          'First committed paragraph.\n\nSecond committed paragraph.\n\n',
        )
        ..append('```rust\nlet a = 1;\n');
      final version = ValueNotifier<int>(1);
      addTearDown(version.dispose);

      await tester.pumpWidget(
        BistreLocalizations(
          controller: l10n,
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: BistreTheme(
              data: BistreThemeData.warmSepia,
              child: CodeWrapScope(
                wrapByDefault: false,
                overrides: overrides,
                child: SingleChildScrollView(
                  child: ValueListenableBuilder<int>(
                    valueListenable: version,
                    builder: (_, v, _) => MarkdownFolioView(
                      markdown: '',
                      streamRope: acc.snapshot(),
                      streamId: 'unified-stack-test',
                      streamVersion: v,
                      isStreaming: true,
                      onCopyCode: (_) {},
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      final cardFinder = find.byType(FencedCodeCard);
      final stateBefore = tester.state(cardFinder);
      final renderBefore = tester.renderObject(cardFinder);
      final stackWidget = tester.widget<StreamingBlockStack>(
        find.byType(StreamingBlockStack),
      );
      expect(stackWidget.children.any((w) => w.key is GlobalKey), isFalse);
      final cardBoundary = find.ancestor(
        of: cardFinder,
        matching: find.byType(RepaintBoundary),
      );
      expect(
        tester.widget<RepaintBoundary>(cardBoundary.first).key,
        isA<ValueKey<String>>(),
      );

      // Stream tokens into the open code fence: committed prefix must not re-layout.
      acc.append('let b = 2;\n');
      version.value++;
      await tester.pump();
      final stackRender = tester.renderObject<RenderStreamingBlockStack>(
        find.byType(StreamingBlockStack),
      );
      expect(
        stackRender.debugLastLaidOutChildCount,
        lessThan(stackRender.childCount),
      );

      // Close the fence and append a trailing paragraph: same State & RenderObject.
      acc.append('```\n\nTrailing paragraph.');
      version.value++;
      await tester.pump();
      expect(identical(stateBefore, tester.state(cardFinder)), isTrue);
      expect(identical(renderBefore, tester.renderObject(cardFinder)), isTrue);
      expect(
        stackRender.debugLastLaidOutChildCount,
        lessThan(stackRender.childCount),
      );
    },
  );

  testWidgets(
    'CodeLangLabel skips rebuilds while open and displays exact final line count on close',
    (tester) async {
      final l10n = loadShellCatalogs();
      final overrides = CodeWrapOverrides();
      addTearDown(overrides.dispose);
      final acc = ChunkedTextAccumulator()..append('let line_0 = 0;\n');
      final isOpen = ValueNotifier<bool>(true);
      final tick = ValueNotifier<int>(0);
      addTearDown(isOpen.dispose);
      addTearDown(tick.dispose);

      await tester.pumpWidget(
        BistreLocalizations(
          controller: l10n,
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: BistreTheme(
              data: BistreThemeData.warmSepia,
              child: CodeWrapScope(
                wrapByDefault: false,
                overrides: overrides,
                child: SingleChildScrollView(
                  child: ListenableBuilder(
                    listenable: Listenable.merge([isOpen, tick]),
                    builder: (_, _) {
                      final rope = acc.snapshot();
                      return FencedCodeCard(
                        language: 'rust',
                        code: '',
                        sourceRope: rope,
                        codeEnd: rope.length,
                        isOpen: isOpen.value,
                        onCopyCode: (_) {},
                      );
                    },
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      final labelFinder = find.descendant(
        of: find.byType(CodeLangLabel),
        matching: find.byType(InkText),
      );
      final openWidget = tester.widget<InkText>(labelFinder);
      expect(openWidget.data, 'rust');

      for (var i = 1; i < 12; i++) {
        acc.append('let line_$i = $i;\n');
        tick.value++;
        await tester.pump();
        expect(
          identical(openWidget, tester.widget<InkText>(labelFinder)),
          isTrue,
        );
      }

      isOpen.value = false;
      await tester.pump();
      expect(
        tester.widget<InkText>(labelFinder).data,
        l10n.t(L10nKey.chatCodeHeader, {'language': 'rust', 'count': 12}),
      );
    },
  );
}
