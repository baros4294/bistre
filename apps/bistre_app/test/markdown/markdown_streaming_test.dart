import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/bridge/display_frame.dart';
import 'package:bistre_app/design/layout/formatters.dart' show bidiIsolateRtl;
import 'package:bistre_app/design/overlays/context_menu.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/design/theme/lazy_font_gate.dart';
import 'package:bistre_app/features/chat/feed/streaming_frame_scheduler.dart';
import 'package:bistre_app/features/chat/markdown/code_block_bands.dart';
import 'package:bistre_app/features/chat/markdown/code_block_controller.dart';
import 'package:bistre_app/features/chat/markdown/code_block_surface.dart';
import 'package:bistre_app/features/chat/markdown/code_syntax_highlighter.dart';
import 'package:bistre_app/features/chat/markdown/code_wrap_scope.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/markdown/math_folio_view.dart';
import 'package:bistre_app/features/chat/markdown/mermaid_canvas_view.dart';
import 'package:bistre_app/features/chat/markdown/render_code_block_surface.dart';
import 'package:bistre_app/features/chat/markdown/streaming_markdown_tracker.dart';
import 'package:bistre_app/features/chat/markdown/svg_preview_painter.dart';
import 'package:bistre_app/features/chat/overlays/floating_voice_pill.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

/// Streaming Markdown regressions (Spec 08 "Code Fences"): line chunking, shell reuse,
/// parse cache bounds, incremental AST parity, tail stabilization, and 120 Hz pacing.
void main() {
  late BistreLocalizationController l10n;
  late CodeWrapOverrides overrides;

  setUp(() {
    l10n = loadShellCatalogs();
    overrides = CodeWrapOverrides();
  });
  tearDown(() => overrides.dispose());

  Widget host(
    String markdown, {
    BistreThemeData theme = BistreThemeData.warmSepia,
    bool foldCodeBlocks = false,
    ValueChanged<String>? onCopyCode,
    void Function(String, String)? onSaveCode,
  }) => BistreLocalizations(
    controller: l10n,
    child: Directionality(
      textDirection: l10n.textDirection,
      child: BistreTheme(
        data: theme,
        child: CodeWrapScope(
          wrapByDefault: false,
          overrides: overrides,
          child: SingleChildScrollView(
            child: MarkdownFolioView(
              markdown: markdown,
              foldCodeBlocks: foldCodeBlocks,
              onCopyCode: onCopyCode ?? (_) {},
              onSaveCode: onSaveCode,
            ),
          ),
        ),
      ),
    ),
  );

  RenderCodeBlockSurface surfaceOf(WidgetTester tester) =>
      tester.renderObject<RenderCodeBlockSurface>(
        find.byType(CodeBlockRenderSurface).first,
      );
  Finder btn(L10nKey key) => find.bySemanticsLabel(l10n.t(key));
  String codeOf(String body) => '```rust\n$body';
  String codeHeader(String lang, int count) => l10n.t(
    L10nKey.chatCodeHeader,
    <String, Object?>{'language': lang, 'count': count},
  );
  CodeSurfaceEnv testEnv(BistreThemeData theme) => CodeSurfaceEnv(
    theme: theme,
    l10n: l10n,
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

  group('streaming code fences & unified code surface', () {
    testWidgets('long fences render all lines cleanly in CodeBlockSurface', (
      tester,
    ) async {
      final code = List<String>.generate(
        100,
        (i) => 'let v$i = $i;',
      ).join('\n');
      await tester.pumpWidget(host('${codeOf(code)}\n```\n'));
      final ro = surfaceOf(tester);
      expect(ro.debugLineCount(), 100);
      expect(ro.debugBandCount(), greaterThanOrEqualTo(1));
      expect(tester.takeException(), isNull);
    });

    testWidgets('finished bands are reused while the fence streams', (
      tester,
    ) async {
      final buf = StringBuffer();
      for (var i = 0; i < kCodeBandMaxLines; i++) {
        buf.write('let v$i = $i;\n');
      }
      await tester.pumpWidget(host(codeOf(buf.toString())));
      final roBefore = surfaceOf(tester);
      final bandsBefore = roBefore.debugBandCount();

      buf.write('let grown = 1;\n');
      await tester.pumpWidget(host(codeOf(buf.toString())));
      final roAfter = surfaceOf(tester);
      expect(identical(roBefore, roAfter), isTrue);
      expect(roAfter.debugPainterDisposeCount, 0);
      expect(roAfter.debugBandCount(), bandsBefore + 1);
      expect(roAfter.debugLineCount(), kCodeBandMaxLines + 1);
    });

    test('CodeBandStore.syncFromController coalesces bounded bands with zero resets across 220 monotonic rope deltas', () {
      const theme = BistreThemeData.warmSepia;
      final env = testEnv(theme);
      final acc = ChunkedTextAccumulator();
      final otherAcc = ChunkedTextAccumulator()..append('let other = 0;\n');
      final store = CodeBandStore();
      final ctrl = CodeBlockController(language: 'rust');
      addTearDown(ctrl.dispose);
      LiveTextRope? firstRope;
      CodeLineBand? firstBand;

      for (var i = 0; i < 220; i++) {
        acc.append('let a_$i = $i;\nlet b_$i = ${i + 1};\n');
        final rope = acc.snapshot();
        firstRope ??= rope;
        expect(rope.sameSource(firstRope), isTrue);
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
        if (firstBand == null && store.bands.isNotEmpty) {
          firstBand = store.bands.first;
        }
      }
      expect(store.painterDisposeCount, 0);
      expect(store.completedLineCount, 440);
      expect(
        store.bands.length,
        (440 + kCodeBandMaxLines - 1) ~/ kCodeBandMaxLines,
      );
      expect(store.bands.first.sealed, isTrue);
      expect(store.bands.first.lineCount, kCodeBandMaxLines);
      expect(identical(store.bands.first, firstBand), isTrue);
      expect(firstRope!.sameSource(otherAcc.snapshot()), isFalse);
      expect(firstRope.sameSource(null), isFalse);

      // Accumulator reset clears prior bands cleanly.
      acc.reset();
      acc.append(List<String>.generate(12, (i) => 'let r_$i = $i;\n').join());
      final resetRope = acc.snapshot();
      expect(resetRope.sameSource(firstRope), isFalse);
      ctrl.update(
        language: 'rust',
        sourceRope: resetRope,
        codeEnd: resetRope.length,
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
      expect(identical(store.bands.first, firstBand), isFalse);
    });

    testWidgets(
      'CodeBlockSurface preserves laid-out bands across appends and resets on theme change',
      (tester) async {
        final acc = ChunkedTextAccumulator();
        Widget buildCard(LiveTextRope rope, {BistreThemeData? theme}) =>
            BistreLocalizations(
              controller: l10n,
              child: Directionality(
                textDirection: TextDirection.ltr,
                child: BistreTheme(
                  data: theme ?? BistreThemeData.warmSepia,
                  child: CodeWrapScope(
                    wrapByDefault: false,
                    overrides: overrides,
                    child: SingleChildScrollView(
                      child: CodeBlockSurface(
                        language: 'rust',
                        sourceRope: rope,
                        codeEnd: rope.length,
                        isOpen: true,
                        onCopyCode: (_) {},
                      ),
                    ),
                  ),
                ),
              ),
            );

        for (var i = 0; i < 136; i++) {
          acc.append('let line_$i = compute($i);\n');
        }
        await tester.pumpWidget(buildCard(acc.snapshot()));
        final roBefore = surfaceOf(tester);

        for (var batch = 0; batch < 9; batch++) {
          for (var j = 0; j < 8; j++) {
            final idx = 136 + batch * 8 + j;
            acc.append('let line_$idx = compute($idx);\n');
          }
          await tester.pumpWidget(buildCard(acc.snapshot()));
        }

        final roAfter = surfaceOf(tester);
        expect(identical(roBefore, roAfter), isTrue);
        expect(roAfter.debugPainterDisposeCount, 0);
        expect(roAfter.debugLineCount(), 208);

        // Theme change resets and relayouts bands.
        await tester.pumpWidget(
          buildCard(acc.snapshot(), theme: BistreThemeData.warmDark),
        );
        expect(roAfter.debugPainterDisposeCount, greaterThan(0));
      },
    );

    testWidgets('a closing fence ends the streaming fast path', (tester) async {
      var md = codeOf('fn a() {}\n');
      await tester.pumpWidget(host(md));
      await tester.pumpWidget(host(md = '$md``'));
      await tester.pumpWidget(host(md = '$md`\nAfter the fence.'));
      expect(find.text('After the fence.', findRichText: true), findsOneWidget);
      final ro = surfaceOf(tester);
      expect(ro.debugLineCount(), 1);
      expect(ro.debugBandCount(), 1);
    });

    testWidgets(
      'cached code card shell preserves surface and header controls across streaming deltas',
      (tester) async {
        final sem = tester.ensureSemantics();
        try {
          final buf = StringBuffer();
          for (var i = 0; i < 10; i++) {
            buf.write('let line_$i = compute_value($i);\n');
          }
          await tester.pumpWidget(
            host(codeOf(buf.toString()), onSaveCode: (_, _) {}),
          );

          final roBefore = surfaceOf(tester);
          expect(roBefore.debugHeaderLabel(), codeHeader('rust', 10));
          expect(btn(L10nKey.chatCodeWrap), findsOneWidget);
          expect(btn(L10nKey.chatCodeFold), findsOneWidget);
          expect(btn(L10nKey.chatCodeSave), findsOneWidget);
          expect(btn(L10nKey.chatCodeCopy), findsOneWidget);

          for (var i = 10; i < 15; i++) {
            buf.write('let line_$i = compute_value($i);\n');
          }
          await tester.pumpWidget(
            host(codeOf(buf.toString()), onSaveCode: (_, _) {}),
          );

          final roAfter = surfaceOf(tester);
          expect(identical(roBefore, roAfter), isTrue);
          expect(roAfter.debugHeaderLabel(), codeHeader('rust', 15));
          expect(roAfter.debugLineCount(), 15);
        } finally {
          sem.dispose();
        }
      },
    );

    testWidgets(
      'cached code card shell handles wrap, fold, copy, and save actions',
      (tester) async {
        final sem = tester.ensureSemantics();
        try {
          String? copiedCode;
          String? savedCode;
          String? savedLang;

          Future<void> pumpCard(
            String md, {
            bool fold = false,
            bool save = true,
          }) => tester.pumpWidget(
            host(
              md,
              foldCodeBlocks: fold,
              onCopyCode: (code) => copiedCode = code,
              onSaveCode: save
                  ? (code, lang) {
                      savedCode = code;
                      savedLang = lang;
                    }
                  : null,
            ),
          );

          var body =
              'fn alpha() -> i32 { 1 }\nfn beta() -> i32 { 2 }\nfn gamma() -> i32 { 3 }\n';
          await pumpCard(codeOf(body));

          expect(surfaceOf(tester).debugGutterWidth(), greaterThan(0.0));
          await tester.tap(btn(L10nKey.chatCodeWrap));
          await tester.pump();
          expect(surfaceOf(tester).debugGutterWidth(), 0.0);
          expect(btn(L10nKey.chatCodeNoWrap), findsOneWidget);

          final expandedH = surfaceOf(tester).size.height;
          await tester.tap(btn(L10nKey.chatCodeFold));
          await tester.pumpAndSettle();
          expect(btn(L10nKey.chatCodeUnfold), findsOneWidget);
          expect(surfaceOf(tester).size.height, lessThan(expandedH));

          await tester.tap(btn(L10nKey.chatCodeUnfold));
          await tester.pumpAndSettle();
          expect(surfaceOf(tester).size.height, closeTo(expandedH, 0.5));

          await pumpCard(codeOf(body), fold: true);
          await tester.pumpAndSettle();
          expect(btn(L10nKey.chatCodeUnfold), findsOneWidget);
          await pumpCard(codeOf(body));
          await tester.pumpAndSettle();

          body = '${body}fn delta() -> i32 { 4 }\n';
          await pumpCard(codeOf(body));
          await tester.tap(btn(L10nKey.chatCodeCopy));
          await tester.pump();
          expect(copiedCode, contains('fn delta()'));
          expect(btn(L10nKey.chatActionCopied), findsOneWidget);
          await tester.pump(const Duration(milliseconds: 1500));
          expect(btn(L10nKey.chatCodeCopy), findsOneWidget);

          await tester.tap(btn(L10nKey.chatCodeSave));
          await tester.pump();
          expect(savedCode, contains('fn delta()'));
          expect(savedLang, 'rust');

          await pumpCard(codeOf(body), save: false);
          expect(btn(L10nKey.chatCodeSave), findsNothing);
        } finally {
          sem.dispose();
        }
      },
    );

    testWidgets(
      'cached code card updates on theme, locale, and streaming SVG preview',
      (tester) async {
        final sem = tester.ensureSemantics();
        try {
          const body =
              'fn alpha() -> i32 { 1 }\nfn beta() -> i32 { 2 }\nfn gamma() -> i32 { 3 }\nfn delta() -> i32 { 4 }\n';
          Future<void> pumpCard(
            String md, {
            BistreThemeData theme = BistreThemeData.warmSepia,
          }) => tester.pumpWidget(host(md, theme: theme));

          await pumpCard(codeOf(body), theme: BistreThemeData.warmDark);
          expect(surfaceOf(tester).debugLineCount(), 4);

          l10n.setLocale('ar');
          await pumpCard(codeOf(body), theme: BistreThemeData.warmDark);
          expect(btn(L10nKey.chatCodeCopy), findsOneWidget);
          expect(btn(L10nKey.chatCodeFold), findsOneWidget);
          expect(btn(L10nKey.chatCodeWrap), findsOneWidget);
          expect(
            surfaceOf(tester).debugHeaderLabel(),
            '${l10n.isolateLtr('rust')} (${bidiIsolateRtl('4 أسطر')})',
          );
          l10n.setLocale('en');

          var svg =
              '<svg viewBox="0 0 100 100"><circle cx="20" cy="20" r="10" fill="#8B5014"/>';
          await pumpCard('```svg\n$svg');
          await tester.tap(btn(L10nKey.chatSvgPreviewHint));
          await tester.pump();
          expect(btn(L10nKey.chatSvgSourceHint), findsOneWidget);
          SafeSvgPreviewPainter svgPainter() =>
              tester
                      .widget<CustomPaint>(
                        find.byWidgetPredicate(
                          (w) =>
                              w is CustomPaint &&
                              w.painter is SafeSvgPreviewPainter,
                        ),
                      )
                      .painter!
                  as SafeSvgPreviewPainter;

          expect(svgPainter().svgSource, contains('<circle'));
          svg = '$svg<rect x="40" y="40" width="20" height="20"/></svg>';
          await pumpCard('```svg\n$svg');
          expect(svgPainter().svgSource, contains('<rect'));

          await tester.tap(btn(L10nKey.chatSvgSourceHint));
          await tester.pump();
          expect(btn(L10nKey.chatSvgPreviewHint), findsOneWidget);
        } finally {
          sem.dispose();
        }
      },
    );
  });

  group('parse cache, incremental AST, and 120 Hz scheduler', () {
    test('resolveCodeBaseStyle caches per theme and invalidates on theme change or cache clear', () {
      clearSyntaxHighlightCaches();
      const light = BistreThemeData.warmSepia;
      const dark = BistreThemeData.warmDark;

      final lightFirst = resolveCodeBaseStyle(light);
      final lightSecond = resolveCodeBaseStyle(light);
      expect(identical(lightFirst, lightSecond), isTrue);

      final span = highlightCodeSpans('let x = 1;', light, language: 'rust');
      expect(identical(span.style, lightFirst), isTrue);

      final darkFirst = resolveCodeBaseStyle(dark);
      final darkSecond = resolveCodeBaseStyle(dark);
      expect(darkFirst.color, isNot(lightFirst.color));
      expect(identical(darkFirst, darkSecond), isTrue);

      clearSyntaxHighlightCaches();
      final lightAfterClear = resolveCodeBaseStyle(light);
      expect(identical(lightAfterClear, lightFirst), isFalse);
      expect(lightAfterClear, lightFirst);
      clearSyntaxHighlightCaches();
    });

    testWidgets(
      'streaming 87 KB prose and fence uses rope O(delta), zero flattens, zero resets, and bypasses AST cache',
      (tester) async {
        MarkdownFolioView.debugClearParseCache();
        MarkdownFolioView.parseBlocks('Prior completed message');
        final initialCache = MarkdownFolioView.debugParseCacheEntries;
        expect(initialCache, 1);

        const intro = '# Streaming Benchmark\n\nFirst completed paragraph.\n\n';
        final codeLine =
            '    let value_${'x' * 24} = compute_checkpoint(frames, budget);\n';
        final buf = StringBuffer(intro)..write('```rust\nfn probe() {\n');
        while (buf.length < 87 * 1024) {
          buf.write(codeLine);
        }
        buf.write('}\n```\n\nClosing summary.\n');
        final fullText = buf.toString();

        final acc = ChunkedTextAccumulator();
        LiveTextRope.debugTotalFlattenCount = 0;
        StreamingMarkdownTracker.debugResetCounters();

        Widget buildStreamView(
          LiveTextRope? rope, {
          required bool isStreaming,
          String markdown = '',
          int version = 0,
        }) => BistreLocalizations(
          controller: l10n,
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: BistreTheme(
              data: BistreThemeData.warmSepia,
              child: CodeWrapScope(
                wrapByDefault: false,
                overrides: overrides,
                child: SingleChildScrollView(
                  child: MarkdownFolioView(
                    markdown: markdown,
                    streamRope: rope,
                    streamId: 'stream-87k',
                    streamVersion: version,
                    isStreaming: isStreaming,
                    onCopyCode: (_) {},
                  ),
                ),
              ),
            ),
          ),
        );

        var version = 0;
        var sawOpenRopeFence = false;
        for (var i = 0; i < fullText.length; i += 480) {
          final end = i + 480 > fullText.length ? fullText.length : i + 480;
          acc.append(fullText.substring(i, end));
          final rope = acc.snapshot();
          version++;
          await tester.pumpWidget(
            buildStreamView(rope, isStreaming: true, version: version),
          );
          if (!sawOpenRopeFence && rope.length > intro.length + 1200) {
            final view = tester.widget<CodeBlockSurface>(
              find.byType(CodeBlockSurface),
            );
            expect(view.controller?.sourceRope ?? view.sourceRope, isNotNull);
            expect(
              view.controller?.codeStart ?? view.codeStart,
              greaterThan(0),
            );
            expect(view.controller?.codeEnd ?? view.codeEnd, rope.length);
            sawOpenRopeFence = true;
          }
        }

        expect(sawOpenRopeFence, isTrue);
        expect(LiveTextRope.debugTotalFlattenCount, 0);
        expect(StreamingMarkdownTracker.debugFullRopeSliceCount, 0);
        expect(
          StreamingMarkdownTracker.debugMaxTailSliceLength,
          lessThan(2048),
        );
        expect(MarkdownFolioView.debugParseCacheEntries, initialCache);
        expect(surfaceOf(tester).debugPainterDisposeCount, 0);
        expect(
          find.text('Closing summary.', findRichText: true),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'stream completion reconciles parity with cold parse and caches only final AST',
      (tester) async {
        await tester.runAsync(LazyFontGate.math.ensureLoaded);
        await tester.pump();
        MarkdownFolioView.debugClearParseCache();
        const fullMd = '''
# Title

Intro with **bold**, `code`, and [ref][r1].

- [x] Done item
  - Nested item
- [ ] Open item

| Col A | Col B |
| - | -: |
| one | two |

> [!TIP]
> Helpful note.

<details>
<summary>More info</summary>

Hidden paragraph.

</details>

\$\$
x^2 + y^2 = z^2
\$\$

```mermaid
graph TD
  A --> B
```

````md
```rs
fn nested() {}
```
````

```rust
fn main() {
    println!("hi");
}
```

[r1]: https://example.invalid/spec
''';

        final acc = ChunkedTextAccumulator();
        Widget wrapView({
          required String markdown,
          LiveTextRope? rope,
          required bool isStreaming,
          int version = 0,
        }) => BistreLocalizations(
          controller: l10n,
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: BistreTheme(
              data: BistreThemeData.warmSepia,
              child: CodeWrapScope(
                wrapByDefault: false,
                overrides: overrides,
                child: SingleChildScrollView(
                  child: MarkdownFolioView(
                    markdown: markdown,
                    streamRope: rope,
                    streamId: 'parity-stream',
                    streamVersion: version,
                    isStreaming: isStreaming,
                    onCopyCode: (_) {},
                  ),
                ),
              ),
            ),
          ),
        );

        var ver = 0;
        for (var i = 0; i < fullMd.length; i += 24) {
          final end = i + 24 > fullMd.length ? fullMd.length : i + 24;
          acc.append(fullMd.substring(i, end));
          await tester.pumpWidget(
            wrapView(
              markdown: '',
              rope: acc.snapshot(),
              isStreaming: true,
              version: ++ver,
            ),
          );
        }
        expect(MarkdownFolioView.debugParseCacheEntries, 0);

        await tester.pumpWidget(
          wrapView(markdown: fullMd, isStreaming: false, version: ++ver),
        );
        await tester.pumpAndSettle();
        expect(MarkdownFolioView.debugParseCacheEntries, 1);

        List<String> collectTexts() => tester
            .widgetList<RichText>(find.byType(RichText))
            .map((r) => r.text.toPlainText())
            .toList();

        final reconciledTexts = collectTexts();
        final reconciledCards = tester
            .widgetList<CodeBlockSurface>(find.byType(CodeBlockSurface))
            .length;
        final reconciledTables = tester
            .widgetList<Table>(find.byType(Table))
            .length;
        final reconciledMath = tester
            .widgetList<MathFolioView>(find.byType(MathFolioView))
            .length;
        final reconciledMermaid = tester
            .widgetList<MermaidCanvasView>(find.byType(MermaidCanvasView))
            .length;

        MarkdownFolioView.debugClearParseCache();
        await tester.pumpWidget(host(fullMd));
        await tester.pumpAndSettle();

        expect(reconciledTexts, collectTexts());
        expect(
          reconciledCards,
          tester
              .widgetList<CodeBlockSurface>(find.byType(CodeBlockSurface))
              .length,
        );
        expect(
          reconciledTables,
          tester.widgetList<Table>(find.byType(Table)).length,
        );
        expect(
          reconciledMath,
          tester.widgetList<MathFolioView>(find.byType(MathFolioView)).length,
        );
        expect(
          reconciledMermaid,
          tester
              .widgetList<MermaidCanvasView>(find.byType(MermaidCanvasView))
              .length,
        );
        expect(tester.takeException(), isNull);
      },
    );
  });

  testWidgets(
    'TabSwitcherModal and FloatingVoicePill keep StreamingPulseDot decorative',
    (tester) async {
      final sem = tester.ensureSemantics();
      try {
        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        final t1 = gw.seedThread(title: 'Alpha Notes', updatedAtMs: 2000);
        final t2 = gw.seedThread(title: 'Beta Draft', updatedAtMs: 1000);
        final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New');
        addTearDown(() async {
          ctrl.dispose();
          await gw.shutdown();
        });
        await ctrl.lifecycleController.bootstrap('memory');
        await ctrl.selectThread(t2.id);
        await ctrl.selectThread(t1.id);
        gw.emit(RunStartedEvent(threadId: t2.id, nodeId: 'run-beta'));
        ctrl.media.dictatingActive = true;

        final l10n = await pumpFresh(
          tester,
          FloatingVoicePill(controller: ctrl),
        );
        await tester.pump();

        List<String> labelsOf(SemanticsNode root) {
          final out = <String>[];
          void visit(SemanticsNode n) {
            if (n.label.isNotEmpty) out.add(n.label);
            n.visitChildren((c) {
              visit(c);
              return true;
            });
          }

          visit(root);
          return out;
        }

        final voiceLabels = labelsOf(
          tester.getSemantics(find.byType(FloatingVoicePill)),
        );
        expect(
          voiceLabels
              .where((l) => l.contains(l10n.t(L10nKey.voicePillListening)))
              .length,
          1,
        );
      } finally {
        sem.dispose();
      }
    },
  );

  test('StreamingMarkdownTracker commits completed blocks incrementally via Rust StreamFrameProjector and disposes cleanly', () {
    StreamingMarkdownTracker.debugResetCounters();
    final acc = ChunkedTextAccumulator();
    final tracker = StreamingMarkdownTracker();
    addTearDown(tracker.dispose);

    acc.append('First paragraph.\n\n');
    expect(
      tracker.sync(
        streamId: 'tracker-unit',
        rope: acc.snapshot(),
        markdown: '',
      ),
      isTrue,
    );
    expect(tracker.committedCount, 1);
    expect(tracker.blocks.length, 1);

    acc.append('```rust\nlet x = 1;\n');
    expect(
      tracker.sync(
        streamId: 'tracker-unit',
        rope: acc.snapshot(),
        markdown: '',
      ),
      isFalse,
    );
    expect(StreamingMarkdownTracker.debugLastTailSliceLength, 0);
    expect(tracker.blocks.last, isA<CodeDisplayBlock>());
    expect((tracker.blocks.last as CodeDisplayBlock).isOpen, isTrue);
    expect((tracker.blocks.last as CodeDisplayBlock).isRopeBacked, isTrue);

    acc.append('```\n\nTail prose');
    expect(
      tracker.sync(
        streamId: 'tracker-unit',
        rope: acc.snapshot(),
        markdown: '',
      ),
      isFalse,
    );
    expect(tracker.committedCount, 2);
    expect((tracker.blocks[1] as CodeDisplayBlock).isOpen, isFalse);
    expect(tracker.blocks.length, 3);
    expect(tracker.blocks.last, isA<ParagraphDisplayBlock>());
    expect(StreamingMarkdownTracker.debugMaxTailSliceLength, lessThan(256));

    tracker.dispose();
    expect(tracker.isEmpty, isTrue);
  });

  testWidgets(
    'ContextMenuRegion defers entriesBuilder and FolioOverlay until opened',
    (tester) async {
      var buildCount = 0;
      var selected = false;
      await pumpFresh(
        tester,
        ContextMenuRegion(
          entriesBuilder: () {
            buildCount++;
            return <ContextMenuEntry>[
              ContextMenuEntry(
                label: 'Inspect item',
                icon: BistreUiIcon.copy,
                onSelected: () => selected = true,
              ),
            ];
          },
          child: const SizedBox(
            width: 120,
            height: 40,
            child: Text('Row target'),
          ),
        ),
      );
      expect(buildCount, 0);
      expect(find.byType(FolioOverlay), findsOneWidget);
      expect(find.byType(FolioOverlayFade), findsNothing);

      await tester.tap(find.text('Row target'), buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      expect(buildCount, 1);
      expect(find.byType(FolioOverlayFade), findsOneWidget);
      expect(find.text('Inspect item'), findsOneWidget);

      await tester.tap(find.text('Inspect item'));
      await tester.pumpAndSettle();
      expect(selected, isTrue);
    },
  );

  testWidgets(
    'MarkdownFolioView lays out tables with cached FixedColumnWidth instead of IntrinsicColumnWidth',
    (tester) async {
      const md =
          '| Col A | Col B | Col C |\n'
          '| --- | :---: | ---: |\n'
          '| Alpha | Beta value | 42 |\n';
      await tester.pumpWidget(host(md));
      await tester.pumpAndSettle();

      final tables = tester.widgetList<Table>(find.byType(Table)).toList();
      expect(tables, hasLength(1));
      final widths = tables.single.columnWidths;
      expect(widths, isNotNull);
      expect(widths!.length, 3);
      for (final w in widths.values) {
        expect(w, isA<FixedColumnWidth>());
      }
      expect(tables.single.defaultColumnWidth, isA<FixedColumnWidth>());
    },
  );

  testWidgets(
    'CodeBlockSurface skips horizontal focus detector until content overflows',
    (tester) async {
      await tester.pumpWidget(host('```rust\nlet x = 1;\n```\n'));
      await tester.pumpAndSettle();
      expect(find.byType(FocusableActionDetector), findsNothing);
      expect(surfaceOf(tester).debugMaxScrollExtentX(), 0.0);

      final wideLine = 'let wide = "${'x' * 240}";';
      await tester.pumpWidget(host('```rust\n$wideLine\n```\n'));
      await tester.pumpAndSettle();
      expect(surfaceOf(tester).debugMaxScrollExtentX(), greaterThan(0.0));
      expect(find.byType(FocusableActionDetector), findsOneWidget);
    },
  );

  test('CodeBandStore reuses laid-out bands when streaming fence closes', () {
    const theme = BistreThemeData.warmSepia;
    final env = testEnv(theme);
    final store = CodeBandStore();
    const tail = 'let a = 1;\nlet b = 2;\nlet c = 3;';
    final ctrl = CodeBlockController(
      language: 'rust',
      code: tail,
      isOpen: true,
    );
    addTearDown(ctrl.dispose);
    store.syncFromController(
      ctrl,
      env,
      env.defaultStyle,
      initial: true,
      wrap: false,
      folded: false,
      hasBoundedWidth: true,
    );
    final bandBefore = store.bands.first;
    ctrl.update(language: 'rust', code: tail, isOpen: false);
    store.syncFromController(
      ctrl,
      env,
      env.defaultStyle,
      initial: false,
      wrap: false,
      folded: false,
      hasBoundedWidth: true,
    );
    expect(store.painterDisposeCount, 0);
    expect(identical(store.bands.first, bandBefore), isTrue);
    expect(store.bands.map((b) => b.text).join('\n'), tail);
  });

  testWidgets(
    'banded gutter, decoupled header layout, clip culling, and prefix meta short-circuit hold across 200-line stream',
    (tester) async {
      final acc = ChunkedTextAccumulator();
      for (var i = 0; i < 10; i++) {
        acc.append('let line_$i = compute_value($i);\n');
      }
      final ctrl = CodeBlockController(
        language: 'rust',
        sourceRope: acc.snapshot(),
        codeEnd: acc.snapshot().length,
        isOpen: true,
      );
      addTearDown(ctrl.dispose);
      CodeBlockSurface.debugHeadMetaResolveCount = 0;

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
                child: SizedBox(
                  width: 640,
                  height: 260,
                  child: SingleChildScrollView(
                    child: CodeBlockSurface(
                      controller: ctrl,
                      language: 'rust',
                      isOpen: true,
                      onCopyCode: (_) {},
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      final ro = surfaceOf(tester);
      final headerLayoutsInitial = ro.debugHeaderLabelLayoutCount;
      final headMetaInitial = CodeBlockSurface.debugHeadMetaResolveCount;
      final gutterWidthBefore100 = ro.debugGutterWidth();

      // Stream lines 10..98 (crossing multiple bands without crossing 100 digits).
      for (var i = 10; i < 99; i++) {
        acc.append('let line_$i = compute_value($i);\n');
        final snap = acc.snapshot();
        ctrl.update(
          language: 'rust',
          sourceRope: snap,
          codeEnd: snap.length,
          isOpen: true,
        );
        await tester.pump();
      }

      expect(ro.debugHeaderLabelLayoutCount, headerLayoutsInitial);
      expect(CodeBlockSurface.debugHeadMetaResolveCount, headMetaInitial);
      expect(ro.debugPainterDisposeCount, 0);

      // Cross digit threshold 99 -> 100 and continue to 200 lines.
      for (var i = 99; i < 200; i++) {
        acc.append('let line_$i = compute_value($i);\n');
        final snap = acc.snapshot();
        ctrl.update(
          language: 'rust',
          sourceRope: snap,
          codeEnd: snap.length,
          isOpen: true,
        );
        await tester.pump();
      }

      expect(ro.debugGutterWidth(), greaterThan(gutterWidthBefore100));
      expect(ro.debugBandCount(), lessThanOrEqualTo(13));
      expect(ro.debugGutterBandCount(), ro.debugBandCount());
      expect(ro.debugHeaderLabelLayoutCount, headerLayoutsInitial);

      // Verify _paintBody culls offscreen bands under a clipped viewport.
      final topLayer = ContainerLayer();
      final topCtx = _ClippedTestPaintingContext(
        topLayer,
        const Rect.fromLTWH(0, 0, 640, 260),
      );
      topCtx.canvas.clipRect(const Rect.fromLTWH(0, 0, 640, 260));
      ro.paint(topCtx, Offset.zero);
      topCtx.finish();
      topLayer.dispose();
      expect(ro.debugLastPaintedCodeBands, greaterThan(0));
      expect(ro.debugLastPaintedCodeBands, lessThan(ro.debugBandCount()));
      expect(ro.debugLastPaintedGutterBands, greaterThan(0));
      expect(
        ro.debugLastPaintedGutterBands,
        lessThan(ro.debugGutterBandCount()),
      );

      // Closing the fence triggers header label layout with the final line count.
      final finalSnap = acc.snapshot();
      ctrl.update(
        language: 'rust',
        sourceRope: finalSnap,
        codeEnd: finalSnap.length,
        isOpen: false,
      );
      await tester.pump();
      expect(ro.debugHeaderLabelLayoutCount, headerLayoutsInitial + 1);
      expect(ro.debugHeaderLabel(), codeHeader('rust', 200));
    },
  );

  testWidgets(
    'MarkdownStreamingBody reuses identical CodeSurfaceEnv across consecutive live ticks',
    (tester) async {
      final acc = ChunkedTextAccumulator()
        ..append('```rust\nlet line_0 = 0;\n');
      Widget buildStream(LiveTextRope rope, int version) => BistreLocalizations(
        controller: l10n,
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: BistreTheme(
            data: BistreThemeData.warmSepia,
            child: CodeWrapScope(
              wrapByDefault: false,
              overrides: overrides,
              child: SingleChildScrollView(
                child: MarkdownFolioView(
                  markdown: '',
                  streamRope: rope,
                  streamId: 'env-cache-test',
                  streamVersion: version,
                  isStreaming: true,
                  onCopyCode: (_) {},
                ),
              ),
            ),
          ),
        ),
      );

      await tester.pumpWidget(buildStream(acc.snapshot(), 1));
      final firstEnv = tester
          .widget<CodeBlockSurface>(find.byType(CodeBlockSurface))
          .controller!
          .env;
      expect(firstEnv, isNotNull);

      for (var tick = 2; tick <= 6; tick++) {
        acc.append('let line_$tick = $tick;\n');
        await tester.pumpWidget(buildStream(acc.snapshot(), tick));
        final nextEnv = tester
            .widget<CodeBlockSurface>(find.byType(CodeBlockSurface))
            .controller!
            .env;
        expect(identical(nextEnv, firstEnv), isTrue);
      }
    },
  );

  testWidgets(
    'paint culls off-viewport cards and bottom clips while fold animation skips band relayouts',
    (tester) async {
      final acc = ChunkedTextAccumulator();
      for (var i = 0; i < 260; i++) {
        acc.append('let line_$i = compute_value($i);\n');
      }
      final snap = acc.snapshot();
      final ctrl = CodeBlockController(
        language: 'rust',
        sourceRope: snap,
        codeEnd: snap.length,
      );
      addTearDown(ctrl.dispose);

      final sem = tester.ensureSemantics();
      try {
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
                  child: SizedBox(
                    width: 640,
                    height: 260,
                    child: SingleChildScrollView(
                      child: CodeBlockSurface(
                        controller: ctrl,
                        language: 'rust',
                        onCopyCode: (_) {},
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

        final ro = surfaceOf(tester);
        expect(ro.debugBandCount(), greaterThan(8));

        // Completely off-viewport clip paints zero code and gutter bands.
        final offLayer = ContainerLayer();
        final offCtx = _ClippedTestPaintingContext(
          offLayer,
          const Rect.fromLTWH(0, -500, 640, 200),
        );
        offCtx.canvas.clipRect(const Rect.fromLTWH(0, -500, 640, 200));
        ro.paint(offCtx, Offset.zero);
        offCtx.finish();
        offLayer.dispose();
        expect(ro.debugLastPaintedCodeBands, 0);
        expect(ro.debugLastPaintedGutterBands, 0);

        // Bottom-only clip (header scrolled off top) culls top bands cleanly.
        final bottomTop = ro.size.height - 220;
        final botLayer = ContainerLayer();
        final botCtx = _ClippedTestPaintingContext(
          botLayer,
          Rect.fromLTWH(0, bottomTop, 640, 220),
        );
        botCtx.canvas.clipRect(Rect.fromLTWH(0, bottomTop, 640, 220));
        ro.paint(botCtx, Offset.zero);
        botCtx.finish();
        botLayer.dispose();
        expect(ro.debugLastPaintedCodeBands, greaterThan(0));
        expect(ro.debugLastPaintedCodeBands, lessThan(ro.debugBandCount()));
        expect(ro.debugLastPaintedGutterBands, greaterThan(0));
        expect(
          ro.debugLastPaintedGutterBands,
          lessThan(ro.debugGutterBandCount()),
        );

        // Fold animation steps change height without relayouting header or gutter bands.
        await tester.tap(btn(L10nKey.chatCodeFold));
        await tester.pump();
        final headerAfterToggle = ro.debugHeaderLabelLayoutCount;
        final gutterAfterToggle = ro.debugGutterBandLayoutCount;
        for (var frame = 0; frame < 6; frame++) {
          await tester.pump(const Duration(milliseconds: 16));
        }
        expect(ro.debugHeaderLabelLayoutCount, headerAfterToggle);
        expect(ro.debugGutterBandLayoutCount, gutterAfterToggle);
        expect(ro.debugPainterDisposeCount, 0);
        await tester.pumpAndSettle();
      } finally {
        sem.dispose();
      }
    },
  );

  test('CodeLineBand lazy text and StreamingMarkdownTracker dirty tracking stay exact', () {
    const theme = BistreThemeData.warmSepia;
    final env = testEnv(theme);
    final store = CodeBandStore();
    final ctrl = CodeBlockController(
      language: 'rust',
      code: 'let a = 1;\nlet b = 2;\nlet c = 3;',
      isOpen: true,
    );
    addTearDown(ctrl.dispose);
    store.syncFromController(
      ctrl,
      env,
      env.defaultStyle,
      initial: true,
      wrap: false,
      folded: false,
      hasBoundedWidth: true,
    );
    expect(store.bands.single.textLength, 'let a = 1;\nlet b = 2;'.length);
    expect(store.bands.single.text, 'let a = 1;\nlet b = 2;');
    expect(store.totalSelectableChars, ctrl.code.length);

    final acc = ChunkedTextAccumulator()..append('First.\n\nSecond');
    final tracker = StreamingMarkdownTracker();
    addTearDown(tracker.dispose);
    tracker.sync(streamId: 'dirty-track', rope: acc.snapshot(), markdown: '');
    expect(tracker.lastSyncChanged, isTrue);

    // Identical snapshot short-circuits with lastSyncChanged == false.
    tracker.sync(streamId: 'dirty-track', rope: acc.snapshot(), markdown: '');
    expect(tracker.lastSyncChanged, isFalse);
    expect(tracker.firstMutatedIndex, tracker.blocks.length);

    // Tail delta reports only the tail block index as mutated.
    acc.append(' words');
    tracker.sync(streamId: 'dirty-track', rope: acc.snapshot(), markdown: '');
    expect(tracker.lastSyncChanged, isTrue);
    expect(tracker.firstMutatedIndex, tracker.blocks.length - 1);
  });
}

final class _ClippedTestPaintingContext extends PaintingContext {
  _ClippedTestPaintingContext(super.containerLayer, super.estimatedBounds);

  void finish() => stopRecordingIfNeeded();
}
