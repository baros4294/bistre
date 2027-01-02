import 'package:flutter/widgets.dart';

import '../../platform/host_memory.dart' show BoundedByteLruCache;
import 'bistre_theme.dart';

/// Parses a comma-separated list of 8-digit hex ARGB strings into [Color] values.
List<Color> parseHexColorCsv(String csv) => <Color>[
  for (final part in csv.split(',')) Color(int.parse(part, radix: 16)),
];

Color? _optHex(String? hex) =>
    hex == null ? null : BistreAccentOption.tryParseHex(hex);

(Color primary, Color brass, bool isCustom) _resolveAccents({
  required BistreThemeData base,
  required bool effectiveDark,
  required String accentPreset,
  required String customAccentHex,
  required BistreCustomThemeOverrides ct,
}) {
  final customAccent = accentPreset == 'custom'
      ? BistreAccentOption.tryParseHex(customAccentHex)
      : null;
  var isCustom = customAccent != null;
  final opt = accentPreset != 'preset' && accentPreset != 'custom'
      ? BistreAccentOption.byId(accentPreset)
      : null;
  var primary =
      customAccent ??
      (opt == null
          ? base.accentWax
          : (effectiveDark ? opt.nightPrimary : opt.dayPrimary));
  var brass =
      customAccent ??
      (opt == null
          ? base.accentBrass
          : (effectiveDark ? opt.nightBrass : opt.dayBrass));
  if (_optHex(ct.accentWax) case final wax?) {
    primary = brass = wax;
    isCustom = true;
  }
  if (_optHex(ct.accentBrass) case final b?) {
    brass = b;
    isCustom = false;
  }
  return (primary, brass, isCustom);
}

BistreSolvedThemeTokens? _solveThemeIfNeeded(
  BistreThemeData base,
  BistreCustomThemeOverrides ct,
  bool effectiveDark,
  bool highContrast,
  bool isCustomAccent,
  bool hasCustomSurface,
  Color? customCanvas,
  (Color canvas, Color surface, Color elevated) bg,
  (Color primary, Color brass) accents,
  (Color hairline, Color control) borders,
) {
  if (!ct.autoContrast && !highContrast) return null;
  final fb = effectiveDark
      ? BistreThemeData.warmDark
      : BistreThemeData.warmSepia;
  int pick(String? hex, Color baseCol, Color alt) =>
      (_optHex(hex) ?? (customCanvas == null ? baseCol : alt)).toARGB32();
  return BistreContrast.solveThemeTokens(
    isDark: effectiveDark,
    highContrast: highContrast,
    isCustomAccent: isCustomAccent,
    hasCustomSurface: hasCustomSurface,
    bgCanvas: bg.$1.toARGB32(),
    bgSurface: bg.$2.toARGB32(),
    bgElevated: bg.$3.toARGB32(),
    baseHoverTint: base.hoverTint.toARGB32(),
    baseScrim: base.scrim.toARGB32(),
    inkPrimary: pick(ct.inkPrimary, base.inkPrimary, fb.inkPrimary),
    inkSecondary: pick(ct.inkSecondary, base.inkSecondary, fb.inkSecondary),
    inkMuted: pick(ct.inkMuted, base.inkMuted, fb.inkMuted),
    accentWax: accents.$1.toARGB32(),
    accentBrass: accents.$2.toARGB32(),
    statusOk: pick(ct.statusOk, base.statusOk, fb.statusOk),
    statusWarn: pick(ct.statusWarn, base.statusWarn, fb.statusWarn),
    statusErr: pick(ct.statusErr, base.statusErr, fb.statusErr),
    borderHairline: borders.$1.toARGB32(),
    borderControl: borders.$2.toARGB32(),
  );
}

typedef _ThemeResolveKey = (
  bool,
  String,
  String,
  String,
  BistreTypographyConfig,
  bool,
  String,
  BistreCustomThemeOverrides,
  bool,
);

final BoundedByteLruCache<_ThemeResolveKey, BistreThemeData>
_resolvedThemeCache = BoundedByteLruCache<_ThemeResolveKey, BistreThemeData>(
  name: 'resolved_theme',
  maxEntries: 8,
  maxBytes: 8 * 1024,
);

/// Resolves a complete [BistreThemeData] from preset, accent, typography, and overrides.
BistreThemeData resolveBistreThemeData({
  required bool isDark,
  required String themeId,
  required String accentPreset,
  required String customAccentHex,
  required BistreTypographyConfig typography,
  required bool reducedEffects,
  required String syntaxThemeId,
  required BistreCustomThemeOverrides customTheme,
  required bool highContrast,
}) {
  final canonicalThemeId = BistreThemePreset.activePresetId(
    themeId,
    isDark: isDark,
  );
  final cacheKey = (
    isDark,
    canonicalThemeId,
    accentPreset,
    customAccentHex,
    typography,
    reducedEffects,
    syntaxThemeId,
    customTheme,
    highContrast,
  );
  if (_resolvedThemeCache.get(cacheKey) case final cached?) return cached;
  final base = BistreThemePreset.tryById(canonicalThemeId)!.theme;
  final ct = customTheme;
  final customCanvas = _optHex(ct.bgCanvas);
  final bgCanvas = customCanvas ?? base.bgCanvas;
  final bgSurface = _optHex(ct.bgSurface) ?? base.bgSurface;
  final bgElevated = _optHex(ct.bgElevated) ?? base.bgElevated;
  final effectiveDark = customCanvas != null
      ? BistreContrast.isDarkBackground(customCanvas.toARGB32())
      : base.isDark;
  final (primaryAccent, brassAccent, isCustomAccent) = _resolveAccents(
    base: base,
    effectiveDark: effectiveDark,
    accentPreset: accentPreset,
    customAccentHex: customAccentHex,
    ct: ct,
  );
  final fb = effectiveDark
      ? BistreThemeData.warmDark
      : BistreThemeData.warmSepia;
  Color raw(String? hex, Color fallback) => _optHex(hex) ?? fallback;
  final rawHairline = raw(ct.borderHairline, base.borderHairline);
  final rawControl = customCanvas == null
      ? base.borderControl
      : fb.borderControl;
  final hasCustomSurface = customCanvas != null || ct.inkPrimary != null;
  final solved = _solveThemeIfNeeded(
    base,
    ct,
    effectiveDark,
    highContrast,
    isCustomAccent,
    hasCustomSurface,
    customCanvas,
    (bgCanvas, bgSurface, bgElevated),
    (primaryAccent, brassAccent),
    (rawHairline, rawControl),
  );
  Color tok(int? argb, Color fallback) => argb == null ? fallback : Color(argb);
  Color pickTok(int? argb, String? hex, Color fallback) =>
      tok(argb, raw(hex, fallback));
  final inkPrimary = pickTok(
    solved?.inkPrimary,
    ct.inkPrimary,
    base.inkPrimary,
  );
  final accentBrass = tok(solved?.accentBrass, brassAccent);
  final resolved = BistreThemeData(
    isDark: effectiveDark,
    bgCanvas: bgCanvas,
    bgSurface: bgSurface,
    bgElevated: bgElevated,
    inkPrimary: inkPrimary,
    inkSecondary: pickTok(
      solved?.inkSecondary,
      ct.inkSecondary,
      base.inkSecondary,
    ),
    inkMuted: pickTok(solved?.inkMuted, ct.inkMuted, base.inkMuted),
    accentWax: tok(solved?.accentWax, primaryAccent),
    onAccentWax: solved == null
        ? BistreAccentOption.highContrastInkOn(primaryAccent)
        : Color(solved.onAccentWax),
    accentBrass: accentBrass,
    statusOk: pickTok(solved?.statusOk, ct.statusOk, base.statusOk),
    statusWarn: pickTok(solved?.statusWarn, ct.statusWarn, base.statusWarn),
    statusErr: pickTok(solved?.statusErr, ct.statusErr, base.statusErr),
    borderHairline: tok(solved?.borderHairline, rawHairline),
    borderControl: tok(solved?.borderControl, rawControl),
    selectionFill: highContrast && solved != null
        ? Color(solved.selectionFill)
        : accentBrass.withValues(alpha: effectiveDark ? 0.24 : 0.22),
    hoverTint: solved != null
        ? Color(solved.hoverTint)
        : (hasCustomSurface
              ? inkPrimary.withValues(alpha: 0.08)
              : base.hoverTint),
    scrim: highContrast && solved != null
        ? Color(solved.scrim)
        : (customCanvas != null
              ? (effectiveDark
                    ? const Color(0x990A0908)
                    : inkPrimary.withValues(alpha: 0.32))
              : base.scrim),
    windowBorder: customCanvas != null
        ? Color.lerp(bgCanvas, inkPrimary, effectiveDark ? 0.16 : 0.18)!
        : base.windowBorder,
    typography: typography,
    reducedEffects: reducedEffects || highContrast,
    syntaxThemeId: syntaxThemeId,
    codeBg: base.codeBg != null && customCanvas == null
        ? base.codeBg
        : (solved == null
              ? null
              : Color(
                  BistreContrast.deriveCodeSurface(
                    bgCanvas.toARGB32(),
                    bgSurface.toARGB32(),
                    isDark: effectiveDark,
                  ),
                )),
  );
  _resolvedThemeCache.put(cacheKey, resolved, bytes: 512);
  return resolved;
}

/// HSV and OKLCH color-space helper and gradient stop provider for [BistreColorPicker].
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

  static final Map<(int, int), Color> _oklchShiftCache = <(int, int), Color>{};

  /// Perceptually shifts [color] lightness in OKLCH space by [deltaL] while
  /// preserving alpha and caching results by `(argb, quantizedDelta)` so paint
  /// paths do zero per-frame OKLCH gamut searches.
  static Color shiftOklchLightness(Color color, double deltaL) {
    final argb = color.toARGB32();
    final qDelta = (deltaL * 1000.0).round();
    final key = (argb, qDelta);
    if (_oklchShiftCache[key] case final cached?) return cached;
    final shifted = BistreOklch.shiftArgbLightness(argb, qDelta / 1000.0);
    final result = Color((argb & 0xFF000000) | (shifted & 0x00FFFFFF));
    if (_oklchShiftCache.length >= 256) _oklchShiftCache.clear();
    return _oklchShiftCache[key] = result;
  }

  static List<Color> oklchLightnessRampColors(
    double chroma,
    double hue, {
    int stops = 9,
  }) => <Color>[
    for (var i = 0; i < stops; i++)
      Color(BistreOklch(i / (stops - 1), chroma, hue).toArgb()),
  ];

  static final List<Color> _hueSpectrum = List<Color>.unmodifiable(<Color>[
    for (final h in const <double>[0, 60, 120, 180, 240, 300, 360])
      HSVColor.fromAHSV(1.0, h, 1.0, 1.0).toColor(),
  ]);

  static List<Color> hueSpectrumColors() => _hueSpectrum;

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
    final c = parseHexColorCsv(hex);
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

  static const BistreSyntaxPalette sepiaWarm = BistreSyntaxPalette(
    id: 'sepia_warm',
    background: Color(0xFFF0EDE8),
    base: Color(0xFF1C1814),
    comment: Color(0xFF59524C),
    string: Color(0xFF1F5D3C),
    keyword: Color(0xFF74421B),
    typeOrNumber: Color(0xFF6F430C),
    function: Color(0xFF23497C),
  );
  static final BistreSyntaxPalette githubLight = BistreSyntaxPalette._p(
    'github_light',
    'FFF6F8FA,FF1F2328,FF57606A,FF0A3069,FF8A4F10,FF0550AE,FF6639BA',
  );
  static const BistreSyntaxPalette espressoAmber = BistreSyntaxPalette(
    id: 'espresso_amber',
    background: Color(0xFF141312),
    base: Color(0xFFE6E1DB),
    comment: Color(0xFFB9B3AB),
    string: Color(0xFF8DCBA4),
    keyword: Color(0xFFE5B583),
    typeOrNumber: Color(0xFFE5BC80),
    function: Color(0xFF88B8E6),
  );
  static final BistreSyntaxPalette slateDark = BistreSyntaxPalette._p(
    'slate_dark',
    'FF141820,FFE6EDF3,FFACB6C1,FFA5D6FF,FFE0B078,FF79C0FF,FFD2A8FF',
  );

  static BistreSyntaxPalette forId(String id, {required bool isDark}) =>
      switch (id) {
        'sepia_warm' => sepiaWarm,
        'github_light' => githubLight,
        'espresso_amber' => espressoAmber,
        'slate_dark' => slateDark,
        _ => isDark ? espressoAmber : sepiaWarm,
      };

  static final BoundedByteLruCache<(String, int, double), BistreSyntaxPalette>
  _resolvedCache =
      BoundedByteLruCache<(String, int, double), BistreSyntaxPalette>(
        name: 'syntax_palette',
        maxEntries: 16,
        maxBytes: 8 * 1024,
      );

  /// Returns a palette whose tokens all satisfy WCAG >= [minRatio] on [surface].
  BistreSyntaxPalette resolvedOn(Color surface, {double minRatio = 4.5}) {
    final bg = surface.toARGB32();
    final key = (id, bg, minRatio);
    if (_resolvedCache.get(key) case final cached?) return cached;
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
    final palette = BistreSyntaxPalette(
      id: id,
      background: surface,
      base: Color(solved.$1),
      comment: Color(solved.$2),
      string: Color(solved.$3),
      keyword: Color(solved.$4),
      typeOrNumber: Color(solved.$5),
      function: Color(fn),
    );
    _resolvedCache.put(key, palette, bytes: 192);
    return palette;
  }
}
