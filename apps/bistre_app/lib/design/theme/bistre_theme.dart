import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/widgets.dart';

import 'bistre_contrast.dart';
import 'bistre_theme_metrics.dart';
export 'bistre_contrast.dart';
export 'bistre_theme_metrics.dart';

/// HSV color space helper and gradient stop provider for [BistreColorPicker].
///
/// Keeps all raw `Color` / `HSVColor` math strictly inside `bistre_theme.dart`.
@immutable
class BistreHsv {
  const BistreHsv({
    required this.hue,
    required this.saturation,
    required this.value,
  });

  final double hue;
  final double saturation;
  final double value;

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

  static String colorToHex(Color c) {
    final r = (c.r * 255.0).round().clamp(0, 255);
    final g = (c.g * 255.0).round().clamp(0, 255);
    final b = (c.b * 255.0).round().clamp(0, 255);
    String hex2(int n) => n.toRadixString(16).padLeft(2, '0').toUpperCase();
    return '#${hex2(r)}${hex2(g)}${hex2(b)}';
  }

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
        BistreAccentOption._p('wax', 'FF8B281A,FF6F3F0D,FFE8725F,FFE8A955'),
        BistreAccentOption._p('brass', 'FF6F3F0D,FF683B0B,FFE5A44D,FFF0BE73'),
        BistreAccentOption._p('pine', 'FF1C4E35,FF1F5339,FF6BC295,FF85D1A8'),
        BistreAccentOption._p('cobalt', 'FF1F4275,FF21467B,FF77A8E8,FF93BCEF'),
        BistreAccentOption._p('plum', 'FF632D57,FF68305B,FFD68CC5,FFE3A6D5'),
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

  /// Opaque pressed/hovered fill for primary controls meeting WCAG >= 4.5:1 (W3C G18).
  static Color opaqueStateFill(
    Color fill, {
    required Color onFill,
    double amount = 0.14,
  }) => Color(
    BistreContrast.opaqueStateFill(
      fill.toARGB32(),
      onFillArgb: onFill.toARGB32(),
      amount: amount,
    ),
  );

  /// WCAG 2.1 contrast ratio between two opaque colors.
  static double contrastRatio(Color a, Color b) =>
      BistreContrast.contrastRatio(a.toARGB32(), b.toARGB32());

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
    this.defaultSyntaxThemeId = '',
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
  final Color bgCanvas, bgSurface, bgElevated;
  final Color inkPrimary, inkSecondary, inkMuted;
  final Color accentWax, onAccentWax, accentBrass;
  final Color statusOk, statusWarn, statusErr;
  final Color borderHairline;
  final Color? _borderControl;

  /// Interactive control outline meeting WCAG 1.4.11 (`>= 3.0:1`, `>= 3.5:1` in high contrast).
  Color get borderControl => _borderControl ?? borderHairline;
  final Color selectionFill, hoverTint, scrim, windowBorder;
  final BistreTypographyConfig typography;

  /// Low-memory mode: overlay drop shadows are skipped (`docs/DESIGN.md` §8).
  final bool reducedEffects;

  /// Active code block syntax theme id (`sepia_warm`, `github_light`, `espresso_amber`, `slate_dark`).
  final String syntaxThemeId;

  /// Preset-aligned default syntax theme id used when [syntaxThemeId] is empty.
  final String defaultSyntaxThemeId;

  /// Perceptually harmonized code-card background derived in OKLab from [bgCanvas].
  final Color? codeBg;

  /// Effective syntax theme id for token highlighting.
  String get effectiveSyntaxThemeId =>
      syntaxThemeId.isNotEmpty ? syntaxThemeId : defaultSyntaxThemeId;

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
    final preset = BistreThemePreset.tryById(themeId);
    final base = preset?.theme ?? (isDark ? warmDark : warmSepia);

    Color? optHex(String? hex) =>
        hex == null ? null : BistreAccentOption.tryParseHex(hex);

    final customCanvas = optHex(customTheme.bgCanvas);
    final bgCanvas = customCanvas ?? base.bgCanvas;
    final bgSurface = optHex(customTheme.bgSurface) ?? base.bgSurface;
    final bgElevated = optHex(customTheme.bgElevated) ?? base.bgElevated;
    final effectiveDark = customCanvas != null
        ? BistreContrast.isDarkBackground(customCanvas.toARGB32())
        : base.isDark;

    var isCustomAccent = false;
    Color primaryAccent;
    Color brassAccent;
    if (accentPreset == 'preset') {
      primaryAccent = base.accentWax;
      brassAccent = base.accentBrass;
    } else if (accentPreset == 'custom') {
      final custom = BistreAccentOption.tryParseHex(customAccentHex);
      if (custom != null) {
        primaryAccent = custom;
        brassAccent = custom;
        isCustomAccent = true;
      } else {
        primaryAccent = base.accentWax;
        brassAccent = base.accentBrass;
      }
    } else {
      final opt = BistreAccentOption.byId(accentPreset);
      primaryAccent = effectiveDark ? opt.nightPrimary : opt.dayPrimary;
      brassAccent = effectiveDark ? opt.nightBrass : opt.dayBrass;
    }

    final customWaxOverride = optHex(customTheme.accentWax);
    final customBrassOverride = optHex(customTheme.accentBrass);
    if (customWaxOverride != null) {
      primaryAccent = customWaxOverride;
      if (customBrassOverride == null) {
        brassAccent = customWaxOverride;
        isCustomAccent = true;
      }
    }
    if (customBrassOverride != null) {
      brassAccent = customBrassOverride;
      isCustomAccent = false;
    }

    final rawInkPrimary = optHex(customTheme.inkPrimary) ?? base.inkPrimary;
    final rawInkSecondary =
        optHex(customTheme.inkSecondary) ?? base.inkSecondary;
    final rawInkMuted = optHex(customTheme.inkMuted) ?? base.inkMuted;
    final rawStatusOk = optHex(customTheme.statusOk) ?? base.statusOk;
    final rawStatusWarn = optHex(customTheme.statusWarn) ?? base.statusWarn;
    final rawStatusErr = optHex(customTheme.statusErr) ?? base.statusErr;
    var borderHairline =
        optHex(customTheme.borderHairline) ?? base.borderHairline;
    if (highContrast && borderHairline.a < 0.65) {
      borderHairline = borderHairline.withValues(alpha: 0.65);
    }

    final defaultSyntaxId = customCanvas != null && effectiveDark != base.isDark
        ? ''
        : switch (preset?.id) {
            'dark_slate' || 'night_blue' => 'slate_dark',
            'clean_paper' || 'blue_cream' => 'github_light',
            _ => '',
          };
    final effectiveReducedEffects = reducedEffects || highContrast;
    final hasCustomSurface =
        customCanvas != null || customTheme.inkPrimary != null;
    final ct = customTheme;
    final fb = effectiveDark ? warmDark : warmSepia;
    int pick(String? hex, Color raw, Color alt) =>
        (hex != null || customCanvas == null ? raw : alt).toARGB32();
    final rawBorderControl =
        optHex(ct.borderHairline) ??
        (customCanvas == null ? base.borderControl : fb.borderControl);

    late Color inkPrimary, inkSecondary, inkMuted;
    late Color accentWax, onAccentWax, accentBrass;
    late Color statusOk, statusWarn, statusErr, hoverTint, borderControl;
    Color? codeBg;

    if (ct.autoContrast || highContrast) {
      final solved = BistreContrast.solveThemeTokens(
        isDark: effectiveDark,
        highContrast: highContrast,
        isCustomAccent: isCustomAccent,
        hasCustomSurface: hasCustomSurface,
        bgCanvas: bgCanvas.toARGB32(),
        bgSurface: bgSurface.toARGB32(),
        bgElevated: bgElevated.toARGB32(),
        baseHoverTint: base.hoverTint.toARGB32(),
        inkPrimary: pick(ct.inkPrimary, rawInkPrimary, fb.inkPrimary),
        inkSecondary: pick(ct.inkSecondary, rawInkSecondary, fb.inkSecondary),
        inkMuted: pick(ct.inkMuted, rawInkMuted, fb.inkMuted),
        accentWax: primaryAccent.toARGB32(),
        accentBrass: brassAccent.toARGB32(),
        statusOk: pick(ct.statusOk, rawStatusOk, fb.statusOk),
        statusWarn: pick(ct.statusWarn, rawStatusWarn, fb.statusWarn),
        statusErr: pick(ct.statusErr, rawStatusErr, fb.statusErr),
        borderControl: rawBorderControl.toARGB32(),
      );
      inkPrimary = Color(solved.inkPrimary);
      inkSecondary = Color(solved.inkSecondary);
      inkMuted = Color(solved.inkMuted);
      accentWax = Color(solved.accentWax);
      onAccentWax = Color(solved.onAccentWax);
      accentBrass = Color(solved.accentBrass);
      statusOk = Color(solved.statusOk);
      statusWarn = Color(solved.statusWarn);
      statusErr = Color(solved.statusErr);
      borderControl = Color(solved.borderControl);
      hoverTint = Color(solved.hoverTint);
      codeBg = base.codeBg != null && customCanvas == null
          ? base.codeBg!
          : Color(
              BistreContrast.deriveCodeSurface(
                bgCanvas.toARGB32(),
                bgSurface.toARGB32(),
                isDark: effectiveDark,
              ),
            );
    } else {
      inkPrimary = rawInkPrimary;
      inkSecondary = rawInkSecondary;
      inkMuted = rawInkMuted;
      accentWax = primaryAccent;
      onAccentWax = BistreAccentOption.highContrastInkOn(primaryAccent);
      accentBrass = brassAccent;
      statusOk = rawStatusOk;
      statusWarn = rawStatusWarn;
      statusErr = rawStatusErr;
      borderControl = rawBorderControl;
      hoverTint = hasCustomSurface
          ? rawInkPrimary.withValues(alpha: 0.08)
          : base.hoverTint;
      codeBg = base.codeBg != null && customCanvas == null ? base.codeBg : null;
    }

    final scrim = customCanvas != null
        ? (effectiveDark
              ? const Color(0x8F0D0906)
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
      inkSecondary: inkSecondary,
      inkMuted: inkMuted,
      accentWax: accentWax,
      onAccentWax: onAccentWax,
      accentBrass: accentBrass,
      statusOk: statusOk,
      statusWarn: statusWarn,
      statusErr: statusErr,
      borderHairline: borderHairline,
      borderControl: borderControl,
      selectionFill: accentBrass.withValues(alpha: effectiveDark ? 0.28 : 0.22),
      hoverTint: hoverTint,
      scrim: scrim,
      windowBorder: windowBorder,
      typography: typography,
      reducedEffects: effectiveReducedEffects,
      syntaxThemeId: syntaxThemeId,
      defaultSyntaxThemeId: defaultSyntaxId,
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
      final spec = isDark ? dark : light;
      return List<BoxShadow>.unmodifiable(<BoxShadow>[
        BoxShadow(
          color: (isDark ? scrim : inkPrimary).withValues(alpha: spec.$1),
          blurRadius: spec.$2,
          offset: Offset(0, spec.$3),
        ),
      ]);
    }();
  }

  /// Soft warm diffused shadow for elevated surfaces and tactile active controls (cached).
  List<BoxShadow> get cardShadow =>
      _cachedShadow(false, (0.42, 8, 2), (0.06, 6, 1));

  /// Single-pass architectural shadow for floating composer, popovers, and drawers (cached).
  List<BoxShadow> get floatingShadow =>
      _cachedShadow(true, (0.58, 16, 6), (0.10, 14, 5));

  static const BistreThemeData warmSepia = BistreThemeData(
    isDark: false,
    bgCanvas: Color(0xFFF6EFE2),
    bgSurface: Color(0xFFEFE3CF),
    bgElevated: Color(0xFFFFFDF8),
    inkPrimary: Color(0xFF24160E),
    inkSecondary: Color(0xFF594030),
    inkMuted: Color(0xFF674D3C),
    accentWax: Color(0xFF7C4300),
    onAccentWax: Color(0xFFFFFDF8),
    accentBrass: Color(0xFF7E4B10),
    statusOk: Color(0xFF235739),
    statusWarn: Color(0xFF7A4809),
    statusErr: Color(0xFF942316),
    borderHairline: Color(0x2E6B4B32),
    borderControl: Color(0xFF836F5B),
    selectionFill: Color(0x42DA8F3D),
    hoverTint: Color(0x146B4B32),
    scrim: Color(0x5224160E),
    windowBorder: Color(0xFFD8C8B2),
    codeBg: Color(0xFFEBE4D8),
  );

  static const BistreThemeData warmDark = BistreThemeData(
    isDark: true,
    bgCanvas: Color(0xFF19120D),
    bgSurface: Color(0xFF231912),
    bgElevated: Color(0xFF2E2118),
    inkPrimary: Color(0xFFF2E6D3),
    inkSecondary: Color(0xFFC9B69E),
    inkMuted: Color(0xFFB5A087),
    accentWax: Color(0xFFE5A44D),
    onAccentWax: Color(0xFF19120D),
    accentBrass: Color(0xFFF0BE73),
    statusOk: Color(0xFF74B88E),
    statusWarn: Color(0xFFE6A856),
    statusErr: Color(0xFFF07D6D),
    borderHairline: Color(0x29E8D7BC),
    borderControl: Color(0xFF887663),
    selectionFill: Color(0x47E8A955),
    hoverTint: Color(0x14E8D7BC),
    scrim: Color(0x8F0D0906),
    windowBorder: Color(0xFF3D2F24),
    codeBg: Color(0xFF201914),
  );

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
    defaultSyntaxThemeId,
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

  static final List<BistreThemePreset> presets =
      List<BistreThemePreset>.unmodifiable(<BistreThemePreset>[
        const BistreThemePreset(id: 'day', theme: BistreThemeData.warmSepia),
        BistreThemePreset(
          id: 'blue_cream',
          theme: BistreThemeData._p(
            false,
            'FFEFEEE3,FFE6E5D8,FFF8F7EF,FF1D2230,FF4A4F5C,FF595D66,FF2A4A9E,'
            'FFFFFDF8,FF234C96,FF1F543B,FF73540A,FFA2211A,2E4A4F5C,FF6E7178,'
            '382A4A9E,141D2230,521D2230,FFD4D3C2,FFE4E3D9',
          ),
        ),
        BistreThemePreset(
          id: 'night_blue',
          theme: BistreThemeData._p(
            true,
            'FF12151C,FF0E1117,FF191D26,FFE6E4D8,FFA9ACB3,FF959AA6,FF8FA6E8,'
            'FF12151C,FFD4B25A,FF74C29A,FFD4B25A,FFF0857A,38A9ACB3,FF6B717D,'
            '428FA6E8,14E6E4D8,8F090B10,FF2C3240,FF151820',
          ),
        ),
        BistreThemePreset(
          id: 'warm_ivory',
          theme: BistreThemeData._p(
            false,
            'FFF8F7F4,FFEFECE6,FFFFFFFF,FF1E1B18,FF5A524C,FF675F58,FF7A5216,'
            'FFFFFDF8,FF7E5316,FF275A3C,FF7E4B0C,FFA02626,2E5A524C,FF807972,'
            '389E6B24,121E1B18,521E1B18,FFE2DDD5,FFEDECEA',
          ),
        ),
        BistreThemePreset(
          id: 'deep_sepia',
          theme: BistreThemeData._p(
            false,
            'FFEADBC0,FFDECBA8,FFF3E7D0,FF1F160F,FF4B3828,FF564332,FF7C2D1A,'
            'FFFFFDF8,FF64400C,FF1F4B31,FF6B3D08,FF8A1E12,33523F2E,FF715D47,'
            '3D9E6B24,141F160F,521F160F,FFC4AE88,FFDFD1B7',
          ),
        ),
        const BistreThemePreset(id: 'night', theme: BistreThemeData.warmDark),
        BistreThemePreset(
          id: 'pure_black',
          theme: BistreThemeData._p(
            true,
            'FF0A0908,FF12100E,FF181512,FFE5DDD0,FFB3A48E,FF9B8D79,FFD48448,'
            'FF0A0908,FFCFA054,FF74B88E,FFE0A450,FFEE7463,2EE5DDD0,FF7A7062,'
            '47C97A3E,14E5DDD0,A6000000,FF2E2822,FF11100F',
          ),
        ),
        BistreThemePreset(
          id: 'clean_paper',
          theme: BistreThemeData._p(
            false,
            'FFF7F7F5,FFEFEFED,FFFFFFFF,FF18181B,FF52525B,FF61616A,FF4F46E5,'
            'FFFFFFFF,FF086960,FF1B6140,FF824A0B,FFB42318,2618181B,FF7D7D85,'
            '334F46E5,1018181B,5218181B,FFE4E4E0,FFECECEA',
          ),
        ),
        BistreThemePreset(
          id: 'dark_slate',
          theme: BistreThemeData._p(
            true,
            'FF0E0F12,FF131519,FF17191E,FFECECEE,FFA0A6B2,FF8F96A3,FF8B97F2,'
            'FF0E0F12,FF38BDF8,FF6EE7B7,FFFBBF24,FFF87171,2EECECEE,FF707784,'
            '425E6AD2,14ECECEE,99060709,FF2A2E37,FF151619',
          ),
        ),
      ]);

  static BistreThemePreset? tryById(String id) =>
      presets.where((p) => p.id == id).firstOrNull;

  static bool isDarkFor(String themeId, {required bool systemIsDark}) =>
      themeId == 'system'
      ? systemIsDark
      : (tryById(themeId)?.theme.isDark ?? systemIsDark);

  static String activePresetId(String themeId, {required bool isDark}) =>
      tryById(themeId)?.id ?? (isDark ? 'night' : 'day');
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
    );
  }

  final String id;
  final Color background, base, comment, string, keyword, typeOrNumber;

  static final BistreSyntaxPalette sepiaWarm = BistreSyntaxPalette._p(
    'sepia_warm',
    'FFF6F1E6,FF2B241D,FF695E4F,FF2A6F4E,FFA83625,FF7C4F19',
  );
  static final BistreSyntaxPalette githubLight = BistreSyntaxPalette._p(
    'github_light',
    'FFF6F8FA,FF1F2328,FF5C656F,FF0A3069,FFCF222E,FF0550AE',
  );
  static final BistreSyntaxPalette espressoAmber = BistreSyntaxPalette._p(
    'espresso_amber',
    'FF1E1915,FFEDE4D4,FF968978,FF7CC494,FFE8865C,FFE0B45A',
  );
  static final BistreSyntaxPalette slateDark = BistreSyntaxPalette._p(
    'slate_dark',
    'FF141820,FFE6EDF3,FF8B949E,FFA5D6FF,FFFF7B72,FF79C0FF',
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
    final solved = BistreContrast.solveSyntaxTokens(
      surface.toARGB32(),
      base.toARGB32(),
      comment.toARGB32(),
      string.toARGB32(),
      keyword.toARGB32(),
      typeOrNumber.toARGB32(),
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
    );
  }
}

class BistreTheme extends InheritedWidget {
  const BistreTheme({super.key, required this.data, required super.child});

  final BistreThemeData data;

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
