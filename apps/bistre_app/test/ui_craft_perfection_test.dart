import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_decorations.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/design/theme/lazy_font_gate.dart';
import 'package:bistre_app/features/chat/composer/composer_action_buttons.dart';
import 'package:bistre_app/features/chat/markdown/code_block_surface.dart';
import 'package:bistre_app/features/chat/markdown/code_wrap_scope.dart';
import 'package:bistre_app/features/chat/markdown/math_folio_view.dart';
import 'package:bistre_app/features/chat/markdown/render_code_block_surface.dart';
import 'package:bistre_app/features/chat/markdown/syntax_specimen.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

Widget _harness(Widget child, {required Size size, BistreThemeData? theme}) =>
    MediaQuery(
      data: MediaQueryData(size: size),
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: BistreTheme(
          data: theme ?? BistreThemeData.warmSepia,
          child: SingleChildScrollView(
            child: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(width: size.width, child: child),
            ),
          ),
        ),
      ),
    );

void main() {
  testWidgets(
    'desktop code block uses compact 1-digit LOC gutter and scales cleanly for 3 digits',
    (tester) async {
      await tester.runAsync(LazyFontGate.mono.ensureLoaded);
      const shortCode =
          'pub fn checkpoint_truncate(conn: &Connection) -> Result<i64> {\n'
          '    conn.query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |r| r.get(0))\n'
          '}';
      final overrides = CodeWrapOverrides();
      addTearDown(overrides.dispose);
      await tester.pumpWidget(
        _harness(
          CodeWrapScope(
            wrapByDefault: false,
            overrides: overrides,
            child: CodeBlockSurface(
              language: 'rust',
              code: shortCode,
              onCopyCode: (_) {},
            ),
          ),
          size: const Size(680, 400),
        ),
      );
      await tester.pump();

      final roShort = tester.renderObject<RenderCodeBlockSurface>(
        find.byType(CodeBlockRenderSurface),
      );
      final w1 = roShort.debugGutterWidth;
      expect(w1, greaterThan(14.0));
      expect(w1, lessThanOrEqualTo(28.0));
      expect(roShort.debugLastPaintedGutterBands, greaterThan(0));

      final longCode = List<String>.generate(
        105,
        (i) => 'let line_$i = $i;',
      ).join('\n');
      await tester.pumpWidget(
        _harness(
          CodeWrapScope(
            wrapByDefault: false,
            overrides: overrides,
            child: CodeBlockSurface(
              language: 'rust',
              code: longCode,
              onCopyCode: (_) {},
            ),
          ),
          size: const Size(680, 400),
        ),
      );
      await tester.pump();

      final roLong = tester.renderObject<RenderCodeBlockSurface>(
        find.byType(CodeBlockRenderSurface),
      );
      expect(roLong.debugGutterWidth, greaterThan(w1 + 8.0));
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'mobile wrapped code block renders visible LOC gutter aligned to wrapped logical lines',
    (tester) async {
      const wrappedRust =
          'pub fn checkpoint_truncate(conn: &Connection) -> Result<i64> {\n'
          '    conn.query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |r| r.get(0))\n'
          '}';
      final overrides = CodeWrapOverrides();
      addTearDown(overrides.dispose);
      await tester.pumpWidget(
        _harness(
          CodeWrapScope(
            wrapByDefault: true,
            overrides: overrides,
            child: CodeBlockSurface(
              language: 'rust',
              code: wrappedRust,
              onCopyCode: (_) {},
            ),
          ),
          size: const Size(260, 420),
        ),
      );
      await tester.pump();

      final ro = tester.renderObject<RenderCodeBlockSurface>(
        find.byType(CodeBlockRenderSurface),
      );
      expect(ro.debugGutterWidth, greaterThan(14.0));
      expect(ro.debugGutterWidth, lessThanOrEqualTo(28.0));
      expect(ro.debugLastPaintedGutterBands, greaterThan(0));

      final dys = ro.debugWrappedLineDysAt(0);
      expect(dys, isNotNull);
      expect(dys!.length, 3);
      expect(dys[0], 0.0);
      // Line 1 wraps across >= 2 visual lines, so line 2 starts below > 1 single line height.
      expect(dys[1], greaterThan(28.0));
      // Line 2 also wraps across >= 2 visual lines, so line 3 starts well below line 2.
      expect(dys[2] - dys[1], greaterThan(28.0));
    },
  );

  testWidgets(
    'BistreSearchField renders inside carved well with trailing controls behind divider',
    (tester) async {
      final ctrl = TextEditingController();
      final focus = FocusNode();
      addTearDown(() {
        ctrl.dispose();
        focus.dispose();
      });

      await tester.pumpWidget(
        _harness(
          BistreSearchField(
            controller: ctrl,
            focusNode: focus,
            placeholder: 'Search chats...',
            compact: true,
            showTrailingDivider: true,
            trailing: BistreIconButton(
              key: const Key('tucked_action'),
              icon: BistreUiIcon.sliders,
              size: 13,
              dimension: 24,
              semanticsLabel: 'Filter',
              onPressed: () {},
            ),
          ),
          size: const Size(300, 120),
        ),
      );
      await tester.pump();

      final wellFinder = find.byType(FolioCarvedWell);
      expect(wellFinder, findsOneWidget);
      expect(
        find.descendant(
          of: wellFinder,
          matching: find.byKey(const Key('tucked_action')),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(of: wellFinder, matching: find.byType(FolioDivider)),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'ComposerCircleAction danger Stop orb uses sculpted metallic bevel in standard themes only',
    (tester) async {
      await tester.pumpWidget(
        _harness(
          ComposerCircleAction(
            icon: BistreUiIcon.stop,
            danger: true,
            semanticsLabel: 'Stop',
            onPressed: () {},
          ),
          size: const Size(120, 120),
        ),
      );
      await tester.pump();

      final bevel = tester.widget<FolioMetallicBevelOverlay>(
        find.byType(FolioMetallicBevelOverlay),
      );
      expect(bevel.circular, isTrue);

      await tester.pumpWidget(
        _harness(
          ComposerCircleAction(
            icon: BistreUiIcon.stop,
            danger: true,
            semanticsLabel: 'Stop',
            onPressed: () {},
          ),
          size: const Size(120, 120),
          theme: BistreThemeData.resolve(isDark: false, highContrast: true),
        ),
      );
      await tester.pump();
      expect(find.byType(FolioMetallicBevelOverlay), findsNothing);
    },
  );

  test('folioScrollHeaderCastShadows stays flush at 0 and scales smoothly', () {
    expect(
      folioScrollHeaderCastShadows(BistreThemeData.warmSepia, 0.0),
      isEmpty,
    );
    final mid = folioScrollHeaderCastShadows(BistreThemeData.warmSepia, 0.5);
    final full = folioScrollHeaderCastShadows(BistreThemeData.warmSepia, 1.0);
    expect(mid, hasLength(1));
    expect(full, hasLength(1));
    expect(full.single.blurRadius, greaterThan(mid.single.blurRadius));
    expect(full.single.color.a, greaterThan(mid.single.color.a));
    expect(
      folioScrollHeaderCastShadows(
        BistreThemeData.resolve(isDark: false, highContrast: true),
        1.0,
      ),
      isEmpty,
    );
  });

  testWidgets(
    'Atelier 2.0 invariants: bookplate superellipse, colophon divider, vernier slider, fluted switch, and inset math bevel',
    (tester) async {
      await tester.runAsync(LazyFontGate.math.ensureLoaded);
      final l10n = BistreLocalizationController();
      addTearDown(l10n.dispose);
      const theme = BistreThemeData.warmSepia;
      var switchValue = false;
      var sliderValue = 0.5;

      await tester.pumpWidget(
        BistreLocalizations(
          controller: l10n,
          child: _harness(
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                folioFiligreeFrame(theme, child: const SizedBox(height: 60)),
                folioColophonDivider(theme),
                BistreSwitch(
                  value: switchValue,
                  semanticsLabel: 'Toggle',
                  onChanged: (v) => switchValue = v,
                ),
                BistreSlider(
                  value: sliderValue,
                  min: 0,
                  max: 1,
                  tickCount: 4,
                  semanticsLabel: 'Effort',
                  onChanged: (v) => sliderValue = v,
                ),
                MathFolioView(latex: r'E = mc^2', onCopyLatex: (_) {}),
              ],
            ),
            size: const Size(640, 600),
            theme: theme,
          ),
        ),
      );
      await tester.pump();

      expect(find.byType(ClipRSuperellipse), findsNothing);
      expect(find.byType(ClipRRect), findsAtLeastNWidgets(2));
      final plate = find.byKey(const Key('math_display_plate'));
      expect(plate, findsOneWidget);
      expect(
        find.descendant(of: plate, matching: find.byType(Folio3DBevelOverlay)),
        findsOneWidget,
      );
      final platePadding = tester.widget<Padding>(
        find.descendant(of: plate, matching: find.byType(Padding)).first,
      );
      expect(platePadding.padding, const EdgeInsets.all(1));

      await tester.tap(find.byType(BistreSwitch));
      await tester.pump(const Duration(milliseconds: 60));
      expect(switchValue, isTrue);
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'ToolDiffViewer and CodeLineNumberGutter use compact digit-measured LOC gutters without vertical padding gaps',
    (tester) async {
      await tester.runAsync(LazyFontGate.mono.ensureLoaded);
      final l10n = BistreLocalizationController();
      addTearDown(l10n.dispose);
      const shortDiff =
          '--- a/wal.rs\n+++ b/wal.rs\n-synchronous = FULL\n+synchronous = NORMAL';
      await tester.pumpWidget(
        BistreLocalizations(
          controller: l10n,
          child: _harness(
            const Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ToolDiffViewer(
                  diffText: shortDiff,
                  filePath: 'crates/bistre-storage/src/wal.rs',
                ),
                SizedBox(height: 12),
                Align(
                  alignment: Alignment.centerLeft,
                  child: CodeLineNumberGutter(lineCount: 1),
                ),
              ],
            ),
            size: const Size(520, 420),
          ),
        ),
      );
      await tester.pump();

      final shortGutterW = tester
          .getSize(
            find.byKey(const ValueKey<String>('tool_diff_line_gutter')).first,
          )
          .width;
      expect(shortGutterW, greaterThan(16.0));
      expect(shortGutterW, lessThanOrEqualTo(26.0));

      final specimenGutterW = tester
          .getSize(
            find.byKey(const ValueKey<String>('code_line_number_gutter')),
          )
          .width;
      expect(specimenGutterW, greaterThan(16.0));
      expect(specimenGutterW, lessThanOrEqualTo(26.0));

      const deepDiff =
          '--- a/wal.rs\n+++ b/wal.rs\n@@ -120,1 +120,1 @@\n-old\n+new';
      await tester.pumpWidget(
        BistreLocalizations(
          controller: l10n,
          child: _harness(
            const ToolDiffViewer(diffText: deepDiff, filePath: 'wal.rs'),
            size: const Size(520, 420),
          ),
        ),
      );
      await tester.pump();

      final deepGutterW = tester
          .getSize(
            find.byKey(const ValueKey<String>('tool_diff_line_gutter')).first,
          )
          .width;
      expect(deepGutterW, greaterThan(shortGutterW + 8.0));
    },
  );
}
