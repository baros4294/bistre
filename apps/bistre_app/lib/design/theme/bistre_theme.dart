import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/widgets.dart';

import 'bistre_contrast.dart';
import 'bistre_oklch.dart';
import 'bistre_theme_metrics.dart';
export 'bistre_contrast.dart';
export 'bistre_oklch.dart';
export 'bistre_theme_metrics.dart';

/// HSV and OKLCH color-space helper and gradient stop provider for [BistreColorPicker].
///
/// Keeps all raw `Color` / `HSVColor` math strictly inside `bistre_theme.dart`.
@immutable
class BistreHsv {
  const BistreHsv({
    required this.hue,
    required this.saturation,
    required this.value,
  });

  final double hue, saturation, value;

  factory BistreHsv.fromColor(Color color) {
    final hsv = HSVColor.fromColor(color);
    return BistreHsv(
      hue: hsv.hue,
      saturation: hsv.saturation,
      value: hsv.value,
    );
  }

  Color toColor() => HSVColor.fromAHSV(
    1.0,
    hue.clamp(0.0, 360.0),
    saturation.clamp(0.0, 1.0),
    value.clamp(0.0, 1.0),
  ).toColor();

  String toHex() => colorToHex(toColor());

  static String colorToHex(Color c) =>
      '#${(c.toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}';

  static BistreOklch oklchFromColor(Color color) =>
      BistreOklch.fromArgb(color.toARGB32());

  static Color oklchToColor(BistreOklch oklch) => Color(oklch.toArgb());

  static List<Color> oklchLightnessRampColors(
    double chroma,
    double hue, {
    int stops = 9,
  }) => <Color>[
    for (var i = 0; i < stops; i++)
      Color(BistreOklch(i / (stops - 1), chroma, hue).toArgb()),
  ];

  static List<Color> hueSpectrumColors() => const <Color>[
    Color(0xFFFF0000),
    Color(0xFFFFFF00),
    Color(0xFF00FF00),
    Color(0xFF00FFFF),
    Color(0xFF0000FF),
    Color(0xFFFF00FF),
    Color(0xFFFF0000),
  ];

  List<Color> svHorizontalColors() => <Color>[
    const Color(0xFFFFFFFF),
    HSVColor.fromAHSV(1.0, hue.clamp(0.0, 360.0), 1.0, 1.0).toColor(),
  ];

  static List<Color> svVerticalOverlayColors() => const <Color>[
    Color(0x00000000),
    Color(0xFF000000),
  ];

  static Color pickerThumbStroke(Color swatch) =>
      BistreAccentOption.highContrastInkOn(swatch);

  static Color lerpColor(Color a, Color b, double t) => Color.lerp(a, b, t)!;

  static Color blendOver(Color foreground, Color background) =>
      Color.alphaBlend(foreground, background);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is BistreHsv &&
          other.hue == hue &&
          other.saturation == saturation &&
          other.value == value);

  @override
  int get hashCode => Object.hash(hue, saturation, value);
}

/// Curated Sepia Atelier accent presets plus custom user hex support.
@immutable
class BistreAccentOption {
  const BistreAccentOption({
    required this.id,
    required this.dayPrimary,
    required this.dayBrass,
    required this.nightPrimary,
    required this.nightBrass,
  });

  factory BistreAccentOption._p(String id, String hex) {
    final c = _hexColors(hex);
    return BistreAccentOption(
      id: id,
      dayPrimary: c[0],
      dayBrass: c[1],
      nightPrimary: c[2],
      nightBrass: c[3],
    );
  }

  final String id;
  final Color dayPrimary, dayBrass, nightPrimary, nightBrass;

  static final List<BistreAccentOption> presets =
      List<BistreAccentOption>.unmodifiable(<BistreAccentOption>[
        BistreAccentOption._p('brass', 'FF764A0E,FF6F400F,FFD8A875,FFE5BC80'),
        BistreAccentOption._p('wax', 'FF57351C,FF794B0B,FFD6A675,FFE5BC80'),
        BistreAccentOption._p('umber', 'FF643B21,FF74491A,FFD29F7B,FFE1B382'),
        BistreAccentOption._p('ochre', 'FF795001,FF714415,FFE0B675,FFE4C586'),
        BistreAccentOption._p('pine', 'FF22583C,FF245D48,FF87C49D,FF93D2B4'),
        BistreAccentOption._p('cobalt', 'FF214A7C,FF21557E,FF81B4E9,FF8EC6F0'),
        BistreAccentOption._p('slate', 'FF3D4C5A,FF415966,FFA0B5C6,FFA8C5D4'),
        BistreAccentOption._p('plum', 'FF62355C,FF644169,FFD09DCB,FFD7AFDD'),
      ]);

  static BistreAccentOption byId(String id) =>
      presets.firstWhere((p) => p.id == id, orElse: () => presets.first);

  /// Parses `#RRGGBB` or `RRGGBB` into a `Color`, returning `null` when invalid.
  static Color? tryParseHex(String raw) {
    final argb = BistreContrast.tryParseHexArgb(raw);
    return argb == null ? null : Color(argb);
  }

  /// `onFillInk`: selects warm ivory or dark ink on filled accent pills enforcing WCAG >= 4.5.
  static Color highContrastInkOn(Color bg) =>
      Color(BistreContrast.bestOnFill(bg.toARGB32()));

  /// Opaque pressed/hovered fill for primary controls meeting WCAG >= [minRatio] (W3C G18).
  static Color opaqueStateFill(
    Color fill, {
    required Color onFill,
    double amount = 0.14,
    double minRatio = 4.5,
  }) => Color(
    BistreContrast.opaqueStateFill(
      fill.toARGB32(),
      onFillArgb: onFill.toARGB32(),
      amount: amount,
      minRatio: minRatio,
    ),
  );

  /// WCAG 2.2 contrast ratio between two opaque colors.
  static double contrastRatio(Color a, Color b) =>
      BistreContrast.contrastRatio(a.toARGB32(), b.toARGB32());

  /// Absolute APCA `|Lc|` magnitude (`0..108`).
  static double apcaAbsLc(Color text, Color background) =>
      BistreContrast.apcaAbsLc(text.toARGB32(), background.toARGB32());

  /// `readableInk`: nudges [ink] toward [toward] until it meets [minRatio] across
  /// every surface in [surfaces] (`docs/DESIGN.md` §2, 4-surface auto-contrast).
  static Color readableInk(
    Color ink,
    List<Color> surfaces,
    Color toward, {
    double minRatio = 4.5,
  }) => Color(
    BistreContrast.ensureContrast(
      ink.toARGB32(),
      <int>[for (final s in surfaces) s.toARGB32()],
      towardArgb: toward.toARGB32(),
      minRatio: minRatio,
    ),
  );
}

/// Calibrated Sepia Book color tokens anchored to `apps/bistre_app/assets/icons/bistre-icon.svg` (ADR-0011).
/// Every text/background pair is mathematically verified WCAG AA (>=4.5:1) or AAA (>=7.5:1).
@immutable
class BistreThemeData {
  const BistreThemeData({
    required this.isDark,
    required this.bgCanvas,
    required this.bgSurface,
    required this.bgElevated,
    required this.inkPrimary,
    required this.inkSecondary,
    required this.inkMuted,
    required this.accentWax,
    required this.onAccentWax,
    required this.accentBrass,
    required this.statusOk,
    required this.statusWarn,
    required this.statusErr,
    required this.borderHairline,
    Color? borderControl,
    required this.selectionFill,
    required this.hoverTint,
    required this.scrim,
    required this.windowBorder,
    this.typography = BistreTypographyConfig.defaults,
    this.reducedEffects = false,
    this.syntaxThemeId = '',
    this.codeBg,
  }) : _borderControl = borderControl;

  factory BistreThemeData._p(bool isDark, String hex) {
    final c = _hexColors(hex);
    return BistreThemeData(
      isDark: isDark,
      bgCanvas: c[0],
      bgSurface: c[1],
      bgElevated: c[2],
      inkPrimary: c[3],
      inkSecondary: c[4],
      inkMuted: c[5],
      accentWax: c[6],
      onAccentWax: c[7],
      accentBrass: c[8],
      statusOk: c[9],
      statusWarn: c[10],
      statusErr: c[11],
      borderHairline: c[12],
      borderControl: c[13],
      selectionFill: c[14],
      hoverTint: c[15],
      scrim: c[16],
      windowBorder: c[17],
      codeBg: c[18],
    );
  }

  final bool isDark;
  final Color bgCanvas, bgSurface, bgElevated, inkPrimary, inkSecondary;
  final Color inkMuted, accentWax, onAccentWax, accentBrass, statusOk;
  final Color statusWarn, statusErr, borderHairline;
  final Color? _borderControl;

  /// Interactive control outline meeting WCAG 1.4.11 (`>= 3.0:1`, `>= 3.5:1` in high contrast).
  Color get borderControl => _borderControl ?? borderHairline;
  final Color selectionFill, hoverTint, scrim, windowBorder;
  final BistreTypographyConfig typography;

  /// Low-memory mode: overlay drop shadows are skipped (`docs/DESIGN.md` §8).
  final bool reducedEffects;

  /// Active code block syntax theme id (`sepia_warm`, `github_light`, `espresso_amber`, `slate_dark`).
  final String syntaxThemeId;

  /// Perceptually harmonized code-card background derived in OKLab from [bgCanvas].
  final Color? codeBg;

  /// Effective syntax theme id for token highlighting.
  String get effectiveSyntaxThemeId => syntaxThemeId;

  /// Resolves a complete theme combining the chosen color preset (or Light/Dark default),
  /// user accent preset or custom hex, and user typography preferences.
  static BistreThemeData resolve({
    required bool isDark,
    String themeId = '',
    String accentPreset = 'brass',
    String customAccentHex = '',
    BistreTypographyConfig typography = BistreTypographyConfig.defaults,
    bool reducedEffects = false,
    String syntaxThemeId = '',
    BistreCustomThemeOverrides customTheme = BistreCustomThemeOverrides.empty,
    bool highContrast = false,
  }) {
    final preset = BistreThemePreset.resolvePreset(themeId, isDark: isDark);
    final base = preset.theme;

    Color? optHex(String? hex) =>
        hex == null ? null : BistreAccentOption.tryParseHex(hex);

    final customCanvas = optHex(customTheme.bgCanvas);
    final bgCanvas = customCanvas ?? base.bgCanvas;
    final bgSurface = optHex(customTheme.bgSurface) ?? base.bgSurface;
    final bgElevated = optHex(customTheme.bgElevated) ?? base.bgElevated;
    final effectiveDark = customCanvas != null
        ? BistreContrast.isDarkBackground(customCanvas.toARGB32())
        : base.isDark;

    final customAccent = accentPreset == 'custom'
        ? BistreAccentOption.tryParseHex(customAccentHex)
        : null;
    var isCustomAccent = customAccent != null;
    final opt = accentPreset != 'preset' && accentPreset != 'custom'
        ? BistreAccentOption.byId(accentPreset)
        : null;
    var primaryAccent =
        customAccent ??
        (opt == null
            ? base.accentWax
            : (effectiveDark ? opt.nightPrimary : opt.dayPrimary));
    var brassAccent =
        customAccent ??
        (opt == null
            ? base.accentBrass
            : (effectiveDark ? opt.nightBrass : opt.dayBrass));

    if (optHex(customTheme.accentWax) case final wax?) {
      primaryAccent = wax;
      brassAccent = wax;
      isCustomAccent = true;
    }
    if (optHex(customTheme.accentBrass) case final brass?) {
      brassAccent = brass;
      isCustomAccent = false;
    }

    final ct = customTheme;
    final fb = effectiveDark ? warmDark : warmSepia;
    Color raw(String? hex, Color fallback) => optHex(hex) ?? fallback;
    final rawBorderHairline = raw(ct.borderHairline, base.borderHairline);

    final hasCustomSurface = customCanvas != null || ct.inkPrimary != null;
    int pick(String? hex, Color baseCol, Color alt) =>
        (optHex(hex) ?? (customCanvas == null ? baseCol : alt)).toARGB32();
    final rawBorderControl =
        optHex(ct.borderHairline) ??
        (customCanvas == null ? base.borderControl : fb.borderControl);

    final solved = (ct.autoContrast || highContrast)
        ? BistreContrast.solveThemeTokens(
            isDark: effectiveDark,
            highContrast: highContrast,
            isCustomAccent: isCustomAccent,
            hasCustomSurface: hasCustomSurface,
            bgCanvas: bgCanvas.toARGB32(),
            bgSurface: bgSurface.toARGB32(),
            bgElevated: bgElevated.toARGB32(),
            baseHoverTint: base.hoverTint.toARGB32(),
            inkPrimary: pick(ct.inkPrimary, base.inkPrimary, fb.inkPrimary),
            inkSecondary: pick(
              ct.inkSecondary,
              base.inkSecondary,
              fb.inkSecondary,
            ),
            inkMuted: pick(ct.inkMuted, base.inkMuted, fb.inkMuted),
            accentWax: primaryAccent.toARGB32(),
            accentBrass: brassAccent.toARGB32(),
            statusOk: pick(ct.statusOk, base.statusOk, fb.statusOk),
            statusWarn: pick(ct.statusWarn, base.statusWarn, fb.statusWarn),
            statusErr: pick(ct.statusErr, base.statusErr, fb.statusErr),
            borderHairline: rawBorderHairline.toARGB32(),
            borderControl: rawBorderControl.toARGB32(),
          )
        : null;
    Color tok(int? solvedArgb, Color fallback) =>
        solvedArgb == null ? fallback : Color(solvedArgb);
    final inkPrimary = tok(
      solved?.inkPrimary,
      raw(ct.inkPrimary, base.inkPrimary),
    );
    final accentWax = tok(solved?.accentWax, primaryAccent);
    final accentBrass = tok(solved?.accentBrass, brassAccent);
    final codeBg = base.codeBg != null && customCanvas == null
        ? base.codeBg
        : (solved == null
              ? null
              : Color(
                  BistreContrast.deriveCodeSurface(
                    bgCanvas.toARGB32(),
                    bgSurface.toARGB32(),
                    isDark: effectiveDark,
                  ),
                ));

    final scrim = customCanvas != null
        ? (effectiveDark
              ? const Color(0x990A0908)
              : inkPrimary.withValues(alpha: 0.32))
        : base.scrim;
    final windowBorder = customCanvas != null
        ? Color.lerp(bgCanvas, inkPrimary, effectiveDark ? 0.16 : 0.18)!
        : base.windowBorder;
    return BistreThemeData(
      isDark: effectiveDark,
      bgCanvas: bgCanvas,
      bgSurface: bgSurface,
      bgElevated: bgElevated,
      inkPrimary: inkPrimary,
      inkSecondary: tok(
        solved?.inkSecondary,
        raw(ct.inkSecondary, base.inkSecondary),
      ),
      inkMuted: tok(solved?.inkMuted, raw(ct.inkMuted, base.inkMuted)),
      accentWax: accentWax,
      onAccentWax: solved == null
          ? BistreAccentOption.highContrastInkOn(primaryAccent)
          : Color(solved.onAccentWax),
      accentBrass: accentBrass,
      statusOk: tok(solved?.statusOk, raw(ct.statusOk, base.statusOk)),
      statusWarn: tok(solved?.statusWarn, raw(ct.statusWarn, base.statusWarn)),
      statusErr: tok(solved?.statusErr, raw(ct.statusErr, base.statusErr)),
      borderHairline: tok(solved?.borderHairline, rawBorderHairline),
      borderControl: tok(solved?.borderControl, rawBorderControl),
      selectionFill: accentBrass.withValues(
        alpha: highContrast
            ? (effectiveDark ? 0.32 : 0.26)
            : (effectiveDark ? 0.24 : 0.22),
      ),
      hoverTint: solved != null
          ? Color(solved.hoverTint)
          : (hasCustomSurface
                ? inkPrimary.withValues(alpha: 0.08)
                : base.hoverTint),
      scrim: scrim,
      windowBorder: windowBorder,
      typography: typography,
      reducedEffects: reducedEffects || highContrast,
      syntaxThemeId: syntaxThemeId,
      codeBg: codeBg,
    );
  }

  static final Map<(bool, bool, Color, Color), List<BoxShadow>> _shadowCache =
      <(bool, bool, Color, Color), List<BoxShadow>>{};

  List<BoxShadow> _cachedShadow(
    bool floating,
    (double, double, double) dark,
    (double, double, double) light,
  ) {
    if (reducedEffects) return const <BoxShadow>[];
    final key = (floating, isDark, scrim, inkPrimary);
    return _shadowCache[key] ??= () {
      if (_shadowCache.length >= 16) _shadowCache.clear();
      final s = isDark ? dark : light;
      final tint = isDark ? scrim : inkPrimary;
      return List<BoxShadow>.unmodifiable(<BoxShadow>[
        BoxShadow(
          color: tint.withValues(alpha: s.$1),
          blurRadius: s.$2,
          offset: Offset(0, s.$3),
        ),
      ]);
    }();
  }

  /// Warm ambient shadow for elevated cards and active controls (cached).
  List<BoxShadow> get cardShadow =>
      _cachedShadow(false, (0.34, 10, 3), (0.06, 10, 3));

  /// Architectural shadow for floating composer, popovers, and drawers (cached).
  List<BoxShadow> get floatingShadow =>
      _cachedShadow(true, (0.36, 16, 6), (0.09, 16, 6));

  static const BistreThemeData warmSepia = BistreThemeData(
    isDark: false,
    bgCanvas: Color(0xFFF6F4F0),
    bgSurface: Color(0xFFEBE8E5),
    bgElevated: Color(0xFFFDFBFA),
    inkPrimary: Color(0xFF1C1814),
    inkSecondary: Color(0xFF4A433E),
    inkMuted: Color(0xFF605954),
    accentWax: Color(0xFF57351C),
    onAccentWax: Color(0xFFFCFAF7),
    accentBrass: Color(0xFF794B0B),
    statusOk: Color(0xFF285E41),
    statusWarn: Color(0xFF7E4E11),
    statusErr: Color(0xFF862A2B),
    borderHairline: Color(0x241C1814),
    borderControl: Color(0xFF6D6660),
    selectionFill: Color(0x36C8923E),
    hoverTint: Color(0x121C1814),
    scrim: Color(0x4D1C1814),
    windowBorder: Color(0xFFD5D0C8),
    codeBg: Color(0xFFEAE7E2),
  );

  static const BistreThemeData warmDark = BistreThemeData(
    isDark: true,
    bgCanvas: Color(0xFF1A1816),
    bgSurface: Color(0xFF24211F),
    bgElevated: Color(0xFF2E2B28),
    inkPrimary: Color(0xFFE6E1DB),
    inkSecondary: Color(0xFFC0BBB5),
    inkMuted: Color(0xFFA39E98),
    accentWax: Color(0xFFD6A675),
    onAccentWax: Color(0xFF161411),
    accentBrass: Color(0xFFE5BC80),
    statusOk: Color(0xFF86C49D),
    statusWarn: Color(0xFFDFB173),
    statusErr: Color(0xFFDF8982),
    borderHairline: Color(0x24E6E1DB),
    borderControl: Color(0xFF938E88),
    selectionFill: Color(0x3DE5BC80),
    hoverTint: Color(0x14E6E1DB),
    scrim: Color(0xA60B0A09),
    windowBorder: Color(0xFF3E3B37),
    codeBg: Color(0xFF161514),
  );

  /// Canonical distinct color for a context breakdown segment (`messages`, `system_prompt`, ...).
  Color contextSegmentColor(String kind) =>
      Color(BistreContrast.contextSegmentArgb(kind, isDark: isDark));

  /// Canonical distinct color for a local storage footprint segment (`database`, `attachments`, `cache`, `other`).
  Color storageSegmentColor(String kind) =>
      Color(BistreContrast.storageSegmentArgb(kind, isDark: isDark));

  /// Recessed warm sepia/soot unfilled track for the radial context gauge ring.
  Color get contextRingTrack => Color(isDark ? 0xFF4F4943 : 0xFFCAC0B2);

  /// Semantic recessed well fill derived from [hostSurface]: strictly darker
  /// than [hostSurface] in both Light (shaded toward [inkPrimary]) and Dark /
  /// Pure Black presets (shaded toward opaque [scrim]), eliminating inverted
  /// bright washes in dark themes.
  Color recessedSurfaceOn(
    Color hostSurface, {
    double lightDepth = 0.055,
    double darkDepth = 0.42,
  }) {
    final target = isDark ? scrim.withValues(alpha: 1.0) : inkPrimary;
    return Color.lerp(hostSurface, target, isDark ? darkDepth : lightDepth)!;
  }

  /// Default recessed surface recessed below [bgSurface].
  Color get bgRecessed => recessedSurfaceOn(bgSurface);

  /// Returns an opaque theme surface when [reducedEffects] is true, or
  /// [surface] at [darkAlpha]/[lightAlpha] (optionally alpha-blended over
  /// [blendOver]) otherwise.
  Color surfaceWash(
    Color surface, {
    required double darkAlpha,
    required double lightAlpha,
    Color? highContrastSurface,
    Color? blendOver,
  }) {
    if (reducedEffects) {
      return (highContrastSurface ?? surface).withValues(alpha: 1.0);
    }
    final tinted = surface.withValues(alpha: isDark ? darkAlpha : lightAlpha);
    return blendOver == null ? tinted : BistreHsv.blendOver(tinted, blendOver);
  }

  /// Code card body surface: uses OKLab-harmonized [codeBg] when no explicit syntax
  /// palette is selected, and the selected palette surface otherwise.
  Color get codeCardSurface => syntaxThemeId.isEmpty
      ? (codeBg ??
            (isDark
                ? (Color.lerp(bgCanvas, bgSurface, 0.55) ?? bgSurface)
                : BistreSyntaxPalette.sepiaWarm.background))
      : BistreSyntaxPalette.forId(syntaxThemeId, isDark: isDark).background;

  List<Object?> get _props => <Object?>[
    isDark,
    bgCanvas,
    bgSurface,
    bgElevated,
    inkPrimary,
    inkSecondary,
    inkMuted,
    accentWax,
    onAccentWax,
    accentBrass,
    statusOk,
    statusWarn,
    statusErr,
    borderHairline,
    borderControl,
    selectionFill,
    hoverTint,
    scrim,
    windowBorder,
    typography,
    reducedEffects,
    syntaxThemeId,
    codeBg,
  ];

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is BistreThemeData && listEquals(_props, other._props));

  @override
  int get hashCode => Object.hashAll(_props);
}

/// Curated color themes with plain everyday names and WCAG-verified contrast ratios.
/// everyday names and automatic 4-surface WCAG AA contrast via [BistreThemeData.resolve].
@immutable
class BistreThemePreset {
  const BistreThemePreset({required this.id, required this.theme});

  final String id;
  final BistreThemeData theme;

  static BistreThemePreset _p(String id, bool dark, String hex) =>
      BistreThemePreset(id: id, theme: BistreThemeData._p(dark, hex));

  static final List<BistreThemePreset> presets =
      List<BistreThemePreset>.unmodifiable(<BistreThemePreset>[
        const BistreThemePreset(id: 'day', theme: BistreThemeData.warmSepia),
        _p(
          'sepia',
          false,
          'FFF3E8DA,FFECDFD1,FFF9EFE4,FF201712,FF493B31,FF5D5046,FF532F16,FFFCF7EF,FF704205,FF235438,FF73450B,FF7C2425,30523D2B,FF67594E,3DA87028,14201712,52201712,FFCFC0B0,FFE8DCCF',
        ),
        const BistreThemePreset(id: 'night', theme: BistreThemeData.warmDark),
        _p(
          'pure_black',
          true,
          'FF060606,FF141311,FF201E1C,FFDEDAD4,FFB7B3AD,FF98938D,FFD4A371,FF0A0908,FFE5BC80,FF85C39C,FFDFB070,FFDB847E,2EDEDAD4,FF8A857F,42E5BC80,1ADEDAD4,AD000000,FF2F2D2A,FF0E0E0D',
        ),
      ]);

  /// Maps a stored preset ID to one of the 4 curated Sepia Book presets.
  static String migratePresetId(String id) => switch (id) {
    'day' || 'sepia' || 'night' || 'pure_black' => id,
    _ => 'day',
  };

  /// Normalizes a persisted `AppSettings.theme` value, keeping `'system'` intact.
  static String normalizeSettingTheme(String id) =>
      id == 'system' ? 'system' : migratePresetId(id);

  static BistreThemePreset? tryById(String id) =>
      presets.where((p) => p.id == id).firstOrNull;

  static BistreThemePreset resolvePreset(
    String themeId, {
    required bool isDark,
  }) => tryById(activePresetId(themeId, isDark: isDark))!;

  static bool isDarkFor(String themeId, {required bool systemIsDark}) =>
      themeId.isEmpty || themeId == 'system'
      ? systemIsDark
      : tryById(migratePresetId(themeId))!.theme.isDark;

  static String activePresetId(String themeId, {required bool isDark}) =>
      themeId.isEmpty || themeId == 'system'
      ? (isDark ? 'night' : 'day')
      : migratePresetId(themeId);
}

/// Distinct WCAG-checked syntax highlighting token palettes (`sepia_warm`, `github_light`,
/// `espresso_amber`, `slate_dark`) shared by Settings live preview and chat code fences.
class BistreSyntaxPalette {
  const BistreSyntaxPalette({
    required this.id,
    required this.background,
    required this.base,
    required this.comment,
    required this.string,
    required this.keyword,
    required this.typeOrNumber,
    required this.function,
  });

  factory BistreSyntaxPalette._p(String id, String hex) {
    final c = _hexColors(hex);
    return BistreSyntaxPalette(
      id: id,
      background: c[0],
      base: c[1],
      comment: c[2],
      string: c[3],
      keyword: c[4],
      typeOrNumber: c[5],
      function: c[6],
    );
  }

  final String id;
  final Color background,
      base,
      comment,
      string,
      keyword,
      typeOrNumber,
      function;

  static final BistreSyntaxPalette sepiaWarm = BistreSyntaxPalette._p(
    'sepia_warm',
    'FFF0EDE8,FF1C1814,FF59524C,FF1F5D3C,FF74421B,FF6F430C,FF23497C',
  );
  static final BistreSyntaxPalette githubLight = BistreSyntaxPalette._p(
    'github_light',
    'FFF6F8FA,FF1F2328,FF57606A,FF0A3069,FFCF222E,FF0550AE,FF6639BA',
  );
  static final BistreSyntaxPalette espressoAmber = BistreSyntaxPalette._p(
    'espresso_amber',
    'FF141312,FFE6E1DB,FF9C968F,FF86C49D,FFD6A675,FFE5BC80,FF88B8E6',
  );
  static final BistreSyntaxPalette slateDark = BistreSyntaxPalette._p(
    'slate_dark',
    'FF141820,FFE6EDF3,FF919BA6,FFA5D6FF,FFFF7B72,FF79C0FF,FFD2A8FF',
  );

  static BistreSyntaxPalette forId(String id, {required bool isDark}) =>
      switch (id) {
        'sepia_warm' => sepiaWarm,
        'github_light' => githubLight,
        'espresso_amber' => espressoAmber,
        'slate_dark' => slateDark,
        _ => isDark ? espressoAmber : sepiaWarm,
      };

  /// Returns a palette whose tokens all satisfy WCAG >= [minRatio] on [surface].
  BistreSyntaxPalette resolvedOn(Color surface, {double minRatio = 4.5}) {
    final bg = surface.toARGB32();
    final solved = BistreContrast.solveSyntaxTokens(
      bg,
      base.toARGB32(),
      comment.toARGB32(),
      string.toARGB32(),
      keyword.toARGB32(),
      typeOrNumber.toARGB32(),
      minRatio: minRatio,
    );
    final fn = BistreContrast.solveSyntaxToken(
      bg,
      function.toARGB32(),
      minRatio: minRatio,
    );
    return BistreSyntaxPalette(
      id: id,
      background: surface,
      base: Color(solved.$1),
      comment: Color(solved.$2),
      string: Color(solved.$3),
      keyword: Color(solved.$4),
      typeOrNumber: Color(solved.$5),
      function: Color(fn),
    );
  }
}

class BistreTheme extends InheritedWidget {
  const BistreTheme({super.key, required this.data, required super.child});

  final BistreThemeData data;

  static BistreThemeData? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<BistreTheme>()?.data;

  static BistreThemeData of(BuildContext context) {
    final inherited = context.dependOnInheritedWidgetOfExactType<BistreTheme>();
    assert(inherited != null, 'BistreTheme missing above context.');
    return inherited!.data;
  }

  @override
  bool updateShouldNotify(BistreTheme oldWidget) => data != oldWidget.data;
}

List<Color> _hexColors(String csv) => <Color>[
  for (final part in csv.split(',')) Color(int.parse(part, radix: 16)),
];
