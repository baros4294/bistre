import 'dart:async';
import 'dart:io';

import 'package:bistre_app/design/overlays/context_menu.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/design/theme/lazy_font_gate.dart';
import 'package:bistre_app/features/chat/feed/content_direction.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/feed/plain_preview.dart';
import 'package:bistre_app/features/chat/markdown/code_block_surface.dart';
import 'package:bistre_app/features/chat/markdown/code_wrap_scope.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/markdown/math_folio_view.dart';
import 'package:bistre_app/features/chat/markdown/mermaid_canvas_view.dart';
import 'package:bistre_app/features/chat/markdown/render_code_block_surface.dart';
import 'package:bistre_app/features/chat/markdown/svg_preview_painter.dart';
import 'package:bistre_app/features/shell/screen/boot_failed_page.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/crash_recorder.dart';
import 'package:bistre_app/platform/desktop_host.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

bool _mathFontLoaded = false;

Future<void> _ensureMathFont(WidgetTester tester) async {
  if (_mathFontLoaded) return;
  await tester.runAsync(() async {
    final file = File('assets/fonts/noto-sans-math-regular.ttf').existsSync()
        ? File('assets/fonts/noto-sans-math-regular.ttf')
        : File('apps/bistre_app/assets/fonts/noto-sans-math-regular.ttf');
    await LazyFontGate.math.ensureLoaded(
      sources: [
        Future<ByteData>.value(ByteData.sublistView(file.readAsBytesSync())),
      ],
    );
    await Future<void>.delayed(Duration.zero);
  });
  _mathFontLoaded = true;
  await tester.pump();
}

void main() {
  group('fenced svg path parser', () {
    Rect bounds(String d) => parseSvgPathData(d).getBounds();

    test('absolute and relative lines draw the same square', () {
      const square = Rect.fromLTRB(10, 10, 90, 90);
      expect(bounds('M10 10 L90 10 L90 90 L10 90 Z'), square);
      expect(bounds('m10,10 h80 v80 h-80 z'), square);
      expect(bounds('M10 10 90 10 90 90'), square);
    });

    test('a smooth quadratic mirrors the previous control point', () {
      expect(bounds('M0 0 Q5 10 10 0 T20 0').top, lessThan(0));
    });

    test('arcs read compact flags and turn toward positive angles', () {
      final arc = bounds('M0 50a50 50 0 01100 0');
      expect(arc.left, closeTo(0, 0.5));
      expect(arc.right, closeTo(100, 0.5));
      expect(arc.top, closeTo(0, 1));
      expect(arc.bottom, closeTo(50, 0.5));
    });

    test('cubic curves reach their end point', () {
      final curve = bounds('M0 0 C0 100 100 100 100 0');
      expect(curve.left, 0);
      expect(curve.right, 100);
      expect(curve.bottom, greaterThan(50));
    });

    test('a bad token keeps what came before it', () {
      expect(bounds('M0 0 L10 10 L x 40'), const Rect.fromLTRB(0, 0, 10, 10));
      expect(parseSvgPathData('nonsense').getBounds(), Rect.zero);
    });

    test('a huge path stops at the number cap', () {
      final d = StringBuffer('M0 0');
      for (var i = 1; i <= kMaxSvgPathNumbers; i++) {
        d.write(' L$i 0');
      }
      final right = bounds(d.toString()).right;
      expect(right, lessThan(kMaxSvgPathNumbers / 2 + 1));
      expect(right, greaterThan(kMaxSvgPathNumbers / 2 - 2));
    });
  });

  group('math, GFM tables, and Mermaid rendering', () {
    test('MathFolioView symbol substitution preserves longer commands', () {
      final rendered = MathFolioView.renderInlineUnicode(
        r'\leftarrow \subseteq \left( x \right) \le y',
      );
      expect(rendered, contains('\u2190'));
      expect(rendered, contains('\u2286'));
      expect(rendered, contains('\u2264'));
      expect(rendered, isNot(contains('\u2264ftarrow')));
      expect(rendered, isNot(contains('\u2282eq')));
    });

    testWidgets(
      'MathFolioView caps recursion depth and Markdown handles currency + empty fence',
      (tester) async {
        await _ensureMathFont(tester);
        final deep =
            '${List<String>.filled(40, r'\frac{1}{').join()}x${List<String>.filled(40, '}').join()}';

        await pumpThemed(
          tester,
          Column(
            children: <Widget>[
              MathFolioView(latex: deep, onCopyLatex: (_) {}),
              MarkdownFolioView(
                markdown:
                    '```\n```\nAfter empty fence\n\nPrice \$10 and \$x^2\$',
                onCopyCode: (_) {},
              ),
            ],
          ),
          withOverlay: false,
        );
        expect(
          find.textContaining('After empty fence', findRichText: true),
          findsOneWidget,
        );
        expect(
          find.textContaining(r'Price $10', findRichText: true),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'inline dollar currency stays plain text while real inline math still renders',
      (tester) async {
        await _ensureMathFont(tester);
        final shell = await ShellHarness.pump(tester);
        try {
          await shell.controller.submitPassage(
            r'Plan costs $10 to $20 per month, while $\alpha + \beta$ is math.',
          );
          await tester.pumpAndSettle(const Duration(milliseconds: 250));

          final richTexts = tester
              .widgetList<Text>(find.byType(Text))
              .map(
                (t) =>
                    t.textSpan?.toPlainText(includeSemanticsLabels: false) ??
                    t.data ??
                    '',
              )
              .join('\n');
          expect(richTexts, contains(r'Plan costs $10 to $20 per month'));
          expect(richTexts, contains('α + β'));
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await shell.dispose();
        }
      },
    );

    testWidgets(
      'GFM Tables, NotoSansMath LaTeX, and Mermaid CustomPainter render cleanly with copy actions',
      (tester) async {
        await _ensureMathFont(tester);
        String? lastCopied;
        const sampleMarkdown = r'''
## Architecture Summary

Inline math $\alpha + \beta = \gamma$ renders inline.

$$
\frac{a + b}{\sqrt{c^2 + 1}}
$$

| Layer | Runtime | Footprint |
| :--- | :---: | ---: |
| UI | Pure Widgets | 10 primitives |
| Core | Pure Rust | 30 MB |

```mermaid
flowchart LR
  UI[Sepia UI] --> Core[Rust Core]
  Core --> DB[SQLite WAL]
```
''';

        final l10n = await pumpThemed(
          tester,
          SingleChildScrollView(
            child: MarkdownFolioView(
              markdown: sampleMarkdown,
              onCopyCode: (v) => lastCopied = v,
            ),
          ),
          withOverlay: false,
          settle: true,
        );

        expect(find.text('Architecture Summary'), findsOneWidget);
        expect(find.text('Pure Rust'), findsOneWidget);
        expect(find.byType(CustomPaint), findsWidgets);

        await tester.tap(
          find.byWidgetPredicate(
            (w) =>
                w is BistreIconButton &&
                w.semanticsLabel == l10n.t(L10nKey.chatTableCopyCsv),
          ),
        );
        await tester.pump();
        expect(lastCopied, contains('Layer,Runtime,Footprint'));
        expect(lastCopied, contains('Core,Pure Rust,30 MB'));
        await tester.pump(const Duration(milliseconds: 1500));
      },
    );
  });

  group('code cards, SVG preview, and mobile soft-wrap', () {
    testWidgets('code card right-click opens context menu with copy and fold', (
      tester,
    ) async {
      String? copied;
      final l10n = await pumpThemed(
        tester,
        Center(
          child: SizedBox(
            width: 520,
            child: MarkdownFolioView(
              markdown: '```dart\nvoid main() {}\n```',
              onCopyCode: (code) => copied = code,
            ),
          ),
        ),
        size: const Size(800, 600),
        settle: true,
      );

      await tester.tap(
        find.byType(ContextMenuRegion),
        buttons: kSecondaryMouseButton,
      );
      await tester.pumpAndSettle();

      expect(find.text(l10n.t(L10nKey.chatCodeCopy)), findsOneWidget);
      await tester.tap(find.text(l10n.t(L10nKey.chatCodeCopy)));
      await tester.pumpAndSettle();
      expect(copied, 'void main() {}');
    });

    testWidgets(
      'fenced svg code card toggles inline Preview and Source cleanly',
      (tester) async {
        final l10n = await pumpThemed(
          tester,
          Center(
            child: SizedBox(
              width: 520,
              child: MarkdownFolioView(
                markdown: '```svg\n<svg viewBox="0 0 100 100"><circle cx="50" cy="50" r="30" fill="#A83625"/></svg>\n```',
                onCopyCode: (_) {},
              ),
            ),
          ),
          size: const Size(800, 600),
          settle: true,
        );

        final previewChip = find.text(l10n.t(L10nKey.chatSvgPreview));
        expect(previewChip, findsOneWidget);
        await tester.tap(previewChip);
        await tester.pumpAndSettle();

        expect(find.text(l10n.t(L10nKey.chatSvgSource)), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'mobile code fences soft-wrap at 360 px and 200% text without overflow',
      (tester) async {
        final overrides = CodeWrapOverrides();
        addTearDown(overrides.dispose);
        const md =
            '```kotlin\nfun exportName(title: String, id: String): String = title.take(48) + "-" + id\n```';

        final l10n = await pumpThemed(
          tester,
          CodeWrapScope(
            wrapByDefault: true,
            overrides: overrides,
            child: MarkdownFolioView(markdown: md, onCopyCode: (_) {}),
          ),
          size: const Size(360, 800),
          textScale: 2.0,
          withOverlay: false,
        );
        expect(tester.takeException(), isNull);
        final codeRo = tester.renderObject<RenderCodeBlockSurface>(
          find.byType(CodeBlockRenderSurface),
        );
        expect(codeRo.debugWrapped(), isTrue);
        expect(codeRo.debugMaxScrollExtentX(), 0.0);

        await tester.tap(
          find.bySemanticsLabel(l10n.t(L10nKey.chatCodeNoWrap)).first,
        );
        await tester.pump();
        expect(codeRo.debugWrapped(), isFalse);
        expect(codeRo.debugMaxScrollExtentX(), greaterThan(0.0));
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('directionality, emoji slicing, and plain previews', () {
    test('a message takes its direction from its first strong character', () {
      expect(
        contentDirection('How should we keep WAL fast?'),
        TextDirection.ltr,
      );
      expect(contentDirection('**Tiếng Việt** trước'), TextDirection.ltr);
      expect(contentDirection('## مرحبا بالعالم'), TextDirection.rtl);
      expect(contentDirection('42: שלום'), TextDirection.rtl);
      expect(contentDirection('123 ... !'), isNull);
    });

    testWidgets(
      'an English reply inside the Arabic UI lays out left to right',
      (tester) async {
        await tester.pumpWidget(
          Directionality(
            textDirection: TextDirection.rtl,
            child: BistreTheme(
              data: BistreThemeData.resolve(isDark: false),
              child: MarkdownFolioView(
                markdown: 'Readers run concurrently:',
                onCopyCode: (_) {},
              ),
            ),
          ),
        );
        final text = find.textContaining(
          'Readers run concurrently',
          findRichText: true,
        );
        expect(text, findsOneWidget);
        expect(Directionality.of(tester.element(text)), TextDirection.ltr);
      },
    );

    test('a cut by length never splits an emoji', () {
      expect(
        clipText('Trip \u{1F600}\u{1F600}\u{1F600}', 6),
        'Trip \u{1F600}…',
      );
      expect(clipText('short', 6), 'short');
      expect(wholeUnits('a\u{1F600}b', 2), 3);
      expect(wholeUnits('abc', 2), 2);
      expect(
        middleEllipsis(
          '\u{1F600}\u{1F600}\u{1F600}\u{1F600}\u{1F600}\u{1F600}\u{1F600}\u{1F600}\u{1F600}\u{1F600}.png',
          max: 9,
        ),
        '\u{1F600}\u{1F600}\u{1F600}…\u{1F600}.png',
      );
    });

    test('previews drop Markdown marks', () {
      expect(
        plainPreview('## Plan\n- **ship** `v2` [notes](https://x.test)'),
        'Plan ship v2 notes',
      );
      expect(
        plainPreview(
          'Isolating writes avoids `SQLITE_BUSY` in snake_case code',
        ),
        'Isolating writes avoids SQLITE_BUSY in snake_case code',
      );
      expect(plainPreview('a' * 200).length, 109);
    });

    test(
      'plainPreview caches by (source, maxChars) with bounded LRU eviction',
      () {
        resetPlainPreviewCacheForTest();
        addTearDown(resetPlainPreviewCacheForTest);

        expect(plainPreview('## Hello **world**'), 'Hello world');
        expect(plainPreview('## Hello **world**'), 'Hello world');
        expect(debugPlainPreviewComputeCount, 1);
        expect(debugPlainPreviewCacheLength, 1);

        expect(plainPreview('## Hello **world**', maxChars: 5), 'Hello…');
        expect(debugPlainPreviewComputeCount, 2);
        expect(debugPlainPreviewCacheLength, 2);

        resetPlainPreviewCacheForTest();
        for (var i = 0; i < kPlainPreviewCacheCapacity; i++) {
          expect(plainPreview('entry $i'), 'entry $i');
        }
        expect(debugPlainPreviewCacheLength, kPlainPreviewCacheCapacity);

        // Promote entry 0 to MRU so entry 1 becomes the LRU victim.
        final beforePromote = debugPlainPreviewComputeCount;
        expect(plainPreview('entry 0'), 'entry 0');
        expect(debugPlainPreviewComputeCount, beforePromote);

        expect(plainPreview('entry overflow'), 'entry overflow');
        expect(debugPlainPreviewCacheLength, kPlainPreviewCacheCapacity);

        final afterOverflow = debugPlainPreviewComputeCount;
        expect(plainPreview('entry 0'), 'entry 0');
        expect(debugPlainPreviewComputeCount, afterOverflow);
        expect(plainPreview('entry 1'), 'entry 1');
        expect(debugPlainPreviewComputeCount, afterOverflow + 1);
      },
    );
  });

  group('Math AST / matrix caps and Mermaid canvas bounds', () {
    testWidgets(
      'MathFolioView caps AST nodes at 400, matrix cells at 100, and avoids IntrinsicWidth/NaN',
      (tester) async {
        String buildFrac(int d) => d <= 0
            ? 'x'
            : r'\frac{' + buildFrac(d - 1) + '}{' + buildFrac(d - 1) + '}';
        final deepFrac = buildFrac(10);
        expect(
          MathFolioView.debugCountAstNodes(deepFrac),
          lessThanOrEqualTo(MathFolioView.maxAstNodes),
        );

        final row = List<String>.filled(20, 'a').join(' & ');
        final hugeMatrix =
            r'\begin{pmatrix}' +
            List<String>.filled(12, row).join(r' \\ ') +
            r'\end{pmatrix}';
        expect(
          MathFolioView.debugCountMatrixCells(hugeMatrix),
          lessThanOrEqualTo(MathFolioView.maxMatrixCells),
        );

        final l10n = loadShellCatalogs();
        await tester.pumpWidget(
          Directionality(
            textDirection: TextDirection.ltr,
            child: BistreTheme(
              data: BistreThemeData.warmSepia,
              child: BistreLocalizations(
                controller: l10n,
                child: SingleChildScrollView(
                  child: Column(
                    children: [
                      MathFolioView(latex: deepFrac, onCopyLatex: (_) {}),
                      MathFolioView(latex: hugeMatrix, onCopyLatex: (_) {}),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        expect(find.byType(IntrinsicWidth), findsNothing);
        final box = tester.getSize(find.byType(MathFolioView).first);
        expect(box.width.isFinite && box.height.isFinite, isTrue);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'MermaidCanvasView bounds canvas to 8192x8192, stabilizes shouldRepaint, and disposes TextPainters',
      (tester) async {
        final wideFlow = StringBuffer('flowchart LR\n');
        final tallSeq = StringBuffer('sequenceDiagram\n');
        for (var i = 0; i < 300; i++) {
          wideFlow.writeln('N$i[Node $i] --> N${i + 1}[Node ${i + 1}]');
          tallSeq.writeln('P$i->>P${i + 1}: msg $i');
        }
        final flowSize = MermaidCanvasView.debugComputeCanvasSize(
          wideFlow.toString(),
        );
        final seqSize = MermaidCanvasView.debugComputeCanvasSize(
          tallSeq.toString(),
        );
        expect(
          flowSize.width,
          lessThanOrEqualTo(MermaidCanvasView.maxCanvasExtent),
        );
        expect(
          flowSize.height,
          lessThanOrEqualTo(MermaidCanvasView.maxCanvasExtent),
        );
        expect(
          seqSize.width,
          lessThanOrEqualTo(MermaidCanvasView.maxCanvasExtent),
        );
        expect(
          seqSize.height,
          lessThanOrEqualTo(MermaidCanvasView.maxCanvasExtent),
        );

        final l10n = loadShellCatalogs();
        const src = 'flowchart TD\nA[Start] --> B[End]';
        Widget buildCard() => Directionality(
          textDirection: TextDirection.ltr,
          child: BistreTheme(
            data: BistreThemeData.warmSepia,
            child: BistreLocalizations(
              controller: l10n,
              child: MermaidCanvasView(source: src, onCopySource: (_) {}),
            ),
          ),
        );
        final canvasFinder = find.descendant(
          of: find.descendant(
            of: find.byType(SingleChildScrollView),
            matching: find.byWidgetPredicate(
              (w) => w is SizedBox && (w.width ?? 0) >= 100,
            ),
          ),
          matching: find.byType(CustomPaint),
        );
        await tester.pumpWidget(buildCard());
        final p1 = tester.widget<CustomPaint>(canvasFinder).painter!;
        await tester.pumpWidget(buildCard());
        final p2 = tester.widget<CustomPaint>(canvasFinder).painter!;
        expect(p2.shouldRepaint(p1), isFalse);
        expect(MermaidCanvasView.debugActiveTextPainters, 0);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('narrow markdown table renders without overflow', (
      tester,
    ) async {
      await pumpThemed(
        tester,
        SingleChildScrollView(
          child: MarkdownFolioView(
            markdown: '| Key | Val |\n| - | - |\n| A | 1 |',
            onCopyCode: (_) {},
          ),
        ),
        size: const Size(560, 400),
        withOverlay: false,
        settle: true,
      );

      expect(find.byType(Table), findsOneWidget);
      expect(find.text('Key'), findsOneWidget);
      expect(find.text('Val'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'wide markdown table scrolls horizontally in LTR and RTL without overflow',
      (tester) async {
        const wideLtrMd = '''
| ColA | ColB | ColC | ColD | ColE |
| - | - | - | - | - |
| LongValueAlpha12345 | LongValueBeta12345 | LongValueGamma12345 | LongValueDelta12345 | LongValueEpsilon12345 |
''';
        await pumpThemed(
          tester,
          SingleChildScrollView(
            child: MarkdownFolioView(markdown: wideLtrMd, onCopyCode: (_) {}),
          ),
          size: const Size(320, 400),
          withOverlay: false,
          settle: true,
        );

        expect(find.byType(Table), findsOneWidget);
        expect(find.text('ColA'), findsOneWidget);
        expect(tester.takeException(), isNull);

        const wideRtlMd = '''
| العمود الأول | العمود الثاني | العمود الثالث | العمود الرابع |
| - | - | - | - |
| قيمة طويلة جدا للاختبار الأول | قيمة طويلة جدا للاختبار الثاني | قيمة طويلة جدا للاختبار الثالث | قيمة طويلة جدا للاختبار الرابع |
''';
        await pumpThemed(
          tester,
          SingleChildScrollView(
            child: MarkdownFolioView(markdown: wideRtlMd, onCopyCode: (_) {}),
          ),
          locale: 'ar',
          size: const Size(320, 400),
          withOverlay: false,
          settle: true,
        );
        expect(find.byType(Table), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  });

  testWidgets(
    'BootFailedPage offers Try again, redacted Copy details, desktop Open data folder, and support link',
    (t) async {
      final dir = Directory.systemTemp.createTempSync('bistre_boot_ui_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final err = StateError('boot failed bearer sk-proj-secret1234567890');
      CrashRecorder.recordSync(dir.path, err, StackTrace.current);
      final writes = mockClipboard(t);
      final calls = <(String, Map<Object?, Object?>)>[];
      final opened = Completer<void>();
      bool rec(String n, Object? args) {
        if (args is Map<Object?, Object?>) {
          calls.add((n, args));
          if ((n == 'openFolder' || n == 'open_folder') &&
              !opened.isCompleted) {
            opened.complete();
          }
        }
        return true;
      }

      mockHostChannel(t, (c) => rec(c.method, c.arguments));
      BistreDesktopHost.debugLinuxHostCallOverride = (a, args) async =>
          rec(a, args);
      addTearDown(() => BistreDesktopHost.debugLinuxHostCallOverride = null);
      var retried = false;
      const diag = 'diag.storage.migration_failed';
      BootFailedPage page(bool desktop) => BootFailedPage(
        diagnosticKey: diag,
        diagnosticDetail: desktop ? 'schema_v18' : null,
        bootDataDir: dir.path,
        isDesktopOverride: desktop,
        onRetry: () => retried = true,
      );
      final l10n = await pumpFresh(t, page(true));
      Finder btn(L10nKey k) => find.widgetWithText(EngravedButton, l10n.t(k));
      for (final f in [
        btn(L10nKey.bootTryAgain),
        btn(L10nKey.bootCopyDetails),
        btn(L10nKey.bootOpenDataFolder),
        find.text(l10n.t(L10nKey.bootSupportLink)),
      ]) {
        await t.tap(f);
      }
      for (var i = 0; i < 40 && !opened.isCompleted; i++) {
        await t.runAsync(() => Future<void>.delayed(Duration.zero));
        await t.pump();
      }
      expect(retried, isTrue);
      expect(
        writes.last,
        allOf(
          contains('diagnostic=$diag'),
          contains('detail=schema_v18'),
          contains('[REDACTED]'),
          isNot(contains('sk-proj-secret1234567890')),
        ),
      );
      bool hit(String a, String b, String k, String v) =>
          calls.any((c) => (c.$1 == a || c.$1 == b) && c.$2[k] == v);
      expect(hit('openFolder', 'open_folder', 'path', dir.path), isTrue);
      const url = BootFailedPage.supportUrl;
      expect(hit('openWebLink', 'open_web_link', 'url', url), isTrue);
      await pumpFresh(t, page(false));
      expect(btn(L10nKey.bootOpenDataFolder), findsNothing);
    },
  );

  testWidgets(
    'BootFailedPage scrolls cleanly without overflow at 320x480, 200% text scale, and edge-to-edge insets',
    (t) async {
      final writes = mockClipboard(t);
      final calls = <(String, Map<Object?, Object?>)>[];
      mockHostChannel(t, (c) {
        if (c.arguments is Map<Object?, Object?>) {
          calls.add((c.method, c.arguments as Map<Object?, Object?>));
        }
        return true;
      });
      BistreDesktopHost.debugLinuxHostCallOverride = (a, args) async {
        calls.add((a, args));
        return true;
      };
      addTearDown(() => BistreDesktopHost.debugLinuxHostCallOverride = null);
      var retried = false;
      const insets = EdgeInsets.only(top: 44, bottom: 34);
      final l10n = await pumpFresh(
        t,
        BootFailedPage(
          diagnosticKey: 'diag.storage.migration_failed',
          diagnosticDetail: 'schema_v18',
          isDesktopOverride: false,
          onRetry: () => retried = true,
        ),
        size: const Size(320, 480),
        textScale: 2.0,
        padding: insets,
      );
      expect(t.takeException(), isNull);
      final scrollFinder = find.byType(SingleChildScrollView);
      expect(scrollFinder, findsOneWidget);
      final scrollRect = t.getRect(scrollFinder);
      expect(scrollRect.top, greaterThanOrEqualTo(insets.top));
      expect(scrollRect.bottom, lessThanOrEqualTo(480 - insets.bottom));

      final retryBtn = find.widgetWithText(
        EngravedButton,
        l10n.t(L10nKey.bootTryAgain),
      );
      final copyBtn = find.widgetWithText(
        EngravedButton,
        l10n.t(L10nKey.bootCopyDetails),
      );
      final supportLink = find.text(l10n.t(L10nKey.bootSupportLink));
      for (final target in [retryBtn, copyBtn, supportLink]) {
        await t.ensureVisible(target);
        await t.pump();
        await t.tap(target);
        await t.pump();
      }
      expect(t.takeException(), isNull);
      expect(retried, isTrue);
      expect(writes, isNotEmpty);
      expect(
        calls.any(
          (c) =>
              (c.$1 == 'openWebLink' || c.$1 == 'open_web_link') &&
              c.$2['url'] == BootFailedPage.supportUrl,
        ),
        isTrue,
      );
    },
  );
}
