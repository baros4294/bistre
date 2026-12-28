import 'package:bistre_app/design/controls/press_feedback.dart';
import 'package:bistre_app/design/overlays/hover_hint.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/streaming_frame_scheduler.dart';
import 'package:bistre_app/features/chat/markdown/code_block_bands.dart';
import 'package:bistre_app/features/chat/markdown/code_block_controller.dart';
import 'package:bistre_app/features/chat/markdown/code_block_surface.dart';
import 'package:bistre_app/features/chat/markdown/code_syntax_highlighter.dart';
import 'package:bistre_app/features/chat/markdown/code_wrap_scope.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/markdown/markdown_streaming_body.dart';
import 'package:bistre_app/features/chat/markdown/render_code_block_surface.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

CodeSurfaceEnv _testCodeEnv(BistreThemeData theme) => CodeSurfaceEnv(
  theme: theme,
  l10n: null,
  textDirection: TextDirection.ltr,
  textScaler: TextScaler.noScaling,
  boldText: false,
  reduceMotion: false,
  iconScale: 1.0,
  dpr: 1.0,
  defaultStyle: const TextStyle(),
  selectionRegistrar: null,
  selectionColor: const Color(0x400000FF),
  wrapByDefault: false,
  wrapOverrides: null,
);

void registerStreamingPanelIdlePerfTests() {
  test('CodeBandStore reuses laid-out bands on line completion without polluting global cache', () {
    clearSyntaxHighlightCaches();
    addTearDown(clearSyntaxHighlightCaches);
    const theme = BistreThemeData.warmSepia;
    final env = _testCodeEnv(theme);
    final store = CodeBandStore();
    final ctrl = CodeBlockController(language: 'rust');
    addTearDown(ctrl.dispose);
    final acc = ChunkedTextAccumulator();
    final lines = <String>[
      for (var i = 0; i < 8; i++)
        '    let value_$i = compute_checkpoint($i, budget);\n',
    ];

    for (var i = 0; i < 7; i++) {
      acc.append(lines[i]);
      final rope = acc.snapshot();
      ctrl.update(
        language: 'rust',
        sourceRope: rope,
        codeEnd: rope.length,
        isOpen: true,
      );
      store.syncFromController(
        ctrl,
        env,
        env.defaultStyle,
        initial: i == 0,
        wrap: false,
        folded: false,
        hasBoundedWidth: true,
      );
    }
    expect(store.bands.length, 1);
    expect(store.completedLineCount, 7);
    expect(debugCodeSpanCacheEntries, 0);

    final eighthLine = lines.last;
    acc.append(eighthLine);
    final finalRope = acc.snapshot();
    ctrl.update(
      language: 'rust',
      sourceRope: finalRope,
      codeEnd: finalRope.length,
      isOpen: true,
    );
    store.syncFromController(
      ctrl,
      env,
      env.defaultStyle,
      initial: false,
      wrap: false,
      folded: false,
      hasBoundedWidth: true,
    );
    expect(store.bands.length, 1);
    expect(store.completedLineCount, 8);
    expect(store.painterDisposeCount, 0);
    expect(debugCodeSpanCacheEntries, 0);
    expect(debugLastHighlightWorkSteps, lessThan(eighthLine.length * 3));
    final expected = lines.join();
    expect(
      store.bands.map((b) => b.text).join('\n'),
      expected.substring(0, expected.length - 1),
    );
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
    'idle HoverHint, PressFeedback, EaseDecoration, and CodeBlockSurface omit eager wrappers',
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
                    child: Column(
                      children: [
                        const HoverHint(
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
                        CodeBlockSurface(
                          language: 'rust',
                          code: 'let x = 1;',
                          onCopyCode: (_) {},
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
      final surfaceFinder = find.byType(CodeBlockSurface);
      expect(
        find.descendant(of: surfaceFinder, matching: find.byType(Text)),
        findsNothing,
      );
      expect(
        find.descendant(of: surfaceFinder, matching: find.byType(RichText)),
        findsNothing,
      );
      expect(
        find.descendant(
          of: surfaceFinder,
          matching: find.byType(SelectionContainer),
        ),
        findsNothing,
      );
      final ro = tester.renderObject<RenderCodeBlockSurface>(
        find.byType(CodeBlockRenderSurface),
      );
      expect(ro.debugHasSelectionRegistrar(), isTrue);
    },
  );

  test('CodeBandStore promotes open tail on fence close without full re-tokenization or band disposal', () {
    clearSyntaxHighlightCaches();
    addTearDown(clearSyntaxHighlightCaches);
    const theme = BistreThemeData.warmSepia;
    final env = _testCodeEnv(theme);

    // Case 1: fence closes with a partial trailing line.
    final tailStore = CodeBandStore();
    final tailCtrl = CodeBlockController(language: 'rust');
    addTearDown(tailCtrl.dispose);
    final tailAcc = ChunkedTextAccumulator();
    final tailLines = <String>[
      for (var i = 0; i < 6; i++)
        '    let tail_val_$i = compute_delta($i, step);\n',
    ];
    for (var i = 0; i < tailLines.length; i++) {
      tailAcc.append(tailLines[i]);
      final rope = tailAcc.snapshot();
      tailCtrl.update(
        language: 'rust',
        sourceRope: rope,
        codeEnd: rope.length,
        isOpen: true,
      );
      tailStore.syncFromController(
        tailCtrl,
        env,
        env.defaultStyle,
        initial: i == 0,
        wrap: false,
        folded: false,
        hasBoundedWidth: true,
      );
    }
    tailAcc.append('    let final_tail = 99;');
    final closeRope = tailAcc.snapshot();
    tailCtrl.update(
      language: 'rust',
      sourceRope: closeRope,
      codeEnd: closeRope.length,
      isOpen: false,
    );
    tailStore.syncFromController(
      tailCtrl,
      env,
      env.defaultStyle,
      initial: false,
      wrap: false,
      folded: false,
      hasBoundedWidth: true,
    );
    expect(tailStore.painterDisposeCount, 0);
    expect(debugLastHighlightWorkSteps, lessThan(200));
    expect(tailStore.completedLineCount, 7);
    expect(
      tailStore.bands.map((b) => b.text).join('\n'),
      '${tailLines.join()}    let final_tail = 99;',
    );
    expect(tailStore.activeLineText, isEmpty);
  });

  testWidgets(
    'CodeLangLabelCache suppresses line-count churn while open and flushes exact count on close',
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
      expect(first, 'rust');

      state.value = (8, true);
      await tester.pump(const Duration(milliseconds: 16));
      expect(resolved, first);

      state.value = (12, true);
      await tester.pump(const Duration(milliseconds: 120));
      expect(resolved, first);

      state.value = (15, false);
      await tester.pump(const Duration(milliseconds: 16));
      expect(resolved, contains('15'));
    },
  );

  testWidgets(
    'MarkdownStreamingBody N/2N/4N scaling reuses committed subtree, keeps RenderCodeBlockSurface alive on close, and preserves selection order',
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

      // Stream N=4, 2N=8, 4N=16 committed pairs and verify first committed CodeBlockSurface stays identical across tail deltas.
      var pairIdx = 0;
      for (final targetPairs in const <int>[4, 8, 16]) {
        while (pairIdx < targetPairs) {
          appendPair(pairIdx++);
        }
        acc.append('Live tail $targetPairs a');
        tick.value++;
        await tester.pump();

        final firstSurface = find.byType(CodeBlockRenderSurface).first;
        final before = tester.renderObject<RenderCodeBlockSurface>(
          firstSurface,
        );

        acc.append(' more tokens');
        tick.value++;
        await tester.pump();
        expect(
          identical(
            before,
            tester.renderObject<RenderCodeBlockSurface>(firstSurface),
          ),
          isTrue,
        );
        acc.append('\n\n');
      }

      // Open a code fence in the live tail: mounts ONE CodeBlockSurface and keeps the SAME RenderCodeBlockSurface alive on close.
      acc.append('```rust\nlet open_a = 1;\n');
      tick.value++;
      await tester.pump();
      final openSurfaces = find.byType(CodeBlockRenderSurface);
      final countBeforeClose = openSurfaces.evaluate().length;
      final roBeforeClose = tester.renderObject<RenderCodeBlockSurface>(
        openSurfaces.last,
      );

      acc.append('let open_b = 2;\n```\n\nFinal tail line.');
      tick.value++;
      await tester.pump();
      expect(
        find.byType(CodeBlockRenderSurface),
        findsNWidgets(countBeforeClose),
      );
      final roAfterClose = tester.renderObject<RenderCodeBlockSurface>(
        find.byType(CodeBlockRenderSurface).last,
      );
      expect(identical(roBeforeClose, roAfterClose), isTrue);
      expect(roAfterClose.debugPainterDisposeCount, 0);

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
