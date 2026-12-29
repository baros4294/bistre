import 'dart:io';
import 'dart:math' as math;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_action_row.dart';
import 'package:bistre_app/design/controls/bistre_scrollbar.dart';
import 'package:bistre_app/design/controls/bistre_segmented_control.dart';
import 'package:bistre_app/design/controls/press_feedback.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/motion/disclosure_reveal.dart';
import 'package:bistre_app/design/motion/sidebar_drawer_host.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_decorations.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/design_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

void main() {
  group('Theme palettes, WCAG contrast, and localization helpers', () {
    test(
      '#8A8A8A custom canvas resolves light mode via WCAG luminance midpoint',
      () {
        final theme = BistreThemeData.resolve(
          isDark: true,
          customTheme: const BistreCustomThemeOverrides(bgCanvas: '#8A8A8A'),
        );
        expect(theme.isDark, isFalse);
        expect(
          BistreContrast.relativeLuminance(theme.bgCanvas.toARGB32()),
          greaterThanOrEqualTo(0.179),
        );
      },
    );

    test('all 9 precomputed presets satisfy WCAG 2.1 AA >= 4.5:1 on all 4 surfaces', () {
      for (final preset in BistreThemePreset.presets) {
        final t = BistreThemeData.resolve(
          isDark: preset.theme.isDark,
          themeId: preset.id,
          accentPreset: 'preset',
        );
        for (final s in themeFourSurfaces(t)) {
          for (final ink in themeWcagInks(t)) {
            expect(
              contrastOf(ink, s),
              greaterThanOrEqualTo(4.5),
              reason: '${preset.id} WCAG 2.1 AA',
            );
          }
        }
        expect(
          contrastOf(t.onAccentWax, t.accentWax),
          greaterThanOrEqualTo(4.5),
        );
      }
    });

    test('all 4 presets and custom hex accents pass WCAG 2.2 focus halo, switch thumb, menu border, and pressed fill contrast', () {
      var minHalo = 21.0;
      var minOffThumb = 21.0;
      var minMenu = 21.0;
      var minPressed = 21.0;
      var allOpaque = true;
      void checkFill(BistreThemeData t) {
        final pressed = opaqueStateFill(t.accentWax, onFill: t.onAccentWax);
        final hovered = opaqueStateFill(
          t.accentWax,
          onFill: t.onAccentWax,
          amount: 0.07,
        );
        if (pressed.a != 1.0 || hovered.a != 1.0 || pressed == t.accentWax) {
          allOpaque = false;
        }
        minPressed = math.min(
          minPressed,
          math.min(
            contrastOf(t.onAccentWax, pressed),
            contrastOf(t.onAccentWax, hovered),
          ),
        );
      }

      for (final preset in BistreThemePreset.presets) {
        final t = BistreThemeData.resolve(
          isDark: preset.theme.isDark,
          themeId: preset.id,
          accentPreset: 'preset',
        );
        final halo = dualFocusHaloColor(t);
        final shadows = dualFocusRingShadows(t);
        expect(shadows.length, 2, reason: preset.id);
        minHalo = math.min(
          minHalo,
          math.min(
            contrastOf(halo, t.accentWax),
            contrastOf(halo, t.accentBrass),
          ),
        );
        minOffThumb = math.min(
          minOffThumb,
          contrastOf(t.inkMuted, t.bgSurface),
        );
        minMenu = math.min(minMenu, contrastOf(t.accentBrass, t.bgElevated));
        checkFill(t);
      }
      for (final isDark in const [false, true]) {
        for (final hex in const ['#3B82F6', '#D97706', '#EC4899', '#10B981']) {
          checkFill(
            BistreThemeData.resolve(
              isDark: isDark,
              accentPreset: 'custom',
              customAccentHex: hex,
            ),
          );
        }
      }
      expect(allOpaque, isTrue);
      expect(minHalo, greaterThanOrEqualTo(3.0));
      expect(minOffThumb, greaterThanOrEqualTo(3.0));
      expect(minMenu, greaterThanOrEqualTo(3.0));
      expect(minPressed, greaterThanOrEqualTo(4.5));
    });

    test('Warm Sepia, Warm Dark, accent presets, and custom hex accents satisfy WCAG AA/AAA', () {
      for (final isDark in const [false, true]) {
        for (final preset in BistreAccentOption.presets) {
          final t = BistreThemeData.resolve(
            isDark: isDark,
            accentPreset: preset.id,
          );
          expect(
            contrastOf(t.onAccentWax, t.accentWax),
            greaterThanOrEqualTo(4.5),
          );
          for (final bg in [t.bgCanvas, t.bgSurface, t.bgElevated]) {
            for (final (ink, minRatio) in themeAaAaaSpecs(t)) {
              expect(contrastOf(ink, bg), greaterThanOrEqualTo(minRatio));
            }
          }
        }
      }
      for (final hex in const ['#3B82F6', '#D97706', '#EC4899', '#10B981']) {
        final t = BistreThemeData.resolve(
          isDark: false,
          accentPreset: 'custom',
          customAccentHex: hex,
        );
        expect(contrastOf(t.accentWax, t.bgCanvas), greaterThanOrEqualTo(4.5));
        expect(
          contrastOf(t.accentBrass, t.bgCanvas),
          greaterThanOrEqualTo(4.5),
        );
        expect(t.accentBrass, isNot(t.accentWax));
      }
    });

    test('curated 4 presets and unknown preset fallback', () {
      const defaults = EngineSettings();
      expect((defaults.accentPreset, defaults.theme), ('brass', 'system'));
      expect(
        BistreThemePreset.presets.map((p) => p.id).toList(),
        const <String>['day', 'sepia', 'night', 'pure_black'],
      );
      for (final (raw, expected, dark) in const [
        ('day', 'day', false),
        ('sepia', 'sepia', false),
        ('night', 'night', true),
        ('pure_black', 'pure_black', true),
        ('unknown_theme', 'day', false),
      ]) {
        expect(BistreThemePreset.migratePresetId(raw), expected);
        expect(BistreThemePreset.isDarkFor(raw, systemIsDark: !dark), dark);
      }
      expect(const EngineSettings().theme, 'system');
      final light = BistreThemeData.resolve(isDark: false);
      final dark = BistreThemeData.resolve(isDark: true);
      expect(light.accentWax, isNot(const Color(0xFFA83625)));
      expect(dark.accentWax, isNot(const Color(0xFFE06350)));
      expect(
        contrastOf(light.accentWax, light.bgCanvas),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        contrastOf(dark.accentWax, dark.bgCanvas),
        greaterThanOrEqualTo(4.5),
      );

      final nightTheme = BistreThemeData.resolve(
        isDark: false,
        themeId: 'night',
      );
      expect(
        (nightTheme.isDark, nightTheme.codeCardSurface.toARGB32()),
        (true, 0xFF161514),
      );
    });

    test('highContrast, custom overrides, syntax palettes, and equality', () {
      final hc = BistreThemeData.resolve(isDark: true, highContrast: true);
      expect(hc.reducedEffects, isTrue);
      expect(hc.borderHairline.a, greaterThanOrEqualTo(0.65));
      expect(contrastOf(hc.inkMuted, hc.bgElevated), greaterThanOrEqualTo(7.0));

      const overrides = BistreCustomThemeOverrides(
        bgCanvas: '#101418',
        bgSurface: '#181E24',
        inkPrimary: '#F0F4F8',
        accentWax: '#3B82F6',
        autoContrast: false,
      );
      final custom = BistreThemeData.resolve(
        isDark: false,
        customTheme: overrides,
      );
      expect(
        (
          custom.isDark,
          BistreHsv.colorToHex(custom.bgCanvas),
          BistreHsv.colorToHex(custom.bgSurface),
          BistreHsv.colorToHex(custom.accentWax),
        ),
        (true, '#101418', '#181E24', '#3B82F6'),
      );
      expect(
        BistreCustomThemeOverrides.fromWireMap(overrides.toWireMap()),
        overrides,
      );

      final eqA = BistreThemeData.resolve(
        isDark: false,
        themeId: 'warm_sepia',
        syntaxThemeId: 'warm_sepia',
      );
      final eqB = BistreThemeData.resolve(
        isDark: false,
        themeId: 'warm_sepia',
        syntaxThemeId: 'github_dark',
      );
      expect(eqA == eqB, isFalse);

      const ids = [
        'sepia_warm',
        'github_light',
        'espresso_amber',
        'slate_dark',
      ];
      final bgCount = ids
          .map((id) => BistreSyntaxPalette.forId(id, isDark: false).background)
          .toSet()
          .length;
      final kwCount = ids
          .map((id) => BistreSyntaxPalette.forId(id, isDark: false).keyword)
          .toSet()
          .length;
      expect((bgCount, kwCount), (4, 4));
    });

    test('ICU plurals, bidi meta joins, and user icon asset work', () {
      final l10n = loadShellCatalogs();
      expect(
        (
          l10n.t(L10nKey.shellSearchResults, const {'count': 0}),
          l10n.t(L10nKey.shellSearchResults, const {'count': 1}),
          l10n.joinMeta(const ['Inter', '', '15px']),
        ),
        (
          'No matching messages',
          '1 matching message',
          '\u2068Inter\u2069 · \u206815px\u2069',
        ),
      );
      l10n.setLocale('ar');
      expect(
        l10n.t(L10nKey.shellSearchResults, const {'count': 2}),
        'رسالتان مطابقتان',
      );

      expect(File(BistreUiIcon.user.assetPath).existsSync(), isTrue);
    });

    testWidgets(
      'syntax palettes, highContrast override, custom statuses, and destructive border contrast',
      (tester) async {
        const syntaxIds = <String>[
          'sepia_warm',
          'github_light',
          'espresso_amber',
          'slate_dark',
        ];
        var worstSyntax = 21.0;
        for (final preset in BistreThemePreset.presets) {
          final t = BistreThemeData.resolve(
            isDark: preset.theme.isDark,
            themeId: preset.id,
          );
          for (final id in syntaxIds) {
            final pal = BistreSyntaxPalette.forId(
              id,
              isDark: t.isDark,
            ).resolvedOn(t.codeCardSurface);
            for (final tok in <Color>[
              pal.base,
              pal.comment,
              pal.string,
              pal.keyword,
              pal.typeOrNumber,
            ]) {
              final r = contrastOf(tok, pal.background);
              if (r < worstSyntax) worstSyntax = r;
            }
          }
        }
        expect(worstSyntax, greaterThanOrEqualTo(4.5));

        final hcOverride = BistreThemeData.resolve(
          isDark: false,
          highContrast: true,
          customTheme: const BistreCustomThemeOverrides(
            bgCanvas: '#F0EDE6',
            inkPrimary: '#777777',
            inkMuted: '#BBBBBB',
            autoContrast: false,
          ),
        );
        expect(
          contrastOf(hcOverride.inkPrimary, hcOverride.bgCanvas),
          greaterThanOrEqualTo(7.0),
        );
        expect(
          contrastOf(hcOverride.inkMuted, hcOverride.bgElevated),
          greaterThanOrEqualTo(7.0),
        );

        final customStatus = BistreThemeData.resolve(
          isDark: false,
          customTheme: const BistreCustomThemeOverrides(
            statusOk: '#15803D',
            statusWarn: '#B45309',
            statusErr: '#B91C1C',
            autoContrast: false,
          ),
        );
        expect(
          (
            BistreHsv.colorToHex(customStatus.statusOk),
            BistreHsv.colorToHex(customStatus.statusWarn),
            BistreHsv.colorToHex(customStatus.statusErr),
          ),
          ('#15803D', '#B45309', '#B91C1C'),
        );

        const theme = BistreThemeData.warmSepia;
        await pumpThemed(
          tester,
          Center(
            child: EngravedButton(
              label: 'Delete',
              destructive: true,
              onPressed: () {},
            ),
          ),
          withOverlay: false,
        );
        final dec =
            tester
                    .widget<DecoratedBox>(
                      find
                          .descendant(
                            of: find.byType(EaseDecoration),
                            matching: find.byType(DecoratedBox),
                          )
                          .first,
                    )
                    .decoration
                as BoxDecoration;
        final borderColor = (dec.border! as Border).top.color;
        expect(borderColor, theme.statusErr);
        expect(
          contrastOf(borderColor, theme.bgElevated),
          greaterThanOrEqualTo(4.5),
        );
      },
    );
  });

  group('Icons, color picker, and icon scaling', () {
    testWidgets('EngravedIcon clears cache and icons cap at 1.5x', (
      tester,
    ) async {
      EngravedIcon.clearPictureCache();
      await pumpOverlayEngravedIcon(
        tester,
        BistreUiIcon.send,
        BistreThemeData.warmSepia.inkPrimary,
      );
      await pumpOverlayEngravedIcon(
        tester,
        BistreUiIcon.stop,
        BistreThemeData.warmSepia.statusErr,
      );
      expect(
        tester.widget<EngravedIcon>(find.byType(EngravedIcon)).assetPath,
        BistreUiIcon.stop.assetPath,
      );
      expect(tester.takeException(), isNull);

      final scale = await readWithMediaQuery(
        tester,
        const MediaQueryData(textScaler: TextScaler.linear(3)),
        iconScaleOf,
      );
      expect(scale, kMaxIconScale);
    });

    testWidgets(
      'BistreColorPicker updates hex via pointer drag and keyboard arrows',
      (tester) async {
        final emitted = <String>[];
        final l10n = await pumpColorPicker(tester, emitted.add);
        final svPad = find.bySemanticsLabel(
          l10n.t(L10nKey.settingsAppearanceColorSv),
        );
        await tester.tapAt(tester.getTopRight(svPad) - const Offset(10, -10));
        await tester.pump();
        expect(emitted, isNotEmpty);

        final countBefore = emitted.length;
        final hueBar = find.bySemanticsLabel(
          l10n.t(L10nKey.settingsAppearanceColorHue),
        );
        final focus = tester.widget<FocusableActionDetector>(
          find
              .descendant(
                of: hueBar,
                matching: find.byType(FocusableActionDetector),
              )
              .first,
        );
        expect(focus.shortcuts, isNotEmpty);
        await tester.tapAt(tester.getCenter(hueBar));
        await tester.pump();
        expect(emitted.length, greaterThan(countBefore));
        expect(tester.takeException(), isNull);
      },
    );
  });

  group(
    'Motion rules, press springs, disclosures, and smooth wheel scroll',
    () {
      testWidgets(
        'BistreMotion.overlayDuration, RTL FolioFadeSlide, and FolioStreamingCursor honor reduceMotion',
        (tester) async {
          final (defDur, ovDur) = await readWithMediaQuery(
            tester,
            const MediaQueryData(),
            (c) => (
              BistreMotion.overlayDuration(c),
              BistreMotion.overlayDuration(c, reduceMotionOverride: true),
            ),
          );
          final redDur = await readWithMediaQuery(
            tester,
            const MediaQueryData(reduceMotion: true),
            BistreMotion.overlayDuration,
          );
          final disDur = await readWithMediaQuery(
            tester,
            const MediaQueryData(disableAnimations: true),
            BistreMotion.overlayDuration,
          );
          expect(
            (defDur, ovDur, redDur, disDur),
            (
              BistreMotion.arriving,
              Duration.zero,
              Duration.zero,
              Duration.zero,
            ),
          );

          expect(
            await measureFadeSlideDeltaX(tester, TextDirection.ltr),
            greaterThan(0),
          );
          expect(
            await measureFadeSlideDeltaX(tester, TextDirection.rtl),
            lessThan(0),
          );

          await tester.pumpWidget(motionHost(const FolioStreamingCursor()));
          await tester.pump(const Duration(milliseconds: 100));
          expect(tester.binding.hasScheduledFrame, isTrue);
          await tester.pumpWidget(
            motionHost(const FolioStreamingCursor(reduceMotionOverride: true)),
          );
          await tester.pump(const Duration(milliseconds: 100));
          expect(tester.binding.hasScheduledFrame, isFalse);
        },
      );

      testWidgets(
        'buttons spring on press and disclosures grow on a spring, snapping under reduced motion',
        (tester) async {
          await tester.pumpWidget(
            motionHost(
              Center(
                child: EngravedButton(label: 'Send', onPressed: () {}),
              ),
            ),
          );
          final g1 = await tester.startGesture(
            tester.getCenter(find.byType(EngravedButton)),
          );
          await tester.pumpAndSettle();
          expect(pressFeedbackScale(tester), closeTo(0.96, 0.001));
          await g1.up();
          await tester.pumpAndSettle();
          expect(pressFeedbackScale(tester), closeTo(1.0, 0.001));

          await tester.pumpWidget(
            motionHost(
              Center(
                child: EngravedButton(label: 'Send', onPressed: () {}),
              ),
              disableAnimations: true,
            ),
          );
          final g2 = await tester.startGesture(
            tester.getCenter(find.byType(EngravedButton)),
          );
          await tester.pump();
          expect(pressFeedbackScale(tester), 1.0);
          await g2.up();

          double height() =>
              tester.getSize(find.byType(DisclosureReveal)).height;
          await pumpDisclosureReveal(tester, open: false, reduce: false);
          expect(find.byKey(const Key('body')), findsNothing);
          await pumpDisclosureReveal(tester, open: true, reduce: false);
          await tester.pump(const Duration(milliseconds: 40));
          expect(height(), greaterThan(0));
          expect(height(), lessThan(200));
          await tester.pumpAndSettle();
          expect(height(), 200);
          await pumpDisclosureReveal(tester, open: false, reduce: true);
          await tester.pump();
          expect(find.byKey(const Key('body')), findsNothing);
        },
      );

      testWidgets(
        'BistreScrollBehavior smooths discrete desktop wheel notches with critically damped spring and snaps in 0 ms under reduced motion',
        (tester) async {
          final sc = ScrollController();
          addTearDown(sc.dispose);
          var scrollEnds = 0;
          final mouse = TestPointer(1, PointerDeviceKind.mouse);
          final trackpad = TestPointer(2, PointerDeviceKind.trackpad);

          await pumpSmoothScrollList(
            tester,
            controller: sc,
            reduceMotion: false,
            onScrollEnd: () => scrollEnds++,
          );
          expect(sc.offset, 0.0);
          await sendWheelScroll(tester, mouse, 120);
          await tester.pump();
          expect(sc.offset, greaterThan(0.0));
          expect(sc.offset, lessThan(120.0));
          await tester.pumpAndSettle();
          expect(sc.offset, closeTo(120, 1.0));
          expect(scrollEnds, 1);

          // Consecutive notches accumulate smoothly without overshoot.
          await sendWheelScroll(tester, mouse, 120);
          await sendWheelScroll(tester, mouse, 120);
          await tester.pumpAndSettle();
          expect(sc.offset, closeTo(360, 1.0));

          // Small delta and trackpad events stay 1:1 without lag.
          await sendWheelScroll(tester, mouse, 8);
          await tester.pump();
          expect(sc.offset, closeTo(368, 1.0));
          await sendWheelScroll(tester, trackpad, 40);
          await tester.pump();
          expect(sc.offset, closeTo(408, 1.0));

          // Reduced motion scrolls immediately in 0 ms.
          await pumpSmoothScrollList(
            tester,
            controller: sc,
            reduceMotion: true,
            onScrollEnd: () => scrollEnds++,
          );
          await sendWheelScroll(tester, mouse, 120);
          await tester.pump();
          expect(sc.offset, closeTo(528, 1.0));
        },
      );

      testWidgets(
        'BistreScrollBehavior advances smoothly on every 16 ms VSYNC frame during rapid wheel bursts without lifecycle thrashing',
        (tester) async {
          final sc = ScrollController();
          addTearDown(sc.dispose);
          var scrollStarts = 0;
          var scrollEnds = 0;
          final mouse = TestPointer(1, PointerDeviceKind.mouse);

          Future<void> pumpList({required bool reduceMotion}) =>
              tester.pumpWidget(
                motionHost(
                  ScrollConfiguration(
                    behavior: const BistreScrollBehavior(),
                    child: NotificationListener<ScrollNotification>(
                      onNotification: (n) {
                        if (n is ScrollStartNotification) scrollStarts++;
                        if (n is ScrollEndNotification) scrollEnds++;
                        return false;
                      },
                      child: ListView.builder(
                        controller: sc,
                        itemCount: 200,
                        itemExtent: 40,
                        itemBuilder: (_, i) => Text('r$i'),
                      ),
                    ),
                  ),
                  size: const Size(600, 400),
                  disableAnimations: reduceMotion,
                ),
              );

          await pumpList(reduceMotion: false);
          var prevOffset = sc.offset;
          var movingFrames = 0;
          var maxObserved = 0.0;
          for (var i = 0; i < 6; i++) {
            await sendWheelScroll(tester, mouse, 120);
            await tester.pump(const Duration(milliseconds: 16));
            if (sc.offset > prevOffset) movingFrames++;
            if (sc.offset > maxObserved) maxObserved = sc.offset;
            prevOffset = sc.offset;
          }
          expect(movingFrames, 6);
          await tester.pumpAndSettle();
          expect(sc.offset, closeTo(720.0, 1.0));
          expect(maxObserved, lessThanOrEqualTo(720.5));
          expect(scrollStarts, 1);
          expect(scrollEnds, 1);

          // Mid-flight direction reversal pivots cleanly from current pixels.
          await sendWheelScroll(tester, mouse, 360);
          await tester.pump(const Duration(milliseconds: 32));
          final pivotOffset = sc.offset;
          await sendWheelScroll(tester, mouse, -120);
          await tester.pumpAndSettle();
          expect(sc.offset, closeTo(pivotOffset - 120.0, 2.0));

          // Programmatic jumpTo cancels active wheel smoothing without contention.
          await sendWheelScroll(tester, mouse, 240);
          await tester.pump(const Duration(milliseconds: 16));
          sc.jumpTo(50.0);
          await tester.pumpAndSettle();
          expect(sc.offset, closeTo(50.0, 0.5));

          // Live disableAnimations toggle mid-flight snaps to target in 0 ms.
          await sendWheelScroll(tester, mouse, 200);
          await tester.pump(const Duration(milliseconds: 16));
          expect(sc.offset, lessThan(250.0));
          await pumpList(reduceMotion: true);
          expect(sc.offset, closeTo(250.0, 1.0));
        },
      );

      testWidgets(
        'precision touchpad pan-zoom cancels active wheel glide and exact-offset reversal stays smooth under jittered VSYNC',
        (tester) async {
          final sc = ScrollController();
          addTearDown(sc.dispose);
          final mouse = TestPointer(1, PointerDeviceKind.mouse);
          final trackpad = TestPointer(2, PointerDeviceKind.trackpad);

          await pumpSmoothScrollList(
            tester,
            controller: sc,
            reduceMotion: false,
            onScrollEnd: () {},
          );
          final center = tester.getCenter(find.byType(ListView));

          // Start a smooth mouse wheel glide, then place fingers on precision touchpad.
          await sendWheelScroll(tester, mouse, 360);
          await tester.pump(const Duration(milliseconds: 16));
          final offsetAtTouch = sc.offset;
          expect(offsetAtTouch, greaterThan(0.0));
          expect(offsetAtTouch, lessThan(360.0));

          await tester.sendEventToBinding(trackpad.panZoomStart(center));
          await tester.pump(const Duration(milliseconds: 16));
          // Wheel glide was cancelled immediately on pan-zoom start.
          expect(sc.offset, closeTo(offsetAtTouch, 0.5));

          await tester.sendEventToBinding(
            trackpad.panZoomUpdate(center, pan: const Offset(0, -60)),
          );
          await tester.pump(const Duration(milliseconds: 16));
          await tester.sendEventToBinding(trackpad.panZoomEnd());
          await tester.pumpAndSettle();
          expect(sc.offset, greaterThan(offsetAtTouch));
          expect(sc.offset, lessThan(360.0));

          // Exact-offset mid-flight reversal (delta == -(target - pixels)) must stay
          // smooth (not drop to raw Scrollable jump) under jittered VSYNC frame pacing.
          sc.jumpTo(400.0);
          await tester.pump();
          await sendWheelScroll(tester, mouse, 200);
          await tester.pump(const Duration(milliseconds: 16));
          final mid = sc.offset;
          final exactReverse = -(600.0 - mid);
          await sendWheelScroll(tester, mouse, exactReverse);
          await tester.pump(const Duration(milliseconds: 16));
          expect(sc.offset, lessThan(mid));
          expect(sc.offset, greaterThan(mid + exactReverse + 1.0));

          // Jittered VSYNC intervals (33 ms, 16 ms, 40 ms) settle smoothly without overshoot.
          final expectedTarget = mid + exactReverse;
          var minObserved = sc.offset;
          for (final ms in const <int>[33, 16, 40, 16, 16]) {
            await tester.pump(Duration(milliseconds: ms));
            if (sc.offset < minObserved) minObserved = sc.offset;
          }
          await tester.pumpAndSettle();
          expect(minObserved, greaterThanOrEqualTo(expectedTarget - 0.5));
          expect(sc.offset, closeTo(expectedTarget, 1.0));
          expect(tester.binding.hasScheduledFrame, isFalse);
        },
      );

      testWidgets(
        'critically damped spring has zero overshoot, C1 interruption, pixel snapping, and live disableAnimations switch',
        (tester) async {
          final openSim = CriticallyDampedSpringSimulation(
            stiffness: 420.0,
            start: 0.0,
            end: 1.0,
            velocity: 0.0,
          );
          var maxVal = 0.0;
          var minVal = 1.0;
          for (var ms = 0; ms <= 1000; ms += 5) {
            final v = openSim.x(ms / 1000.0);
            if (v > maxVal) maxVal = v;
            if (v < minVal) minVal = v;
          }
          expect(maxVal, lessThanOrEqualTo(1.0001));
          expect(minVal, greaterThanOrEqualTo(-0.0001));
          expect(openSim.isDone(1.0), isTrue);

          final midX = openSim.x(0.06);
          final midV = openSim.dx(0.06);
          final reverseSim = CriticallyDampedSpringSimulation(
            stiffness: 420.0,
            start: midX,
            end: 0.0,
            velocity: midV,
          );
          expect(reverseSim.x(0.0), closeTo(midX, 1e-6));
          expect(reverseSim.dx(0.0), closeTo(midV, 1e-6));
          expect(reverseSim.x(1.0), closeTo(0.0, 1e-3));
          expect(snapLogicalToPhysicalPixel(10.3, 2.0), 10.5);

          double height() =>
              tester.getSize(find.byType(DisclosureReveal)).height;
          await pumpDisclosureReveal(tester, open: false, reduce: false);
          await pumpDisclosureReveal(tester, open: true, reduce: false);
          await tester.pump(const Duration(milliseconds: 40));
          expect(height(), greaterThan(0.0));
          expect(height(), lessThan(200.0));
          // Flipping MediaQuery.disableAnimations live mid-flight snaps immediately.
          await pumpDisclosureReveal(tester, open: true, reduce: true);
          await tester.pump();
          expect(height(), 200.0);
        },
      );

      testWidgets(
        'DisclosureReveal omits RepaintBoundary when settled open and restores it while animating',
        (tester) async {
          Finder revealBoundary() => find.descendant(
            of: find.byType(DisclosureReveal),
            matching: find.byType(RepaintBoundary),
          );

          await pumpDisclosureReveal(tester, open: true, reduce: false);
          expect(revealBoundary(), findsNothing);

          await pumpDisclosureReveal(tester, open: false, reduce: false);
          await tester.pump(const Duration(milliseconds: 16));
          expect(revealBoundary(), findsOneWidget);

          await pumpDisclosureReveal(tester, open: true, reduce: false);
          await tester.pump(const Duration(milliseconds: 16));
          expect(revealBoundary(), findsOneWidget);

          await tester.pumpAndSettle();
          expect(revealBoundary(), findsNothing);

          // Lazy childBuilder path follows the same RepaintBoundary lifecycle.
          Widget buildLazy(bool open) => Directionality(
            textDirection: TextDirection.ltr,
            child: MediaQuery(
              data: const MediaQueryData(size: Size(400, 600)),
              child: DisclosureReveal(
                open: open,
                childBuilder: (_) => const SizedBox(height: 120),
              ),
            ),
          );
          await tester.pumpWidget(buildLazy(true));
          expect(revealBoundary(), findsNothing);
          await tester.pumpWidget(buildLazy(false));
          await tester.pump(const Duration(milliseconds: 16));
          expect(revealBoundary(), findsOneWidget);
        },
      );

      testWidgets(
        'BistreThemeData.reducedEffects snaps BistreMotion durations and widgets with zero active tickers',
        (tester) async {
          final hcTheme = BistreThemeData.resolve(
            isDark: false,
            highContrast: true,
          );
          late BuildContext captured;
          await tester.pumpWidget(
            Directionality(
              textDirection: TextDirection.ltr,
              child: MediaQuery(
                data: const MediaQueryData(size: Size(600, 600)),
                child: BistreTheme(
                  data: hcTheme,
                  child: Builder(
                    builder: (ctx) {
                      captured = ctx;
                      return Stack(
                        children: [
                          const DisclosureReveal(
                            open: true,
                            child: SizedBox(height: 80),
                          ),
                          FolioModalBackdrop(
                            onDismiss: () {},
                            child: const SizedBox(width: 120, height: 80),
                          ),
                        ],
                      );
                    },
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          expect(BistreMotion.shouldReduceMotion(captured), isTrue);
          expect(
            (
              BistreMotion.microDuration(captured),
              BistreMotion.overlayDuration(captured),
              BistreMotion.travellingDuration(captured),
              BistreMotion.panelDuration(captured),
            ),
            (Duration.zero, Duration.zero, Duration.zero, Duration.zero),
          );
          expect(tester.binding.hasScheduledFrame, isFalse);
        },
      );

      testWidgets(
        'BistreSegmentedControl glides pill across intermediate VSYNC ticks and snaps under reducedEffects',
        (tester) async {
          const opts = [
            BistreSegmentedOption(value: 'a', label: 'Alpha'),
            BistreSegmentedOption(value: 'b', label: 'Beta'),
            BistreSegmentedOption(value: 'c', label: 'Gamma'),
          ];
          Widget host(String value, {required BistreThemeData theme}) =>
              Directionality(
                textDirection: TextDirection.ltr,
                child: MediaQuery(
                  data: const MediaQueryData(size: Size(600, 400)),
                  child: BistreTheme(
                    data: theme,
                    child: Center(
                      child: SizedBox(
                        width: 360,
                        child: BistreSegmentedControl<String>(
                          selected: value,
                          options: opts,
                          onSelected: (_) {},
                        ),
                      ),
                    ),
                  ),
                ),
              );

          await tester.pumpWidget(host('a', theme: BistreThemeData.warmSepia));
          await tester.pumpAndSettle();

          await tester.pumpWidget(host('c', theme: BistreThemeData.warmSepia));
          await tester.pump(const Duration(milliseconds: 24));
          final glideTransforms = find.descendant(
            of: find.byType(BistreSegmentedControl<String>),
            matching: find.byType(Transform),
          );
          expect(glideTransforms, findsWidgets);
          final dxMid = tester
              .widget<Transform>(glideTransforms.first)
              .transform
              .getTranslation()
              .x;
          expect(dxMid, greaterThan(0.0));
          expect(dxMid, lessThan(240.0));

          await tester.pumpAndSettle();
          expect(tester.binding.hasScheduledFrame, isFalse);

          final hc = BistreThemeData.resolve(isDark: false, highContrast: true);
          await tester.pumpWidget(host('c', theme: hc));
          await tester.pump();
          await tester.pumpWidget(host('a', theme: hc));
          await tester.pump();
          expect(tester.binding.hasScheduledFrame, isFalse);
        },
      );

      testWidgets(
        'RestAccessibleActions, FolioModalBackdrop, and FolioOverlayFade animate across VSYNC ticks and dispose cleanly',
        (tester) async {
          Widget actionHost(bool visible, {required BistreThemeData theme}) =>
              Directionality(
                textDirection: TextDirection.ltr,
                child: MediaQuery(
                  data: const MediaQueryData(size: Size(600, 400)),
                  child: BistreTheme(
                    data: theme,
                    child: Center(
                      child: RestAccessibleActions(
                        visible: visible,
                        collapseWhenHidden: false,
                        child: const SizedBox(width: 80, height: 24),
                      ),
                    ),
                  ),
                ),
              );

          await tester.pumpWidget(
            actionHost(false, theme: BistreThemeData.warmSepia),
          );
          await tester.pumpWidget(
            actionHost(true, theme: BistreThemeData.warmSepia),
          );
          await tester.pump(const Duration(milliseconds: 40));
          final fade = tester.widget<FadeTransition>(
            find.descendant(
              of: find.byType(RestAccessibleActions),
              matching: find.byType(FadeTransition),
            ),
          );
          expect(fade.opacity.value, greaterThan(0.0));
          expect(fade.opacity.value, lessThan(1.0));
          await tester.pumpAndSettle();
          expect(tester.binding.hasScheduledFrame, isFalse);

          final overlayCtrl = FolioOverlayController();
          await tester.pumpWidget(
            motionHost(
              Stack(
                children: [
                  FolioModalBackdrop(
                    onDismiss: () {},
                    child: const SizedBox(width: 200, height: 120),
                  ),
                  FolioOverlayFade(
                    controller: overlayCtrl,
                    child: const SizedBox(width: 100, height: 60),
                  ),
                ],
              ),
            ),
          );
          await tester.pump(const Duration(milliseconds: 40));
          final modalScale = tester
              .widget<Transform>(
                find
                    .descendant(
                      of: find.byType(FolioModalBackdrop),
                      matching: find.byType(Transform),
                    )
                    .first,
              )
              .transform
              .storage[0];
          final popoverScale = tester
              .widget<Transform>(
                find
                    .descendant(
                      of: find.byType(FolioOverlayFade),
                      matching: find.byType(Transform),
                    )
                    .first,
              )
              .transform
              .storage[0];
          expect(modalScale, greaterThan(0.96));
          expect(modalScale, lessThan(1.0));
          expect(popoverScale, greaterThan(0.97));
          expect(popoverScale, lessThan(1.0));

          await tester.pumpAndSettle();
          await tester.pumpWidget(const SizedBox.shrink());
          expect(tester.takeException(), isNull);
        },
      );

      testWidgets(
        'SidebarDock slides in via FractionalTranslation across VSYNC ticks and snaps under reducedEffects',
        (tester) async {
          Widget dockHost(bool open, {required BistreThemeData theme}) =>
              Directionality(
                textDirection: TextDirection.ltr,
                child: MediaQuery(
                  data: const MediaQueryData(size: Size(1000, 600)),
                  child: BistreTheme(
                    data: theme,
                    child: SidebarDock(
                      open: open,
                      sidebar: const SizedBox(width: 240, height: 600),
                      child: const SizedBox.expand(),
                    ),
                  ),
                ),
              );

          await tester.pumpWidget(
            dockHost(false, theme: BistreThemeData.warmSepia),
          );
          await tester.pumpWidget(
            dockHost(true, theme: BistreThemeData.warmSepia),
          );
          await tester.pump(const Duration(milliseconds: 32));
          final slide = tester.widget<FractionalTranslation>(
            find.descendant(
              of: find.byType(SidebarDock),
              matching: find.byType(FractionalTranslation),
            ),
          );
          expect(slide.translation.dx, lessThan(0.0));
          expect(slide.translation.dx, greaterThan(-1.0));

          await tester.pumpAndSettle();
          expect(tester.binding.hasScheduledFrame, isFalse);

          final hc = BistreThemeData.resolve(isDark: false, highContrast: true);
          await tester.pumpWidget(dockHost(false, theme: hc));
          await tester.pump();
          await tester.pumpWidget(dockHost(true, theme: hc));
          await tester.pump();
          expect(tester.binding.hasScheduledFrame, isFalse);
        },
      );
    },
  );

  testWidgets(
    'InkText.title and BistrePanelHeader default to header semantics while body roles opt in',
    (tester) async {
      final handle = tester.ensureSemantics();
      try {
        await pumpFresh(
          tester,
          const Column(
            children: [
              InkText('H1', isHeader: true),
              InkText('B1'),
              InkText.title('T1'),
              InkText.title('T0', isHeader: false),
              InkText.label('L0'),
              InkText.caption('C0'),
              InkText.compact('K0'),
              BistrePanelHeader(title: 'P1', subtitle: 'S0'),
              BistrePanelHeader(title: 'P0', isHeader: false),
            ],
          ),
          settle: true,
        );
        bool isHdr(String s) => tester
            .getSemantics(find.text(s))
            .getSemanticsData()
            .flagsCollection
            .isHeader;
        for (final h in const ['H1', 'T1', 'P1']) {
          expect(isHdr(h), isTrue);
        }
        for (final b in const ['B1', 'T0', 'L0', 'C0', 'K0', 'S0', 'P0']) {
          expect(isHdr(b), isFalse);
        }
      } finally {
        handle.dispose();
      }
    },
  );
}
