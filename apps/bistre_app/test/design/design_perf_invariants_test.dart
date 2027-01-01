import 'package:bistre_app/design/controls/bistre_action_row.dart';
import 'package:bistre_app/design/controls/bistre_focus_ring.dart';
import 'package:bistre_app/design/controls/bistre_scrollbar.dart';
import 'package:bistre_app/design/controls/press_feedback.dart';
import 'package:bistre_app/design/primitives/ink_text_style.dart';
import 'package:bistre_app/design/theme/bistre_decorations.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/design/theme/lazy_font_gate.dart';
import 'package:bistre_app/platform/calm_chime.dart';
import 'package:bistre_app/platform/desktop_host.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('theme, palette, typography caches reuse identical instances', () {
    final t1 = BistreThemeData.resolve(isDark: false, themeId: 'day');
    final t2 = BistreThemeData.resolve(isDark: false, themeId: 'sepia');
    final t3 = BistreThemeData.resolve(isDark: true, themeId: 'pure_black');
    final t4 = BistreThemeData.resolve(isDark: true, themeId: 'night');
    expect(identical(t1, t2), isTrue);
    expect(identical(t3, t4), isTrue);
    expect(t1 == t3, isFalse);

    final s1 = BistreTypography.bodyProse(t1.inkPrimary, config: t1.typography);
    final s2 = BistreTypography.bodyProse(t1.inkPrimary, config: t1.typography);
    expect(identical(s1, s2), isTrue);
    BistreTypography.clearCache();
    final s3 = BistreTypography.bodyProse(t1.inkPrimary, config: t1.typography);
    expect(identical(s1, s3), isFalse);
    expect(s3, equals(s1));

    final i1 = resolveInkTextStyle(
      InkTextRole.sectionEyebrow,
      t1,
      color: null,
      boldText: false,
      tabularFigures: true,
    );
    final i2 = resolveInkTextStyle(
      InkTextRole.sectionEyebrow,
      t1,
      color: null,
      boldText: false,
      tabularFigures: true,
    );
    expect(identical(i1, i2), isTrue);

    final p1 = BistreSyntaxPalette.sepiaWarm.resolvedOn(t1.codeCardSurface);
    final p2 = BistreSyntaxPalette.sepiaWarm.resolvedOn(t1.codeCardSurface);
    expect(identical(p1, p2), isTrue);
  });

  test('decoration, focus ring, OKLCH surface caches return stable values', () {
    const day = BistreThemeData.warmSepia;
    const dark = BistreThemeData.warmDark;
    expect(
      identical(dualFocusRingShadows(day), dualFocusRingShadows(day)),
      isTrue,
    );
    expect(
      identical(
        calibratedFocusRingShadows(day),
        calibratedFocusRingShadows(day),
      ),
      isTrue,
    );
    expect(
      identical(
        folioFloatingShadows(day, focused: true),
        folioFloatingShadows(day, focused: true),
      ),
      isTrue,
    );
    expect(
      identical(paletteElevatedShadows(dark), paletteElevatedShadows(dark)),
      isTrue,
    );
    expect(identical(folioCardShadows(day), folioCardShadows(day)), isTrue);
    expect(
      identical(
        keycapBevelShadows(day, highlighted: true),
        keycapBevelShadows(day, highlighted: true),
      ),
      isTrue,
    );
    expect(
      identical(
        menuFocusBorder(day, focused: true),
        menuFocusBorder(day, focused: true),
      ),
      isTrue,
    );
    final hover1 = oklchSurfaceState(day.bgElevated, day, hovered: true);
    final hover2 = oklchSurfaceState(day.bgElevated, day, hovered: true);
    expect(identical(hover1, hover2), isTrue);
    expect(hover1, isNot(equals(day.bgElevated)));
  });

  test('const presets, direct equality match canonical tokens', () {
    expect(
      BistreAccentOption.byId('brass').dayPrimary,
      const Color(0xFF875220),
    );
    expect(BistreAccentOption.byId('plum').nightBrass, const Color(0xFFD7AFDD));
    expect(
      BistreThemePreset.tryById('day')!.theme.bgCanvas,
      const Color(0xFFFAF6EE),
    );
    expect(
      BistreThemePreset.tryById('night')!.theme.codeBg,
      const Color(0xFF1B1713),
    );
    expect(BistreThemePreset.migratePresetId('sepia'), 'day');
    expect(BistreThemePreset.migratePresetId('pure_black'), 'night');
    expect(BistreSyntaxPalette.slateDark.keyword, const Color(0xFFE0B078));
    const a = BistreCustomThemeOverrides(bgCanvas: '#112233');
    const b = BistreCustomThemeOverrides(bgCanvas: '#112233');
    expect(a, equals(b));
    expect(a.hashCode, equals(b.hashCode));
    expect(BistreCustomThemeOverrides.empty.isEmpty, isTrue);
    expect(a.isEmpty, isFalse);
  });

  test('scrollbar, notification, chime caches enforce deterministic bounds', () {
    for (var i = 0; i < 40; i++) {
      final hex = '#${(0x203040 + i * 0x010101).toRadixString(16)}';
      final t = BistreThemeData.resolve(
        isDark: false,
        accentPreset: 'custom',
        customAccentHex: hex,
      );
      expect(BistreScrollbar.resolveThumbColor(t, hovered: true), isNotNull);
    }
    expect(DesktopHostNotifications.claimFailureAlert('t-0', 'k0'), isTrue);
    expect(DesktopHostNotifications.claimFailureAlert('t-0', 'k0'), isFalse);
    for (var i = 1; i <= 130; i++) {
      DesktopHostNotifications.claimFailureAlert('t-$i', 'k$i');
    }
    // t-0 was evicted past the 128-entry LRU bound, so it can be claimed again.
    expect(DesktopHostNotifications.claimFailureAlert('t-0', 'k0'), isTrue);
    DesktopHostNotifications.clearFailureAlertForThread('t-0');
    final wav = CalmChime.wavBytes();
    expect(identical(wav, CalmChime.wavBytes()), isTrue);
  });

  testWidgets(
    'RestAccessibleActions defers hidden child until boot gate releases',
    (tester) async {
      var builds = 0;
      CodeHighlightGate.deferForBoot();
      addTearDown(CodeHighlightGate.releaseAfterBoot);
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: RestAccessibleActions(
            visible: false,
            childBuilder: (_) {
              builds++;
              return const SizedBox(key: Key('deferred_action'), width: 20);
            },
          ),
        ),
      );
      expect(builds, 0);
      expect(find.byKey(const Key('deferred_action')), findsNothing);
      CodeHighlightGate.releaseAfterBoot();
      await tester.pump();
      expect(builds, 1);
      expect(
        find.byKey(const Key('deferred_action'), skipOffstage: false),
        findsOneWidget,
      );
    },
  );
}
