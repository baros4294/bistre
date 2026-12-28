import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/markdown/diagram_viewer_stage.dart';
import 'package:bistre_app/features/chat/markdown/editorial_citation_popover.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/markdown/mermaid_canvas_view.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

const String _kMermaidFlow = '''
```mermaid
flowchart LR
  A[Sepia UI] --> B[Rust Core] --> C[SQLite WAL]
```
''';

const String _kSvgSnippet = '''
```svg
<svg viewBox="0 0 120 80">
  <title>Architecture schematic</title>
  <rect x="8" y="8" width="44" height="28" rx="4" stroke="#24160E"/>
  <circle cx="92" cy="40" r="18" fill="currentColor"/>
</svg>
```
''';

const List<EngineGroundingSource> _kSampleSources = <EngineGroundingSource>[
  EngineGroundingSource(
    nodeId: 'n1',
    title: 'SQLite Write-Ahead Logging',
    url: 'https://sqlite.org/wal.html',
    citedText:
        'WAL provides significantly faster writes with concurrent readers.',
  ),
];

void main() {
  testWidgets(
    'Wave 61 Mermaid diagram supports spring zoom/reset, keyboard shortcuts, and fullscreen lightbox',
    (tester) async {
      await pumpThemed(
        tester,
        SingleChildScrollView(
          child: MarkdownFolioView(markdown: _kMermaidFlow, onCopyCode: (_) {}),
        ),
        size: const Size(820, 560),
        settle: true,
      );

      expect(find.byType(MermaidCanvasView), findsOneWidget);
      expect(find.byType(DiagramViewerStage), findsOneWidget);

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(tester.getCenter(find.byType(MermaidCanvasView)));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('diagram_zoom_in')));
      await tester.pumpAndSettle();
      expect(find.text('125%'), findsOneWidget);

      await tester.tap(find.byKey(const Key('diagram_zoom_reset')));
      await tester.pumpAndSettle();
      expect(find.text('125%'), findsNothing);

      await tester.tap(find.byKey(const Key('diagram_expand_lightbox')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('diagram_lightbox_surface')), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.equal);
      await tester.pumpAndSettle();
      expect(find.text('125%'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.digit0);
      await tester.pumpAndSettle();
      expect(find.text('100%'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('diagram_lightbox_surface')), findsNothing);
    },
  );

  testWidgets(
    'Wave 61 reduced motion snaps diagram zoom/reset in 0 ms without blur shadows',
    (tester) async {
      final ctrl = DiagramViewportController();
      addTearDown(ctrl.dispose);
      await pumpThemed(
        tester,
        SingleChildScrollView(
          child: DiagramViewerStage(
            title: 'Diagram',
            canvasBg: BistreThemeData.warmSepia.bgSurface,
            controller: ctrl,
            reduceMotionOverride: true,
            canvasBuilder: (_, _) => const SizedBox(width: 240, height: 120),
          ),
        ),
        theme: BistreThemeData.resolve(
          isDark: false,
          reducedEffects: true,
          highContrast: true,
        ),
        size: const Size(760, 420),
        settle: true,
      );

      ctrl.zoomIn();
      await tester.pump();
      expect(ctrl.percent, 125);
      expect(find.text('125%'), findsOneWidget);

      ctrl.reset();
      await tester.pump();
      expect(ctrl.percent, 100);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 61 SVG preview replaces InkChip pill with borderless toggle and DiagramViewerStage',
    (tester) async {
      final l10n = loadShellCatalogs();
      await pumpThemed(
        tester,
        SingleChildScrollView(
          child: MarkdownFolioView(markdown: _kSvgSnippet, onCopyCode: (_) {}),
        ),
        size: const Size(760, 480),
        settle: true,
      );

      expect(find.byType(InkChip), findsNothing);
      await tester.tap(find.text(l10n.t(L10nKey.chatSvgPreview)));
      await tester.pumpAndSettle();
      expect(find.byType(DiagramViewerStage), findsOneWidget);
      expect(find.text(l10n.t(L10nKey.chatSvgSource)), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 61 editorial citation opens hairline source popover on desktop hover and mobile tap with Escape dismiss',
    (tester) async {
      final opened = <String>[];
      const md = 'Readers stay unblocked [1](https://sqlite.org/wal.html).';
      await pumpThemed(
        tester,
        SingleChildScrollView(
          child: MarkdownFolioView(
            markdown: md,
            sources: _kSampleSources,
            onCopyCode: (_) {},
            onOpenLink: opened.add,
          ),
        ),
        size: const Size(800, 420),
        settle: true,
      );

      final badge = find.byType(EditorialCitationBadge);
      expect(badge, findsOneWidget);

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(tester.getCenter(badge));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('citation_source_popover')), findsOneWidget);
      expect(find.text('SQLite Write-Ahead Logging'), findsOneWidget);
      expect(find.text('sqlite.org'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('citation_source_popover')), findsNothing);

      // Mobile tap opens the popover and exposes >= 48 dp touch target.
      await pumpThemed(
        tester,
        SingleChildScrollView(
          child: MarkdownFolioView(
            markdown: md,
            sources: _kSampleSources,
            onCopyCode: (_) {},
            onOpenLink: opened.add,
          ),
        ),
        size: const Size(360, 640),
        settle: true,
      );
      final expander = find.descendant(
        of: find.byType(EditorialCitationBadge),
        matching: find.byType(TapTargetExpander),
      );
      expect(expander, findsOneWidget);
      expect(tester.widget<TapTargetExpander>(expander).minSize, 48.0);

      await tester.tap(find.byType(EditorialCitationBadge));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('citation_source_popover')), findsOneWidget);

      await tester.tap(find.byKey(const Key('citation_popover_open')));
      await tester.pumpAndSettle();
      expect(opened, <String>['https://sqlite.org/wal.html']);
    },
  );

  testWidgets(
    'Wave 61 diagram and citation surfaces pass all 4 presets, High Contrast, Arabic RTL, Vietnamese, 320 dp, and 200% scale',
    (tester) async {
      const md = 'Summary [1](https://sqlite.org/wal.html).\n\n$_kMermaidFlow';
      for (final preset in BistreThemePreset.presets) {
        await pumpThemed(
          tester,
          SingleChildScrollView(
            child: MarkdownFolioView(
              markdown: md,
              sources: _kSampleSources,
              onCopyCode: (_) {},
            ),
          ),
          theme: preset.theme,
          size: const Size(760, 520),
          settle: true,
        );
        expect(tester.takeException(), isNull, reason: 'preset=${preset.id}');
      }
      for (final (locale, width, scale, reduced) in const [
        ('ar', 320.0, 2.0, false),
        ('vi', 320.0, 2.0, true),
      ]) {
        await pumpThemed(
          tester,
          SingleChildScrollView(
            child: MarkdownFolioView(
              markdown: md,
              sources: _kSampleSources,
              onCopyCode: (_) {},
              reduceMotionOverride: reduced,
            ),
          ),
          theme: BistreThemeData.resolve(
            isDark: false,
            reducedEffects: reduced,
            highContrast: reduced,
          ),
          locale: locale,
          size: Size(width, 640),
          textScale: scale,
          settle: true,
        );
        expect(tester.takeException(), isNull, reason: 'locale=$locale');
      }
    },
  );

  test(
    'Wave 61 AGENTS.md docs parity removes stale 10 MiB MP4 cap wording',
    () {
      final agentsFile = File('../../AGENTS.md').existsSync()
          ? File('../../AGENTS.md')
          : File('AGENTS.md');
      final uiDesignFile = File('../../docs/UI_DESIGN.md').existsSync()
          ? File('../../docs/UI_DESIGN.md')
          : File('docs/UI_DESIGN.md');
      final agentsContent = agentsFile.readAsStringSync();
      final uiDesignContent = uiDesignFile.readAsStringSync();
      expect(agentsContent, isNot(contains('<= 10 MiB')));
      expect(agentsContent, isNot(contains('--max-bytes')));
      expect(agentsContent, contains('docs/UI_DESIGN.md'));
      expect(agentsContent.split('\n').length, lessThan(60));
      expect(agentsFile.lengthSync(), lessThan(7000));
      expect(uiDesignContent, isNot(contains('<= 10 MiB')));
      expect(uiDesignContent, isNot(contains('--max-bytes')));
      expect(uiDesignContent, contains('-crf 1'));
    },
  );
}
