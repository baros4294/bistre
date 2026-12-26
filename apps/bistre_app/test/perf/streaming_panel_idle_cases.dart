import 'package:bistre_app/design/controls/press_feedback.dart';
import 'package:bistre_app/design/overlays/hover_hint.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/streaming_frame_scheduler.dart';
import 'package:bistre_app/features/chat/markdown/code_chunk_controller.dart';
import 'package:bistre_app/features/chat/markdown/code_syntax_highlighter.dart';
import 'package:bistre_app/features/chat/markdown/code_wrap_scope.dart';
import 'package:bistre_app/features/chat/markdown/markdown_code_card.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/markdown/markdown_streaming_body.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

void registerStreamingPanelIdlePerfTests() {
  test('CodeChunkController reuses tail spans on chunk completion without polluting global cache', () {
    clearSyntaxHighlightCaches();
    addTearDown(clearSyntaxHighlightCaches);
    const theme = BistreThemeData.warmSepia;
    final ctrl = CodeChunkController();
    final acc = ChunkedTextAccumulator();
    final lines = <String>[
      for (var i = 0; i < kCodeChunkLines; i++)
        '    let value_$i = compute_checkpoint($i, budget);\n',
    ];

    for (var i = 0; i < kCodeChunkLines - 1; i++) {
      acc.append(lines[i]);
      final rope = acc.snapshot();
      ctrl.syncFromRope(
        rope,
        0,
        rope.length,
        theme,
        false,
        language: 'rust',
        isOpen: true,
      );
    }
    expect(ctrl.completedChunks, isEmpty);
    expect(debugCodeSpanCacheEntries, 0);

    final eighthLine = lines.last;
    acc.append(eighthLine);
    final finalRope = acc.snapshot();
    ctrl.syncFromRope(
      finalRope,
      0,
      finalRope.length,
      theme,
      false,
      language: 'rust',
      isOpen: true,
    );
    expect(ctrl.completedChunks.length, 1);
    expect(debugCodeSpanCacheEntries, 0);
    expect(debugLastHighlightWorkSteps, lessThan(eighthLine.length * 3));

    final rich = ctrl.completedChunks.single as CodeChunkRichText;
    final expected = lines.join();
    expect(rich.span.toPlainText(), expected.substring(0, expected.length - 1));
  });

  test('StoreMask.panel isolates studio and settings transitions from feed, composer, sidebar, and workspace', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(ctrl.dispose);
    await ctrl.lifecycleController.bootstrap('memory');
    await Future<void>.delayed(Duration.zero);

    var feedHits = 0;
    var composerHits = 0;
    var sidebarHits = 0;
    var workspaceHits = 0;
    var panesHits = 0;
    var modalHits = 0;
    var headerHits = 0;

    ctrl.stores.feed.addListener(() => feedHits++);
    ctrl.stores.composer.addListener(() => composerHits++);
    ctrl.stores.sidebar.addListener(() => sidebarHits++);
    ctrl.stores.workspace.addListener(() => workspaceHits++);
    ctrl.stores.panes.addListener(() => panesHits++);
    ctrl.stores.modal.addListener(() => modalHits++);
    ctrl.stores.header.addListener(() => headerHits++);

    ctrl.toggleStudioPane();
    await Future<void>.delayed(Duration.zero);
    ctrl.toggleStudioPane();
    ctrl.openSettings(SettingsTab.providers);
    ctrl.setSettingsTab(SettingsTab.appearance);
    ctrl.closeSettings();
    await Future<void>.delayed(Duration.zero);

    expect(feedHits, 0);
    expect(composerHits, 0);
    expect(sidebarHits, 0);
    expect(workspaceHits, 0);
    expect(panesHits, greaterThanOrEqualTo(5));
    expect(modalHits, greaterThanOrEqualTo(5));
    expect(headerHits, greaterThanOrEqualTo(5));
  });

  testWidgets(
    'idle HoverHint, PressFeedback, EaseDecoration, and CodeChunkRichText omit eager wrappers',
    (tester) async {
      const theme = BistreThemeData.warmSepia;
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: BistreTheme(
            data: theme,
            child: Overlay(
              initialEntries: [
                OverlayEntry(
                  builder: (_) => SelectableRegion(
                    selectionControls: emptyTextSelectionControls,
                    child: const Column(
                      children: [
                        HoverHint(
                          message: 'Copy code',
                          child: PressFeedback(
                            child: EaseDecoration(
                              decoration: BoxDecoration(
                                color: Color(0xFFFFFFFF),
                              ),
                              child: SizedBox(width: 24, height: 24),
                            ),
                          ),
                        ),
                        CodeChunkRichText(
                          span: TextSpan(text: 'let x = 1;'),
                          softWrap: false,
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );

      final hintScope = find.byType(HoverHint);
      expect(
        find.descendant(of: hintScope, matching: find.byType(OverlayPortal)),
        findsNothing,
      );
      expect(
        find.descendant(
          of: hintScope,
          matching: find.byType(CompositedTransformTarget),
        ),
        findsNothing,
      );
      expect(
        find.descendant(of: hintScope, matching: find.byType(AnimatedBuilder)),
        findsNothing,
      );
      expect(find.text('let x = 1;'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(CodeChunkRichText),
          matching: find.byType(Text),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: find.byType(CodeChunkRichText),
          matching: find.byType(SelectionContainer),
        ),
        findsNothing,
      );
      final rich = tester.widget<RichText>(
        find.descendant(
          of: find.byType(CodeChunkRichText),
          matching: find.byType(RichText),
        ),
      );
      expect(rich.selectionRegistrar, isNotNull);
      expect(rich.selectionColor, isNotNull);
    },
  );

  test('CodeChunkController promotes open tail spans on fence close without full re-tokenization', () {
    clearSyntaxHighlightCaches();
    addTearDown(clearSyntaxHighlightCaches);
    const theme = BistreThemeData.warmSepia;

    // Case 1: fence closes with a partial tail (< kCodeChunkLines).
    final tailCtrl = CodeChunkController();
    final tailAcc = ChunkedTextAccumulator();
    final tailLines = <String>[
      for (var i = 0; i < 6; i++)
        '    let tail_val_$i = compute_delta($i, step);\n',
    ];
    for (final line in tailLines) {
      tailAcc.append(line);
      final rope = tailAcc.snapshot();
      tailCtrl.syncFromRope(
        rope,
        0,
        rope.length,
        theme,
        false,
        language: 'rust',
        isOpen: true,
      );
    }
    final closeRope = tailAcc.snapshot();
    tailCtrl.syncFromRope(
      closeRope,
      0,
      closeRope.length,
      theme,
      false,
      language: 'rust',
      isOpen: false,
    );
    expect(debugLastHighlightWorkSteps, lessThan(tailLines.last.length * 3));
    final closedTail = tailCtrl.tailWidget! as CodeChunkRichText;
    final expectedTail = tailLines.join();
    expect(
      closedTail.span.toPlainText(),
      expectedTail.substring(0, expectedTail.length - 1),
    );

    // Case 2: fence closes on an exact kCodeChunkLines chunk boundary.
    final chunkCtrl = CodeChunkController();
    final chunkAcc = ChunkedTextAccumulator();
    final chunkLines = <String>[
      for (var i = 0; i < kCodeChunkLines; i++)
        '    let boundary_$i = finalize_chunk($i, cap);\n',
    ];
    for (var i = 0; i < kCodeChunkLines - 1; i++) {
      chunkAcc.append(chunkLines[i]);
      final rope = chunkAcc.snapshot();
      chunkCtrl.syncFromRope(
        rope,
        0,
        rope.length,
        theme,
        false,
        language: 'rust',
        isOpen: true,
      );
    }
    chunkAcc.append(chunkLines.last);
    final finalRope = chunkAcc.snapshot();
    chunkCtrl.syncFromRope(
      finalRope,
      0,
      finalRope.length,
      theme,
      false,
      language: 'rust',
      isOpen: false,
    );
    expect(chunkCtrl.completedChunks, hasLength(1));
    expect(debugLastHighlightWorkSteps, lessThan(chunkLines.last.length * 3));
    final closedChunk = chunkCtrl.completedChunks.single as CodeChunkRichText;
    final expectedChunk = chunkLines.join();
    expect(
      closedChunk.span.toPlainText(),
      expectedChunk.substring(0, expectedChunk.length - 1),
    );
  });

  testWidgets(
    'CodeLangLabelCache throttles short blocks (<= 20 lines) while open and flushes on close',
    (tester) async {
      final l10n = loadShellCatalogs();
      final cache = CodeLangLabelCache();
      final state = ValueNotifier<(int, bool)>((1, true));
      addTearDown(state.dispose);
      var resolved = '';

      await tester.pumpWidget(
        ValueListenableBuilder<(int, bool)>(
          valueListenable: state,
          builder: (_, pair, _) {
            resolved = cache.resolve(
              l10n,
              language: 'rust',
              lineCount: pair.$1,
              isOpen: pair.$2,
            );
            return const SizedBox.shrink();
          },
        ),
      );
      final first = resolved;
      expect(first, contains('1'));

      state.value = (8, true);
      await tester.pump(const Duration(milliseconds: 16));
      expect(resolved, first);

      state.value = (12, true);
      await tester.pump(const Duration(milliseconds: 120));
      expect(resolved, contains('12'));

      state.value = (15, false);
      await tester.pump(const Duration(milliseconds: 16));
      expect(resolved, contains('15'));
    },
  );

  testWidgets(
    'MarkdownStreamingBody N/2N/4N scaling reuses committed subtree, preserves code card state on close, and keeps selection order',
    (tester) async {
      final l10n = loadShellCatalogs();
      final overrides = CodeWrapOverrides();
      addTearDown(overrides.dispose);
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

      final acc = ChunkedTextAccumulator();
      final tick = ValueNotifier<int>(0);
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
                child: Overlay(
                  initialEntries: [
                    OverlayEntry(
                      builder: (_) => SelectableRegion(
                        selectionControls: emptyTextSelectionControls,
                        child: SingleChildScrollView(
                          child: ValueListenableBuilder<int>(
                            valueListenable: tick,
                            builder: (_, version, _) => MarkdownFolioView(
                              markdown: '',
                              streamRope: acc.snapshot(),
                              streamId: 'scale-stream',
                              streamVersion: version,
                              isStreaming: true,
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

      void appendPair(int idx) {
        acc.append('Paragraph $idx.\n\n```rust\nlet v$idx = $idx;\n```\n\n');
      }

      // Stream N=4, 2N=8, 4N=16 committed pairs and verify committed subtree stays identical across tail deltas.
      var pairIdx = 0;
      for (final targetPairs in const <int>[4, 8, 16]) {
        while (pairIdx < targetPairs) {
          appendPair(pairIdx++);
        }
        acc.append('Live tail $targetPairs a');
        tick.value++;
        await tester.pump();

        final committedBoundary = find
            .descendant(
              of: find.byType(MarkdownStreamingBody),
              matching: find.byType(RepaintBoundary),
            )
            .at(1);
        final before = tester.widget<RepaintBoundary>(committedBoundary);

        acc.append(' more tokens');
        tick.value++;
        await tester.pump();
        expect(
          identical(before, tester.widget<RepaintBoundary>(committedBoundary)),
          isTrue,
        );
        acc.append('\n\n');
      }

      // Open a code fence in the live tail, then close it so it commits; state must be reparented, not recreated.
      acc.append('```rust\nlet open_a = 1;\n');
      tick.value++;
      await tester.pump();
      final openCardState = tester.state(find.byType(FencedCodeCard).last);
      acc.append('let open_b = 2;\n```\n\nFinal tail line.');
      tick.value++;
      await tester.pump();
      expect(
        identical(
          openCardState,
          tester.state(find.byType(FencedCodeCard).last),
        ),
        isTrue,
      );

      // Select all and verify exact top-to-bottom ordering across committed paragraphs, code cards, and live tail.
      await tester.pump();
      final bodyEl = tester.element(find.byType(MarkdownStreamingBody));
      Actions.invoke(
        bodyEl,
        const SelectAllTextIntent(SelectionChangedCause.keyboard),
      );
      await tester.pump();
      Actions.invoke(bodyEl, CopySelectionTextIntent.copy);
      await tester.pump();
      expect(copied, isNotNull);
      expect(copied, contains('let open_a = 1;'));
      expect(
        copied!.indexOf('Paragraph 0.'),
        lessThan(copied!.indexOf('let v0 = 0;')),
      );
      expect(
        copied!.indexOf('let v15 = 15;'),
        lessThan(copied!.indexOf('let open_a = 1;')),
      );
      expect(
        copied!.indexOf('let open_b = 2;'),
        lessThan(copied!.indexOf('Final tail line.')),
      );
    },
  );
}
