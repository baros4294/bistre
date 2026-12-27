import 'dart:io';
import 'dart:ui' show FontFeature, PointerDeviceKind;

import 'package:bistre_app/bridge/display_frame.dart';
import 'package:bistre_app/design/controls/bistre_action_row.dart';
import 'package:bistre_app/design/controls/focusable_horizontal_scroller.dart';
import 'package:bistre_app/design/primitives/tap_target_expander.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/markdown/markdown_code_card.dart';
import 'package:bistre_app/features/chat/markdown/markdown_fenced_special_bodies.dart';
import 'package:bistre_app/features/chat/markdown/markdown_table_card.dart';
import 'package:bistre_app/features/chat/markdown/syntax_specimen.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

const String _kRustSample = '''
// WAL checkpoint budget
pub fn checkpoint_wal(limit: usize) -> Result<i64, Error> {
    let retries = 3;
    let mode = "TRUNCATE";
    Ok(retries as i64 + limit as i64)
}''';

const String _kDiffSample = '''
--- a/crates/bistre-storage/src/wal.rs
+++ b/crates/bistre-storage/src/wal.rs
@@ -12,4 +12,5 @@ pub fn configure_wal(conn: &Connection) -> Result<()> {
 pub fn configure_wal(conn: &Connection) -> Result<()> {
-    conn.pragma_update(None, "synchronous", "FULL")?;
+    conn.pragma_update(None, "synchronous", "NORMAL")?;
+    conn.pragma_update(None, "wal_autocheckpoint", 1000)?;
     Ok(())
 }''';

const String _kTerminalSample = r'''
$ cargo test -p bistre-protocol display_frame
running 14 tests
test display_frame::tests::diff_frame_slices ... ok
test result: ok. 14 passed; 0 failed; finished in 0.04s''';

DisplayTableCell _cell(String text) => DisplayTableCell(
  runs: <DisplayRun>[DisplayRun(kind: 'text', text: text)],
  plain: text,
);

TableDisplayBlock _buildSampleTable() => TableDisplayBlock(
  id: 'tbl-w69',
  alignments: const <TextAlign>[
    TextAlign.start,
    TextAlign.end,
    TextAlign.end,
    TextAlign.end,
  ],
  header: <DisplayTableCell>[
    _cell('Mode'),
    _cell('p50 Latency'),
    _cell('p99 Latency'),
    _cell('Pages'),
  ],
  rows: <List<DisplayTableCell>>[
    <DisplayTableCell>[
      _cell('PASSIVE'),
      _cell('1.4 ms'),
      _cell('4.8 ms'),
      _cell('128'),
    ],
    <DisplayTableCell>[
      _cell('FULL'),
      _cell('6.2 ms'),
      _cell('18.4 ms'),
      _cell('512'),
    ],
    <DisplayTableCell>[
      _cell('TRUNCATE'),
      _cell('9.1 ms'),
      _cell('24.0 ms'),
      _cell('1024'),
    ],
  ],
  csv: 'Mode,p50 Latency,p99 Latency,Pages\nPASSIVE,1.4 ms,4.8 ms,128',
  markdown: '| Mode | p50 Latency | p99 Latency | Pages |',
);

void main() {
  testWidgets(
    'Wave 69 syntax tokens and line number gutter meet WCAG AA/AAA across presets and RTL',
    (tester) async {
      for (final preset in BistreThemePreset.presets) {
        final theme = preset.theme;
        final raw = BistreSyntaxPalette.forId(
          theme.effectiveSyntaxThemeId,
          isDark: theme.isDark,
        );
        final surface = theme.codeCardSurface;
        final normal = raw.resolvedOn(surface);
        final hc = raw.resolvedOn(surface, minRatio: 7.0);
        for (final color in <Color>[
          normal.base,
          normal.comment,
          normal.string,
          normal.keyword,
          normal.typeOrNumber,
          normal.function,
        ]) {
          expect(
            BistreContrast.contrastRatio(surface.toARGB32(), color.toARGB32()),
            greaterThanOrEqualTo(4.5),
          );
        }
        for (final color in <Color>[
          hc.base,
          hc.comment,
          hc.string,
          hc.keyword,
          hc.typeOrNumber,
          hc.function,
        ]) {
          expect(
            BistreContrast.contrastRatio(surface.toARGB32(), color.toARGB32()),
            greaterThanOrEqualTo(7.0),
          );
        }
      }

      await pumpThemed(
        tester,
        const Directionality(
          textDirection: TextDirection.rtl,
          child: CodeLineNumberGutter(
            lineCount: 6,
            surfaceColor: Color(0xFFEAE7E2),
          ),
        ),
        locale: 'ar',
        settle: true,
      );
      final gutterText = tester.widget<Text>(
        find.descendant(
          of: find.byType(CodeLineNumberGutter),
          matching: find.byType(Text),
        ),
      );
      expect(gutterText.textDirection, TextDirection.ltr);
      expect(
        gutterText.style?.fontFeatures,
        contains(const FontFeature.tabularFigures()),
      );
    },
  );

  testWidgets(
    'Wave 69 FencedCodeCard supports quiet desktop hover actions, copy feedback, fold, and mobile tap targets',
    (tester) async {
      String? copied;
      await pumpThemed(
        tester,
        SingleChildScrollView(
          child: FencedCodeCard(
            language: 'rust',
            code: _kRustSample,
            onCopyCode: (v) => copied = v,
          ),
        ),
        size: const Size(900, 600),
        settle: true,
      );

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(tester.getCenter(find.byType(FencedCodeCard)));
      await tester.pumpAndSettle();

      await tester.tap(find.byType(BistreCopyIconButton));
      await tester.pump();
      expect(copied, _kRustSample);
      await tester.pump(const Duration(seconds: 2));

      final foldFinder = find.descendant(
        of: find.byType(FencedCodeCard),
        matching: find.byType(AnimatedRotation),
      );
      await tester.tap(foldFinder);
      await tester.pumpAndSettle();
      await tester.tap(foldFinder);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      await pumpThemed(
        tester,
        SingleChildScrollView(
          child: FencedCodeCard(
            language: 'rust',
            code: _kRustSample,
            onCopyCode: (_) {},
          ),
        ),
        size: const Size(360, 780),
        settle: true,
      );
      final targets = tester
          .widgetList<AdaptiveTapTarget>(
            find.descendant(
              of: find.byType(FencedCodeCard),
              matching: find.byType(AdaptiveTapTarget),
            ),
          )
          .toList();
      expect(targets, isNotEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 69 fenced diff blocks render AAA stripes, LTR gutters in Arabic RTL, and clean 320 dp wrap',
    (tester) async {
      for (final preset in BistreThemePreset.presets) {
        final theme = preset.theme;
        final surface = theme.codeCardSurface;
        final added = resolveFencedDiffPalette(theme, 'added', surface);
        final removed = resolveFencedDiffPalette(theme, 'removed', surface);
        expect(added.stripeWidth, 2.0);
        expect(removed.stripeWidth, 2.0);
        expect(
          BistreContrast.contrastRatio(
            added.bg.toARGB32(),
            added.codeColor.toARGB32(),
          ),
          greaterThanOrEqualTo(7.0),
        );
        expect(
          BistreContrast.contrastRatio(
            removed.bg.toARGB32(),
            removed.codeColor.toARGB32(),
          ),
          greaterThanOrEqualTo(7.0),
        );
        final hcAdded = resolveFencedDiffPalette(
          BistreThemeData.resolve(
            isDark: theme.isDark,
            themeId: preset.id,
            highContrast: true,
          ),
          'added',
          surface,
        );
        expect(hcAdded.stripeWidth, 3.0);
      }

      await pumpThemed(
        tester,
        SingleChildScrollView(
          child: FencedCodeCard(
            language: 'diff',
            code: _kDiffSample,
            onCopyCode: (_) {},
          ),
        ),
        size: const Size(320, 640),
        locale: 'ar',
        settle: true,
      );

      expect(find.byType(FencedDiffBody), findsOneWidget);
      final bodyDir = tester.widget<Directionality>(
        find.byKey(const ValueKey<String>('fenced_diff_body')),
      );
      expect(bodyDir.textDirection, TextDirection.ltr);
      expect(
        find.byKey(const ValueKey<String>('fenced_diff_gutter_added')),
        findsWidgets,
      );
      expect(
        find.byKey(const ValueKey<String>('fenced_diff_gutter_removed')),
        findsWidgets,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 69 fenced terminal blocks separate recessed command bands and output with 1 px hairline',
    (tester) async {
      final bands = parseTerminalTranscript(_kTerminalSample);
      expect(bands, isNotNull);
      expect(bands!.length, 2);
      expect(bands.first.isCommand, isTrue);
      expect(bands.last.isCommand, isFalse);

      await pumpThemed(
        tester,
        SingleChildScrollView(
          child: FencedCodeCard(
            language: 'console',
            code: _kTerminalSample,
            onCopyCode: (_) {},
          ),
        ),
        size: const Size(320, 640),
        settle: true,
      );

      expect(find.byType(FencedTerminalBody), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('terminal_command_band_0')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('terminal_output_band_1')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 69 MarkdownTableCard uses recessed header, numeric tabular alignment, scroll fade at 320 dp + 200%, and RTL order',
    (tester) async {
      final block = _buildSampleTable();

      await pumpThemed(
        tester,
        SingleChildScrollView(
          child: MarkdownTableCard(
            block: block,
            renderMath: false,
            onCopyCode: (_) {},
            onOpenLink: (_) {},
          ),
        ),
        size: const Size(320, 640),
        textScale: 2.0,
        settle: true,
      );
      expect(find.byType(FocusableHorizontalScroller), findsOneWidget);
      final table = tester.widget<Table>(find.byType(Table));
      expect(
        table.border?.horizontalInside.color,
        BistreThemeData.warmSepia.borderHairline,
      );
      expect(tester.takeException(), isNull);

      await pumpThemed(
        tester,
        SingleChildScrollView(
          child: MarkdownTableCard(
            block: block,
            renderMath: false,
            onCopyCode: (_) {},
            onOpenLink: (_) {},
          ),
        ),
        size: const Size(640, 480),
        locale: 'ar',
        settle: true,
      );
      final modeX = tester.getCenter(find.text('Mode')).dx;
      final pagesX = tester.getCenter(find.text('Pages')).dx;
      expect(modeX, greaterThan(pagesX));
      expect(tester.takeException(), isNull);
    },
  );

  test('Wave 69 production sources contain zero em dashes', () {
    const files = <String>[
      'lib/features/chat/markdown/markdown_fenced_special_bodies.dart',
      'lib/features/chat/markdown/markdown_code_card.dart',
      'lib/features/chat/markdown/markdown_table_card.dart',
      'lib/features/chat/markdown/syntax_specimen.dart',
    ];
    for (final rel in files) {
      final content = File(rel).readAsStringSync();
      expect(content.contains('\u2014'), isFalse, reason: '$rel has em dash');
    }
  });
}
