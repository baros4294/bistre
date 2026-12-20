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

  final String id;
  final Color dayPrimary;
  final Color dayBrass;
  final Color nightPrimary;
  final Color nightBrass;

  static const List<BistreAccentOption> presets = <BistreAccentOption>[
    BistreAccentOption(
      id: 'wax',
      dayPrimary: Color(0xFF8B281A),
      dayBrass: Color(0xFF6F3F0D),
      nightPrimary: Color(0xFFE8725F),
      nightBrass: Color(0xFFE8A955),
    ),
    BistreAccentOption(
      id: 'brass',
      dayPrimary: Color(0xFF6F3F0D),
      dayBrass: Color(0xFF683B0B),
      nightPrimary: Color(0xFFE5A44D),
      nightBrass: Color(0xFFF0BE73),
    ),
    BistreAccentOption(
      id: 'pine',
      dayPrimary: Color(0xFF1C4E35),
      dayBrass: Color(0xFF1F5339),
      nightPrimary: Color(0xFF6BC295),
      nightBrass: Color(0xFF85D1A8),
    ),
    BistreAccentOption(
      id: 'cobalt',
      dayPrimary: Color(0xFF1F4275),
      dayBrass: Color(0xFF21467B),
      nightPrimary: Color(0xFF77A8E8),
      nightBrass: Color(0xFF93BCEF),
    ),
    BistreAccentOption(
      id: 'plum',
      dayPrimary: Color(0xFF632D57),
      dayBrass: Color(0xFF68305B),
      nightPrimary: Color(0xFFD68CC5),
      nightBrass: Color(0xFFE3A6D5),
    ),
  ];

  static BistreAccentOption byId(String id) {
    for (final p in presets) {
      if (p.id == id) return p;
    }
    return presets.first;
  }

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

    final defaultSyntaxId = preset?.id == 'dark_slate' ? 'slate_dark' : '';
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
    borderHairline: Color(0x2E6B4B32), // #6B4B32 @ 18%
    borderControl: Color(0xFF836F5B),
    selectionFill: Color(0x42DA8F3D), // #DA8F3D @ 26%
    hoverTint: Color(0x146B4B32), // #6B4B32 @ 8%
    scrim: Color(0x5224160E), // #24160E @ 32%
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
    borderHairline: Color(0x29E8D7BC), // #E8D7BC @ 16%
    borderControl: Color(0xFF887663),
    selectionFill: Color(0x47E8A955), // #E8A955 @ 28%
    hoverTint: Color(0x14E8D7BC), // #E8D7BC @ 8%
    scrim: Color(0x8F0D0906), // #0D0906 @ 56%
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

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is BistreThemeData &&
          other.isDark == isDark &&
          other.bgCanvas == bgCanvas &&
          other.bgSurface == bgSurface &&
          other.bgElevated == bgElevated &&
          other.inkPrimary == inkPrimary &&
          other.inkSecondary == inkSecondary &&
          other.inkMuted == inkMuted &&
          other.accentWax == accentWax &&
          other.onAccentWax == onAccentWax &&
          other.accentBrass == accentBrass &&
          other.statusOk == statusOk &&
          other.statusWarn == statusWarn &&
          other.statusErr == statusErr &&
          other.borderHairline == borderHairline &&
          other.borderControl == borderControl &&
          other.selectionFill == selectionFill &&
          other.hoverTint == hoverTint &&
          other.scrim == scrim &&
          other.windowBorder == windowBorder &&
          other.typography == typography &&
          other.reducedEffects == reducedEffects &&
          other.syntaxThemeId == syntaxThemeId &&
          other.defaultSyntaxThemeId == defaultSyntaxThemeId &&
          other.codeBg == codeBg);

  @override
  int get hashCode => Object.hashAll(<Object?>[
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
  ]);
}

/// Curated color themes with plain everyday names and WCAG-verified contrast ratios.
/// everyday names and automatic 4-surface WCAG AA contrast via [BistreThemeData.resolve].
@immutable
class BistreThemePreset {
  const BistreThemePreset({required this.id, required this.theme});

  final String id;
  final BistreThemeData theme;

  static const List<BistreThemePreset> presets = <BistreThemePreset>[
    BistreThemePreset(id: 'day', theme: BistreThemeData.warmSepia),
    BistreThemePreset(
      id: 'blue_cream',
      theme: BistreThemeData(
        isDark: false,
        bgCanvas: Color(0xFFEFEEE3),
        bgSurface: Color(0xFFE6E5D8),
        bgElevated: Color(0xFFF8F7EF),
        inkPrimary: Color(0xFF1D2230),
        inkSecondary: Color(0xFF4A4F5C),
        inkMuted: Color(0xFF595D66),
        accentWax: Color(0xFF2A4A9E),
        onAccentWax: Color(0xFFFFFDF8),
        accentBrass: Color(0xFF234C96),
        statusOk: Color(0xFF1F543B),
        statusWarn: Color(0xFF73540A),
        statusErr: Color(0xFFA2211A),
        borderHairline: Color(0x2E4A4F5C),
        borderControl: Color(0xFF6E7178),
        selectionFill: Color(0x382A4A9E),
        hoverTint: Color(0x141D2230),
        scrim: Color(0x521D2230),
        windowBorder: Color(0xFFD4D3C2),
        codeBg: Color(0xFFE4E3D9),
      ),
    ),
    BistreThemePreset(
      id: 'night_blue',
      theme: BistreThemeData(
        isDark: true,
        bgCanvas: Color(0xFF12151C),
        bgSurface: Color(0xFF0E1117),
        bgElevated: Color(0xFF191D26),
        inkPrimary: Color(0xFFE6E4D8),
        inkSecondary: Color(0xFFA9ACB3),
        inkMuted: Color(0xFF959AA6),
        accentWax: Color(0xFF8FA6E8),
        onAccentWax: Color(0xFF12151C),
        accentBrass: Color(0xFFD4B25A),
        statusOk: Color(0xFF74C29A),
        statusWarn: Color(0xFFD4B25A),
        statusErr: Color(0xFFF0857A),
        borderHairline: Color(0x38A9ACB3),
        borderControl: Color(0xFF6B717D),
        selectionFill: Color(0x428FA6E8),
        hoverTint: Color(0x14E6E4D8),
        scrim: Color(0x8F090B10),
        windowBorder: Color(0xFF2C3240),
        codeBg: Color(0xFF151820),
      ),
    ),
    BistreThemePreset(
      id: 'warm_ivory',
      theme: BistreThemeData(
        isDark: false,
        bgCanvas: Color(0xFFF8F7F4),
        bgSurface: Color(0xFFEFECE6),
        bgElevated: Color(0xFFFFFFFF),
        inkPrimary: Color(0xFF1E1B18),
        inkSecondary: Color(0xFF5A524C),
        inkMuted: Color(0xFF675F58),
        accentWax: Color(0xFF7A5216),
        onAccentWax: Color(0xFFFFFDF8),
        accentBrass: Color(0xFF7E5316),
        statusOk: Color(0xFF275A3C),
        statusWarn: Color(0xFF7E4B0C),
        statusErr: Color(0xFFA02626),
        borderHairline: Color(0x2E5A524C),
        borderControl: Color(0xFF807972),
        selectionFill: Color(0x389E6B24),
        hoverTint: Color(0x121E1B18),
        scrim: Color(0x521E1B18),
        windowBorder: Color(0xFFE2DDD5),
        codeBg: Color(0xFFEDECEA),
      ),
    ),
    BistreThemePreset(
      id: 'deep_sepia',
      theme: BistreThemeData(
        isDark: false,
        bgCanvas: Color(0xFFEADBC0),
        bgSurface: Color(0xFFDECBA8),
        bgElevated: Color(0xFFF3E7D0),
        inkPrimary: Color(0xFF1F160F),
        inkSecondary: Color(0xFF4B3828),
        inkMuted: Color(0xFF564332),
        accentWax: Color(0xFF7C2D1A),
        onAccentWax: Color(0xFFFFFDF8),
        accentBrass: Color(0xFF64400C),
        statusOk: Color(0xFF1F4B31),
        statusWarn: Color(0xFF6B3D08),
        statusErr: Color(0xFF8A1E12),
        borderHairline: Color(0x33523F2E),
        borderControl: Color(0xFF715D47),
        selectionFill: Color(0x3D9E6B24),
        hoverTint: Color(0x141F160F),
        scrim: Color(0x521F160F),
        windowBorder: Color(0xFFC4AE88),
        codeBg: Color(0xFFDFD1B7),
      ),
    ),
    BistreThemePreset(id: 'night', theme: BistreThemeData.warmDark),
    BistreThemePreset(
      id: 'pure_black',
      theme: BistreThemeData(
        isDark: true,
        bgCanvas: Color(0xFF0A0908),
        bgSurface: Color(0xFF12100E),
        bgElevated: Color(0xFF181512),
        inkPrimary: Color(0xFFE5DDD0),
        inkSecondary: Color(0xFFB3A48E),
        inkMuted: Color(0xFF9B8D79),
        accentWax: Color(0xFFD48448),
        onAccentWax: Color(0xFF0A0908),
        accentBrass: Color(0xFFCFA054),
        statusOk: Color(0xFF74B88E),
        statusWarn: Color(0xFFE0A450),
        statusErr: Color(0xFFEE7463),
        borderHairline: Color(0x2EE5DDD0),
        borderControl: Color(0xFF7A7062),
        selectionFill: Color(0x47C97A3E),
        hoverTint: Color(0x14E5DDD0),
        scrim: Color(0xA6000000),
        windowBorder: Color(0xFF2E2822),
        codeBg: Color(0xFF11100F),
      ),
    ),
    BistreThemePreset(
      id: 'clean_paper',
      theme: BistreThemeData(
        isDark: false,
        bgCanvas: Color(0xFFF7F7F5),
        bgSurface: Color(0xFFEFEFED),
        bgElevated: Color(0xFFFFFFFF),
        inkPrimary: Color(0xFF18181B),
        inkSecondary: Color(0xFF52525B),
        inkMuted: Color(0xFF61616A),
        accentWax: Color(0xFF4F46E5),
        onAccentWax: Color(0xFFFFFFFF),
        accentBrass: Color(0xFF086960),
        statusOk: Color(0xFF1B6140),
        statusWarn: Color(0xFF824A0B),
        statusErr: Color(0xFFB42318),
        borderHairline: Color(0x2618181B),
        borderControl: Color(0xFF7D7D85),
        selectionFill: Color(0x334F46E5),
        hoverTint: Color(0x1018181B),
        scrim: Color(0x5218181B),
        windowBorder: Color(0xFFE4E4E0),
        codeBg: Color(0xFFECECEA),
      ),
    ),
    BistreThemePreset(
      id: 'dark_slate',
      theme: BistreThemeData(
        isDark: true,
        bgCanvas: Color(0xFF0E0F12),
        bgSurface: Color(0xFF131519),
        bgElevated: Color(0xFF17191E),
        inkPrimary: Color(0xFFECECEE),
        inkSecondary: Color(0xFFA0A6B2),
        inkMuted: Color(0xFF8F96A3),
        accentWax: Color(0xFF8B97F2),
        onAccentWax: Color(0xFF0E0F12),
        accentBrass: Color(0xFF38BDF8),
        statusOk: Color(0xFF6EE7B7),
        statusWarn: Color(0xFFFBBF24),
        statusErr: Color(0xFFF87171),
        borderHairline: Color(0x2EECECEE),
        borderControl: Color(0xFF707784),
        selectionFill: Color(0x425E6AD2),
        hoverTint: Color(0x14ECECEE),
        scrim: Color(0x99060709),
        windowBorder: Color(0xFF2A2E37),
        codeBg: Color(0xFF151619),
      ),
    ),
  ];

  static BistreThemePreset? tryById(String id) {
    for (final preset in presets) {
      if (preset.id == id) return preset;
    }
    return null;
  }

  static bool isDarkFor(String themeId, {required bool systemIsDark}) {
    if (themeId == 'system') return systemIsDark;
    if (themeId == 'night') return true;
    if (themeId == 'day') return false;
    return tryById(themeId)?.theme.isDark ?? systemIsDark;
  }

  static String activePresetId(String themeId, {required bool isDark}) {
    if (themeId == 'system') return isDark ? 'night' : 'day';
    return tryById(themeId)?.id ?? (isDark ? 'night' : 'day');
  }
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

  final String id;
  final Color background, base, comment, string, keyword, typeOrNumber;

  static const BistreSyntaxPalette sepiaWarm = BistreSyntaxPalette(
    id: 'sepia_warm',
    background: Color(0xFFF6F1E6),
    base: Color(0xFF2B241D),
    comment: Color(0xFF695E4F),
    string: Color(0xFF2A6F4E),
    keyword: Color(0xFFA83625),
    typeOrNumber: Color(0xFF7C4F19),
  );

  static const BistreSyntaxPalette githubLight = BistreSyntaxPalette(
    id: 'github_light',
    background: Color(0xFFF6F8FA),
    base: Color(0xFF1F2328),
    comment: Color(0xFF5C656F),
    string: Color(0xFF0A3069),
    keyword: Color(0xFFCF222E),
    typeOrNumber: Color(0xFF0550AE),
  );

  static const BistreSyntaxPalette espressoAmber = BistreSyntaxPalette(
    id: 'espresso_amber',
    background: Color(0xFF1E1915),
    base: Color(0xFFEDE4D4),
    comment: Color(0xFF968978),
    string: Color(0xFF7CC494),
    keyword: Color(0xFFE8865C),
    typeOrNumber: Color(0xFFE0B45A),
  );

  static const BistreSyntaxPalette slateDark = BistreSyntaxPalette(
    id: 'slate_dark',
    background: Color(0xFF141820),
    base: Color(0xFFE6EDF3),
    comment: Color(0xFF8B949E),
    string: Color(0xFFA5D6FF),
    keyword: Color(0xFFFF7B72),
    typeOrNumber: Color(0xFF79C0FF),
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
