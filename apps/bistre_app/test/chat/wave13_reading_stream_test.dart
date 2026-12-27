import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/motion/disclosure_reveal.dart';
import 'package:bistre_app/design/motion/folio_activity_indicators.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/design/theme/lazy_font_gate.dart';
import 'package:bistre_app/features/chat/markdown/code_block_surface.dart';
import 'package:bistre_app/features/chat/markdown/markdown_code_card.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/markdown/math_folio_view.dart';
import 'package:bistre_app/features/chat/markdown/mermaid_canvas_view.dart';
import 'package:bistre_app/features/chat/timeline/inline_sources_drawer.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/gallery_harness.dart' show loadBundledFonts;
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

Finder _iconGlyph(BistreUiIcon icon) => find.byWidgetPredicate(
  (w) => w is EngravedIcon && w.assetPath == icon.assetPath,
);

void main() {
  setUpAll(loadBundledFonts);

  testWidgets(
    'BistreCopyIconButton animates VSYNC checkmark morph and snaps under reduced motion',
    (tester) async {
      var copies = 0;
      await pumpThemed(
        tester,
        BistreCopyIconButton(semanticsLabel: 'Copy', onCopy: () => copies++),
        withOverlay: false,
      );

      await tester.tap(find.byType(BistreCopyIconButton));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 48));
      expect(copies, 1);
      expect(find.byType(ScaleTransition), findsOneWidget);
      expect(find.byType(FadeTransition), findsOneWidget);

      await tester.pumpAndSettle();
      expect(find.byType(ScaleTransition), findsNothing);

      await pumpThemed(
        tester,
        MediaQuery(
          data: const MediaQueryData(disableAnimations: true),
          child: BistreCopyIconButton(
            semanticsLabel: 'Copy',
            onCopy: () => copies++,
          ),
        ),
        withOverlay: false,
      );
      await tester.tap(find.byType(BistreCopyIconButton));
      await tester.pump();
      expect(copies, 2);
      expect(find.byType(ScaleTransition), findsNothing);
    },
  );

  testWidgets(
    'CodeBlockSurface uses language glyphs, fold action, and zero box shadows',
    (tester) async {
      final longCode = List<String>.generate(
        18,
        (i) => 'echo "line $i"',
      ).join('\n');
      await pumpThemed(
        tester,
        SingleChildScrollView(
          child: Column(
            children: [
              CodeBlockSurface(language: 'bash', code: longCode, onCopy: () {}),
              CodeBlockSurface(
                language: 'sql',
                code: 'SELECT 1;',
                onCopy: () {},
              ),
              CodeBlockSurface(
                language: 'json',
                code: '{"ok": true}',
                onCopy: () {},
              ),
            ],
          ),
        ),
        size: const Size(760, 720),
        settle: true,
      );

      expect(codeLanguageIcon('bash'), BistreUiIcon.terminal);
      expect(codeLanguageIcon('sql'), BistreUiIcon.tableGrid);
      expect(codeLanguageIcon('json'), BistreUiIcon.document);
      expect(find.byType(CodeBlockSurface), findsNWidgets(3));

      for (final container in tester.widgetList<Container>(
        find.descendant(
          of: find.byType(CodeBlockSurface),
          matching: find.byType(Container),
        ),
      )) {
        final dec = container.decoration;
        if (dec is BoxDecoration) {
          expect(dec.boxShadow, isNull);
        }
      }

      final semantics = tester.ensureSemantics();
      try {
        final firstHeight = tester
            .getSize(find.byType(CodeBlockSurface).first)
            .height;
        await tester.tap(find.bySemanticsLabel('Fold code').first);
        await tester.pumpAndSettle();
        expect(
          tester.getSize(find.byType(CodeBlockSurface).first).height,
          lessThan(firstHeight),
        );
      } finally {
        semantics.dispose();
      }
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'UnifiedThinkingToolDrawer renders semantic status icons and VSYNC disclosure rows',
    (tester) async {
      final running = makeToolStep('r1', 'shell', status: 'running');
      await pumpThemed(
        tester,
        UnifiedThinkingToolDrawer(
          steps: [running],
          totalDurationMs: 420,
          isStreaming: true,
          onCopyCode: (_) {},
        ),
        withOverlay: false,
      );
      expect(find.byType(StreamingPulseDot), findsOneWidget);

      final done = makeToolStep('r2', 'read');
      await pumpThemed(
        tester,
        UnifiedThinkingToolDrawer(
          steps: [done],
          totalDurationMs: 600,
          onCopyCode: (_) {},
        ),
        withOverlay: false,
        settle: true,
      );
      expect(_iconGlyph(BistreUiIcon.check), findsOneWidget);

      final failed = makeToolStep('r3', 'shell', status: 'failed');
      await pumpThemed(
        tester,
        UnifiedThinkingToolDrawer(
          steps: [failed],
          totalDurationMs: 800,
          onCopyCode: (_) {},
        ),
        withOverlay: false,
        settle: true,
      );
      expect(_iconGlyph(BistreUiIcon.info), findsOneWidget);

      final thoughtOnly = makeThoughtStep('t1', 'Checking invariants.');
      await pumpThemed(
        tester,
        UnifiedThinkingToolDrawer(
          steps: [thoughtOnly],
          totalDurationMs: 1200,
          onCopyCode: (_) {},
        ),
        withOverlay: false,
        settle: true,
      );
      expect(_iconGlyph(BistreUiIcon.think), findsOneWidget);
      expect(find.byType(DisclosureReveal), findsOneWidget);
    },
  );

  testWidgets(
    'Editorial Folio artifacts and tonal source pill render cleanly across presets, 320dp, 200% scale, and RTL',
    (tester) async {
      await tester.runAsync(LazyFontGate.math.ensureLoaded);
      const richMarkdown = '''
> **Editorial note**
> Unified artifact framing keeps reading calm across devices.

| Metric | Value |
| --- | ---: |
| Frame time | 6.2 ms |

```mermaid
flowchart LR
  A[Input] --> B[Folio]
```

\$\$E = mc^2\$\$
''';
      final sources = <EngineGroundingSource>[
        const EngineGroundingSource(
          nodeId: 'n1',
          title: 'Bistre Architecture Guide',
          url: 'https://example.org/bistre/guide',
        ),
      ];

      for (final (theme, size, scale, locale) in [
        (BistreThemeData.warmSepia, const Size(760, 900), 1.0, 'en'),
        (BistreThemeData.warmDark, const Size(760, 900), 1.0, 'ar'),
        (
          BistreThemeData.resolve(isDark: false, highContrast: true),
          const Size(320, 900),
          2.0,
          'vi',
        ),
      ]) {
        await pumpThemed(
          tester,
          SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                MarkdownFolioView(markdown: richMarkdown, onCopyCode: (_) {}),
                const SizedBox(height: 8),
                InlineSourcesDrawer(
                  sources: sources,
                  onOpenLink: (_) {},
                  onCopyLink: (_) {},
                ),
              ],
            ),
          ),
          theme: theme,
          size: size,
          textScale: scale,
          locale: locale,
          settle: true,
        );
        expect(find.byType(MermaidCanvasView), findsOneWidget);
        expect(find.byType(MathFolioView), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(InlineSourcesDrawer),
            matching: find.byType(EngravedButton),
          ),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      }

      await tester.tap(
        find.descendant(
          of: find.byType(InlineSourcesDrawer),
          matching: find.byType(EngravedButton),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Bistre Architecture Guide'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
