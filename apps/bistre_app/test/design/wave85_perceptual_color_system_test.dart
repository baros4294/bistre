import 'package:bistre_app/design/controls/bistre_color_picker.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/settings/appearance/appearance_theme_customizer.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

double _wcag(Color a, Color b) =>
    BistreContrast.contrastRatio(a.toARGB32(), b.toARGB32());

double _apca(Color text, Color bg) =>
    BistreContrast.apcaAbsLc(text.toARGB32(), bg.toARGB32());

void main() {
  test(
    'OKLCH round-trip, gamut-aware chroma clamping, and APCA Lc polarity',
    () {
      for (final argb in const <int>[
        0xFFF6F4F0,
        0xFF1C1814,
        0xFF57351C,
        0xFF794B0B,
        0xFF285E41,
        0xFF1A1816,
        0xFFE6E1DB,
        0xFFD6A675,
      ]) {
        final oklch = BistreOklch.fromArgb(argb);
        final back = oklch.toArgb();
        for (final shift in const <int>[16, 8, 0]) {
          expect(
            (((back >> shift) & 0xFF) - ((argb >> shift) & 0xFF)).abs(),
            lessThanOrEqualTo(1),
          );
        }
      }

      // Out-of-gamut high chroma clamps cleanly into valid sRGB without losing lightness/hue.
      const extreme = BistreOklch(0.65, 0.45, 65.0);
      final clamped = extreme.clampToSrgbGamut();
      expect(clamped.c, lessThan(extreme.c));
      expect((clamped.l - extreme.l).abs(), lessThan(1e-6));

      // APCA polarity: positive for dark-on-light, negative for light-on-dark.
      final bow = BistreContrast.apcaContrast(0xFF1C1814, 0xFFF6F4F0);
      final wob = BistreContrast.apcaContrast(0xFFE6E1DB, 0xFF1A1816);
      expect(bow, greaterThan(85.0));
      expect(wob, lessThan(-80.0));

      // ensureContrast jointly satisfies WCAG 2.2 and APCA |Lc| constraints.
      final solved = BistreContrast.ensureContrast(
        0xFF999085,
        const <int>[0xFFF6F4F0],
        towardArgb: 0xFF000000,
        minApcaLc: 60.0,
      );
      expect(
        BistreContrast.contrastRatio(solved, 0xFFF6F4F0),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        BistreContrast.apcaAbsLc(solved, 0xFFF6F4F0),
        greaterThanOrEqualTo(60.0),
      );
    },
  );

  test('Built-in presets enforce anti-halation dark ink, OKLCH chroma restraint, WCAG AA/AAA, and APCA Lc', () {
    for (final preset in BistreThemePreset.presets) {
      final t = preset.theme;
      final priOklch = BistreOklch.fromArgb(t.inkPrimary.toARGB32());
      final canvOklch = BistreOklch.fromArgb(t.bgCanvas.toARGB32());
      final surfOklch = BistreOklch.fromArgb(t.bgSurface.toARGB32());
      final elevOklch = BistreOklch.fromArgb(t.bgElevated.toARGB32());

      expect((surfOklch.l - canvOklch.l).abs(), greaterThanOrEqualTo(0.030));
      expect((elevOklch.l - surfOklch.l).abs(), greaterThanOrEqualTo(0.035));
      if (t.isDark) {
        expect(t.inkPrimary, isNot(const Color(0xFFFFFFFF)));
        expect(priOklch.l, inInclusiveRange(0.87, 0.915));
        expect(priOklch.c, lessThanOrEqualTo(0.015));
        expect(canvOklch.c, lessThanOrEqualTo(0.015));
        expect(surfOklch.c, lessThanOrEqualTo(0.015));
        expect(elevOklch.c, lessThanOrEqualTo(0.015));
      }

      expect(_wcag(t.inkPrimary, t.bgCanvas), greaterThanOrEqualTo(12.0));
      expect(_apca(t.inkPrimary, t.bgCanvas), greaterThanOrEqualTo(80.0));
      expect(_apca(t.inkSecondary, t.bgCanvas), greaterThanOrEqualTo(60.0));
      expect(_wcag(t.onAccentWax, t.accentWax), greaterThanOrEqualTo(7.0));
    }

    // High Contrast enforces AAA (>= 7.0:1) across all 4 built-in presets.
    for (final preset in BistreThemePreset.presets) {
      final hc = BistreThemeData.resolve(
        isDark: preset.theme.isDark,
        themeId: preset.id,
        highContrast: true,
      );
      expect(_wcag(hc.inkPrimary, hc.bgElevated), greaterThanOrEqualTo(7.0));
      expect(_wcag(hc.onAccentWax, hc.accentWax), greaterThanOrEqualTo(7.0));
      expect(_wcag(hc.borderControl, hc.bgSurface), greaterThanOrEqualTo(7.0));
    }
  });

  test('Critical-only red invariant: zero built-in primary accents or mineral presets use alarming red', () {
    for (final preset in BistreThemePreset.presets) {
      final waxOklch = BistreOklch.fromArgb(preset.theme.accentWax.toARGB32());
      final brassOklch = BistreOklch.fromArgb(
        preset.theme.accentBrass.toARGB32(),
      );
      expect(waxOklch.isAggressiveRed, isFalse, reason: preset.id);
      expect(brassOklch.isAggressiveRed, isFalse, reason: preset.id);
    }

    expect(BistreAccentOption.presets.length, greaterThanOrEqualTo(7));
    for (final opt in BistreAccentOption.presets) {
      for (final c in <Color>[
        opt.dayPrimary,
        opt.dayBrass,
        opt.nightPrimary,
        opt.nightBrass,
      ]) {
        expect(
          BistreOklch.fromArgb(c.toARGB32()).isAggressiveRed,
          isFalse,
          reason:
              '${opt.id} must remain calm archival pigment, never alarm red',
        );
      }
    }
  });

  testWidgets(
    'Custom Color Studio renders dual WCAG + APCA Lc readouts with zero overflow at 320dp, 200%, ar RTL, and vi',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(ctrl.dispose);
      await ctrl.lifecycleController.bootstrap('memory');

      for (final (size, scale, locale, themeId)
          in <(Size, double, String, String)>[
            (const Size(820, 720), 1.0, 'en', 'day'),
            (const Size(320, 680), 1.0, 'en', 'night'),
            (const Size(360, 780), 2.0, 'en', 'pure_black'),
            (const Size(360, 780), 1.5, 'ar', 'deep_sepia'),
            (const Size(360, 780), 1.5, 'vi', 'day'),
          ]) {
        final theme = BistreThemeData.resolve(
          isDark: themeId == 'night' || themeId == 'pure_black',
          themeId: themeId,
        );
        await pumpFresh(
          tester,
          SingleChildScrollView(
            child: AppearanceThemeCustomizer(controller: ctrl),
          ),
          theme: theme,
          size: size,
          textScale: scale,
          locale: locale,
          settle: true,
        );
        expect(find.byType(BistreColorContrastLedger), findsWidgets);
        expect(find.textContaining('Lc '), findsWidgets);
        expect(find.textContaining(':1'), findsWidgets);
        expect(tester.takeException(), isNull);
      }

      // Verify primary CTA uses calm Bistre accentWax (non-red) while destructive uses statusErr.
      await pumpFresh(
        tester,
        Row(
          children: [
            EngravedButton(label: 'Save', primary: true, onPressed: () {}),
            EngravedButton(
              label: 'Delete',
              destructive: true,
              onPressed: () {},
            ),
          ],
        ),
        size: const Size(360, 120),
        settle: true,
      );
      expect(find.byType(EngravedButton), findsNWidgets(2));
      expect(
        BistreOklch.fromArgb(BistreThemeData.warmSepia.accentWax.toARGB32())
            .isAggressiveRed,
        isFalse,
      );
      expect(
        BistreOklch.fromArgb(BistreThemeData.warmSepia.statusErr.toARGB32())
            .isAggressiveRed,
        isTrue,
      );
      expect(find.byType(BistreColorPicker), findsNothing);
      await tester.pumpAndSettle();
    },
  );
}
