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
      dayPrimary: Color(0xFFA83625),
      dayBrass: Color(0xFF8B5014),
      nightPrimary: Color(0xFFE06350),
      nightBrass: Color(0xFFE8A955),
    ),
    BistreAccentOption(
      id: 'brass',
      dayPrimary: Color(0xFF8B5014),
      dayBrass: Color(0xFF9C5D18),
      nightPrimary: Color(0xFFE5A44D),
      nightBrass: Color(0xFFF0BE73),
    ),
    BistreAccentOption(
      id: 'pine',
      dayPrimary: Color(0xFF255C40),
      dayBrass: Color(0xFF2E6E4D),
      nightPrimary: Color(0xFF6BC295),
      nightBrass: Color(0xFF85D1A8),
    ),
    BistreAccentOption(
      id: 'cobalt',
      dayPrimary: Color(0xFF264E86),
      dayBrass: Color(0xFF3262A3),
      nightPrimary: Color(0xFF77A8E8),
      nightBrass: Color(0xFF93BCEF),
    ),
    BistreAccentOption(
      id: 'plum',
      dayPrimary: Color(0xFF6B325E),
      dayBrass: Color(0xFF7D3E6E),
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
    final cleaned = raw.trim().replaceFirst('#', '');
    if (cleaned.length != 6) return null;
    final parsed = int.tryParse(cleaned, radix: 16);
    if (parsed == null) return null;
    return Color(0xFF000000 | parsed);
  }

  /// `onFillInk`: selects warm ivory or dark ink on filled accent pills enforcing WCAG >= 4.5.
  static Color highContrastInkOn(Color bg) =>
      Color(BistreContrast.bestOnFill(bg.toARGB32()));

  /// WCAG 2.1 contrast ratio between two opaque colors.
  static double contrastRatio(Color a, Color b) =>
      BistreContrast.contrastRatio(a.toARGB32(), b.toARGB32());

  /// `readableInk`: nudges [ink] toward [toward] until it meets [minRatio] across
  /// every surface in [surfaces] (`docs/design.md` §2, 4-surface auto-contrast).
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
    required this.selectionFill,
    required this.hoverTint,
    required this.scrim,
    required this.windowBorder,
    this.typography = BistreTypographyConfig.defaults,
    this.reducedEffects = false,
    this.syntaxThemeId = '',
    this.defaultSyntaxThemeId = '',
    this.codeBg,
  });

  final bool isDark;
  final Color bgCanvas;
  final Color bgSurface;
  final Color bgElevated;
  final Color inkPrimary;
  final Color inkSecondary;
  final Color inkMuted;
  final Color accentWax;
  final Color onAccentWax;
  final Color accentBrass;
  final Color statusOk;
  final Color statusWarn;
  final Color statusErr;
  final Color borderHairline;
  final Color selectionFill;
  final Color hoverTint;
  final Color scrim;
  final Color windowBorder;
  final BistreTypographyConfig typography;

  /// Low-memory mode: overlay drop shadows are skipped (`docs/design.md` §8).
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

    if (customTheme.autoContrast) {
      final toward = effectiveDark ? 0xFFFFFFFF : 0xFF000000;
      final minInkRatio = highContrast ? 7.0 : 4.5;
      final minPriRatio = highContrast ? 7.5 : 7.0;
      final baseSurfaces = <int>[
        bgCanvas.toARGB32(),
        bgSurface.toARGB32(),
        bgElevated.toARGB32(),
      ];
      final inkPrimaryArgb = BistreContrast.ensureContrast(
        (customTheme.inkPrimary != null || customCanvas == null)
            ? rawInkPrimary.toARGB32()
            : (effectiveDark ? warmDark.inkPrimary : warmSepia.inkPrimary)
                  .toARGB32(),
        baseSurfaces,
        towardArgb: toward,
        minRatio: minPriRatio,
      );
      final inkPrimary = Color(inkPrimaryArgb);
      final hoverTint = hasCustomSurface
          ? inkPrimary.withValues(alpha: 0.08)
          : base.hoverTint;
      final hoverComposite = BistreContrast.alphaBlend(
        hoverTint.toARGB32(),
        bgSurface.toARGB32(),
      );
      final surfaces = <int>[...baseSurfaces, hoverComposite];

      int ensure(Color c, {double? min}) => BistreContrast.ensureContrast(
        c.toARGB32(),
        surfaces,
        towardArgb: toward,
        minRatio: min ?? minInkRatio,
      );

      final inkSecondary = Color(
        ensure(
          customTheme.inkSecondary != null || customCanvas == null
              ? rawInkSecondary
              : (effectiveDark
                    ? warmDark.inkSecondary
                    : warmSepia.inkSecondary),
          min: highContrast ? 7.0 : 5.5,
        ),
      );
      final inkMuted = Color(
        ensure(
          customTheme.inkMuted != null || customCanvas == null
              ? rawInkMuted
              : (effectiveDark ? warmDark.inkMuted : warmSepia.inkMuted),
        ),
      );
      final accentWaxArgb = ensure(primaryAccent);
      final accentWax = Color(accentWaxArgb);
      final onAccentWax = Color(BistreContrast.bestOnFill(accentWaxArgb));
      final accentBrass = Color(
        isCustomAccent
            ? BistreContrast.deriveSecondaryAccent(
                accentWaxArgb,
                surfaces,
                isDark: effectiveDark,
                minRatio: minInkRatio,
              )
            : ensure(brassAccent),
      );
      final statusOk = Color(ensure(rawStatusOk));
      final statusWarn = Color(ensure(rawStatusWarn));
      final statusErr = Color(ensure(rawStatusErr));
      final codeBg = base.codeBg != null && customCanvas == null
          ? base.codeBg!
          : Color(
              BistreContrast.deriveCodeSurface(
                bgCanvas.toARGB32(),
                bgSurface.toARGB32(),
                isDark: effectiveDark,
              ),
            );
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
        selectionFill: accentBrass.withValues(
          alpha: effectiveDark ? 0.28 : 0.22,
        ),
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

    final hoverTint = hasCustomSurface
        ? rawInkPrimary.withValues(alpha: 0.08)
        : base.hoverTint;
    final scrim = customCanvas != null
        ? (effectiveDark
              ? const Color(0x8F0D0906)
              : rawInkPrimary.withValues(alpha: 0.32))
        : base.scrim;
    final windowBorder = customCanvas != null
        ? Color.lerp(bgCanvas, rawInkPrimary, effectiveDark ? 0.16 : 0.18)!
        : base.windowBorder;

    return BistreThemeData(
      isDark: effectiveDark,
      bgCanvas: bgCanvas,
      bgSurface: bgSurface,
      bgElevated: bgElevated,
      inkPrimary: rawInkPrimary,
      inkSecondary: rawInkSecondary,
      inkMuted: rawInkMuted,
      accentWax: primaryAccent,
      onAccentWax: BistreAccentOption.highContrastInkOn(primaryAccent),
      accentBrass: brassAccent,
      statusOk: rawStatusOk,
      statusWarn: rawStatusWarn,
      statusErr: rawStatusErr,
      borderHairline: borderHairline,
      selectionFill: brassAccent.withValues(alpha: effectiveDark ? 0.28 : 0.22),
      hoverTint: hoverTint,
      scrim: scrim,
      windowBorder: windowBorder,
      typography: typography,
      reducedEffects: effectiveReducedEffects,
      syntaxThemeId: syntaxThemeId,
      defaultSyntaxThemeId: defaultSyntaxId,
    );
  }

  static (bool, Color, Color)? _cardShadowKey;
  static List<BoxShadow> _cardShadowCache = const <BoxShadow>[];
  static (bool, Color, Color)? _floatShadowKey;
  static List<BoxShadow> _floatShadowCache = const <BoxShadow>[];

  /// Soft warm diffused shadow for elevated surfaces and tactile active controls (cached).
  List<BoxShadow> get cardShadow {
    if (reducedEffects) return const <BoxShadow>[];
    final key = (isDark, scrim, inkPrimary);
    if (_cardShadowKey == key) return _cardShadowCache;
    _cardShadowKey = key;
    return _cardShadowCache = List<BoxShadow>.unmodifiable(
      isDark
          ? <BoxShadow>[
              BoxShadow(
                color: scrim.withValues(alpha: 0.42),
                blurRadius: 8,
                offset: const Offset(0, 2),
              ),
            ]
          : <BoxShadow>[
              BoxShadow(
                color: inkPrimary.withValues(alpha: 0.06),
                blurRadius: 6,
                offset: const Offset(0, 1),
              ),
            ],
    );
  }

  /// Single-pass architectural shadow for floating composer, popovers, and drawers (cached).
  List<BoxShadow> get floatingShadow {
    if (reducedEffects) return const <BoxShadow>[];
    final key = (isDark, scrim, inkPrimary);
    if (_floatShadowKey == key) return _floatShadowCache;
    _floatShadowKey = key;
    return _floatShadowCache = List<BoxShadow>.unmodifiable(
      isDark
          ? <BoxShadow>[
              BoxShadow(
                color: scrim.withValues(alpha: 0.58),
                blurRadius: 16,
                offset: const Offset(0, 6),
              ),
            ]
          : <BoxShadow>[
              BoxShadow(
                color: inkPrimary.withValues(alpha: 0.10),
                blurRadius: 14,
                offset: const Offset(0, 5),
              ),
            ],
    );
  }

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
        accentBrass: Color(0xFF6F4810),
        statusOk: Color(0xFF1F4B31),
        statusWarn: Color(0xFF6B3D08),
        statusErr: Color(0xFF8A1E12),
        borderHairline: Color(0x33523F2E),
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
        accentBrass: Color(0xFF0A736A),
        statusOk: Color(0xFF1B6140),
        statusWarn: Color(0xFF824A0B),
        statusErr: Color(0xFFB42318),
        borderHairline: Color(0x2618181B),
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
    comment: Color(0xFF7B6F60),
    string: Color(0xFF2A6F4E),
    keyword: Color(0xFFA83625),
    typeOrNumber: Color(0xFF8C5A1E),
  );

  static const BistreSyntaxPalette githubLight = BistreSyntaxPalette(
    id: 'github_light',
    background: Color(0xFFF6F8FA),
    base: Color(0xFF1F2328),
    comment: Color(0xFF6E7781),
    string: Color(0xFF0A3069),
    keyword: Color(0xFFCF222E),
    typeOrNumber: Color(0xFF0550AE),
  );

  static const BistreSyntaxPalette espressoAmber = BistreSyntaxPalette(
    id: 'espresso_amber',
    background: Color(0xFF1E1915),
    base: Color(0xFFEDE4D4),
    comment: Color(0xFF8F8272),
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
