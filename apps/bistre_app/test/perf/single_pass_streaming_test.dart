import 'package:bistre_app/bridge/api.dart';
import 'package:bistre_app/design/controls/focusable_horizontal_scroller.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/anchored_feed_viewport.dart';
import 'package:bistre_app/features/chat/feed/streaming_frame_scheduler.dart';
import 'package:bistre_app/features/chat/markdown/code_block_surface.dart';
import 'package:bistre_app/features/chat/markdown/code_wrap_scope.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/markdown/markdown_streaming_body.dart';
import 'package:bistre_app/features/chat/markdown/render_code_block_surface.dart';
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

      tailHeight.value += 140.0;
      await tester.pump();
      expect(viewport.debugLastLayoutPassCount, 1);
      expect(pos.pixels, closeTo(pos.maxScrollExtent, 0.5));

      tailHeight.value += kFeedScrollCacheExtent;
      await tester.pump();
      expect(viewport.debugLastLayoutPassCount, 1);
      expect(pos.pixels, closeTo(pos.maxScrollExtent, 0.5));

      tailHeight.value += kFeedScrollCacheExtent + 80.0;
      await tester.pump();
      expect(viewport.debugLastLayoutPassCount, 2);
      expect(pos.pixels, closeTo(pos.maxScrollExtent, 0.5));
    },
  );

  testWidgets(
    'open code fence mounts unified CodeBlockSurface with zero chrome, zero stack rebuilds, and zero layout on same-line appends',
    (tester) async {
      final l10n = loadShellCatalogs();
      final overrides = CodeWrapOverrides();
      addTearDown(overrides.dispose);
      final acc = ChunkedTextAccumulator()
        ..append(
          'Committed paragraph.\n\n```rust\nlet line_0 = 0;\nlet active',
        );
      final version = ValueNotifier<int>(1);
      addTearDown(version.dispose);
      MarkdownStreamingBody.debugResetCounters();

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
                      streamId: 'live-surface-test',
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

      expect(find.byType(CodeBlockSurface), findsOneWidget);
      expect(find.byType(FocusableHorizontalScroller), findsNothing);

      final stackWidgetBefore = tester.widget<StreamingBlockStack>(
        find.byType(StreamingBlockStack),
      );
      final stackRender = tester.renderObject<RenderStreamingBlockStack>(
        find.byType(StreamingBlockStack),
      );
      final codeRender = tester.renderObject<RenderCodeBlockSurface>(
        find.byWidgetPredicate(
          (w) => w is LeafRenderObjectWidget && w.key != null,
        ),
      );
      final stackLayoutsBefore = stackRender.debugPerformLayoutCount;
      final codeLayoutsBefore = codeRender.debugPerformLayoutCount;
      final stackBuildsBefore = MarkdownStreamingBody.debugStackBuildCount;
      final envLookupsBefore = MarkdownStreamingBody.debugEnvLookupCount;
      final ffiAllocsBefore = BistreNativeBridge.debugStreamProjectorAllocCount;

      acc.append(' = compute(42);');
      version.value++;
      await tester.pump();

      expect(stackRender.debugPerformLayoutCount, stackLayoutsBefore);
      expect(codeRender.debugPerformLayoutCount, codeLayoutsBefore);
      expect(MarkdownStreamingBody.debugStackBuildCount, stackBuildsBefore);
      expect(MarkdownStreamingBody.debugEnvLookupCount, envLookupsBefore);
      expect(
        BistreNativeBridge.debugStreamProjectorAllocCount,
        ffiAllocsBefore,
      );
      expect(
        identical(
          stackWidgetBefore,
          tester.widget<StreamingBlockStack>(find.byType(StreamingBlockStack)),
        ),
        isTrue,
      );
      expect(codeRender.debugActiveLineText(), 'let active = compute(42);');
      expect(codeRender.debugHasSelectionRegistrar(), isFalse);
    },
  );

  testWidgets(
    'closing a code fence keeps RenderCodeBlockSurface mounted with zero TextPainter disposals, identical height, and working actions',
    (tester) async {
      final l10n = loadShellCatalogs();
      final overrides = CodeWrapOverrides();
      addTearDown(overrides.dispose);
      final acc = ChunkedTextAccumulator()
        ..append('Intro paragraph.\n\n```rust\nlet a = 1;\nlet b = 2;\n');
      final version = ValueNotifier<int>(1);
      addTearDown(version.dispose);
      String? copiedCode;
      String? savedLang;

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
                      streamId: 'promote-parity-test',
                      streamVersion: v,
                      isStreaming: true,
                      onCopyCode: (code) => copiedCode = code,
                      onSaveCode: (_, lang) => savedLang = lang,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      final surfaceFinder = find.byType(CodeBlockSurface);
      final renderFinder = find.byWidgetPredicate(
        (w) => w is LeafRenderObjectWidget && w.key != null,
      );
      final openHeight = tester.getSize(surfaceFinder).height;
      final stateBefore = tester.state(surfaceFinder);
      final renderBefore = tester.renderObject<RenderCodeBlockSurface>(
        renderFinder,
      );
      expect(renderBefore.debugHeaderLabel(), 'rust');

      acc.append('```\n\nTrailing paragraph.');
      version.value++;
      await tester.pump();

      expect(surfaceFinder, findsOneWidget);
      expect(identical(tester.state(surfaceFinder), stateBefore), isTrue);
      expect(
        identical(
          tester.renderObject<RenderCodeBlockSurface>(renderFinder),
          renderBefore,
        ),
        isTrue,
      );
      expect(renderBefore.debugPainterDisposeCount, 0);
      expect(tester.getSize(surfaceFinder).height, closeTo(openHeight, 0.01));
      expect(
        renderBefore.debugHeaderLabel(),
        l10n.t(L10nKey.chatCodeHeader, {'language': 'rust', 'count': 2}),
      );

      final semantics = tester.ensureSemantics();
      try {
        await tester.tap(find.bySemanticsLabel(l10n.t(L10nKey.chatCodeCopy)));
        await tester.pump();
        expect(copiedCode, 'let a = 1;\nlet b = 2;\n');
        await tester.tap(find.bySemanticsLabel(l10n.t(L10nKey.chatCodeSave)));
        await tester.pump();
        expect(savedLang, 'rust');
      } finally {
        semantics.dispose();
      }
      await tester.pump(const Duration(milliseconds: 1600));
    },
  );

  testWidgets(
    'CodeBlockSurface header label stays stable while open and shows exact line count on close',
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
                      return CodeBlockSurface(
                        language: 'rust',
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

      final render = tester.renderObject<RenderCodeBlockSurface>(
        find.byWidgetPredicate(
          (w) => w is LeafRenderObjectWidget && w.key != null,
        ),
      );
      expect(render.debugHeaderLabel(), 'rust');

      for (var i = 1; i < 12; i++) {
        acc.append('let line_$i = $i;\n');
        tick.value++;
        await tester.pump();
        expect(render.debugHeaderLabel(), 'rust');
      }

      isOpen.value = false;
      await tester.pump();
      expect(
        render.debugHeaderLabel(),
        l10n.t(L10nKey.chatCodeHeader, {'language': 'rust', 'count': 12}),
      );
      expect(render.debugPainterDisposeCount, 0);
    },
  );
}
