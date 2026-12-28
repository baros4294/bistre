import 'dart:math' as math;

import 'bistre_oklch.dart';

/// Pure Dart (`dart:math` only, zero Flutter dependency) integer-ARGB perceptual
/// OKLCH, APCA-W3 Lc, and WCAG 2.2 contrast and token-solving engine.
abstract final class BistreContrast {
  /// WCAG 2.1 relative luminance in `0.0..1.0`.
  static double relativeLuminance(int argb) {
    final r = BistreOklch.srgbChannelToLinear((argb >> 16) & 0xFF);
    final g = BistreOklch.srgbChannelToLinear((argb >> 8) & 0xFF);
    final b = BistreOklch.srgbChannelToLinear(argb & 0xFF);
    return 0.2126 * r + 0.7152 * g + 0.0722 * b;
  }

  /// WCAG 2.1 contrast ratio (`1.0..21.0`) between two opaque ARGB colors.
  static double contrastRatio(int a, int b) {
    final la = relativeLuminance(a);
    final lb = relativeLuminance(b);
    final hi = math.max(la, lb);
    final lo = math.min(la, lb);
    return (hi + 0.05) / (lo + 0.05);
  }

  static double _apcaLuminance(int argb) {
    final r = ((argb >> 16) & 0xFF) / 255.0;
    final g = ((argb >> 8) & 0xFF) / 255.0;
    final b = (argb & 0xFF) / 255.0;
    final y =
        0.2126729 * math.pow(r, 2.4).toDouble() +
        0.7151522 * math.pow(g, 2.4).toDouble() +
        0.0721750 * math.pow(b, 2.4).toDouble();
    if (y <= 0.0) return 0.0;
    return y >= 0.022 ? y : y + math.pow(0.022 - y, 1.414).toDouble();
  }

  /// Polarity-aware APCA-W3 (0.0.98G-4g) `Lc` (`+` dark text on light bg,
  /// `-` light text on dark bg; range `-108..+106`).
  static double apcaContrast(int textArgb, int bgArgb) {
    final yt = _apcaLuminance(textArgb);
    final yb = _apcaLuminance(bgArgb);
    if ((yb - yt).abs() < 0.0005) return 0.0;
    if (yb > yt) {
      final sapc =
          (math.pow(yb, 0.56).toDouble() - math.pow(yt, 0.57).toDouble()) *
          1.14;
      return sapc < 0.1 ? 0.0 : (sapc - 0.027) * 100.0;
    }
    final sapc =
        (math.pow(yb, 0.65).toDouble() - math.pow(yt, 0.62).toDouble()) * 1.14;
    return sapc > -0.1 ? 0.0 : (sapc + 0.027) * 100.0;
  }

  /// Absolute APCA `|Lc|` magnitude (`0..108`) for body readability verification.
  static double apcaAbsLc(int textArgb, int bgArgb) =>
      apcaContrast(textArgb, bgArgb).abs();

  /// Minimum absolute APCA `|Lc|` of [textArgb] across all [surfaces].
  static double minApcaAcross(int textArgb, List<int> surfaces) {
    var worst = 108.0;
    for (final bg in surfaces) {
      final lc = apcaAbsLc(textArgb, bg);
      if (lc < worst) worst = lc;
    }
    return worst;
  }

  /// True when [bgArgb] is dark enough that light ink provides higher WCAG contrast.
  /// Midpoint `0.179` equals `sqrt(1.05 * 0.05) - 0.05` (exact black/white contrast tie).
  static bool isDarkBackground(int bgArgb) => relativeLuminance(bgArgb) < 0.179;

  /// Composites translucent [fgArgb] over opaque [bgArgb].
  static int alphaBlend(int fgArgb, int bgArgb) {
    final a = ((fgArgb >> 24) & 0xFF) / 255.0;
    if (a >= 1.0) return fgArgb | 0xFF000000;
    if (a <= 0.0) return bgArgb | 0xFF000000;
    int ch(int shift) =>
        (((fgArgb >> shift) & 0xFF) * a +
                ((bgArgb >> shift) & 0xFF) * (1.0 - a))
            .round()
            .clamp(0, 255);
    return (0xFF << 24) | (ch(16) << 16) | (ch(8) << 8) | ch(0);
  }

  /// Distinct WCAG-checked, zero-red light/dark ARGB colors keyed by context breakdown segment kind.
  static const Map<String, (int, int)> contextSegmentPalette =
      <String, (int, int)>{
        'messages': (0xFF1D4ED8, 0xFF60A5FA),
        'system_prompt': (0xFF6D28D9, 0xFFB084FC),
        'built_in_tools': (0xFF755200, 0xFFF59E0B),
        'mcp_tools': (0xFF0B5F58, 0xFF2DD4BF),
        'project_instructions': (0xFF1A2E7A, 0xFF8C96FA),
        'workspace_instructions': (0xFF5E3A20, 0xFFD9A066),
        'workspace_rules': (0xFF9F3704, 0xFFFB923C),
        'skills_index': (0xFF4A5C04, 0xFFA3E635),
        'loaded_skills': (0xFF126330, 0xFF4ADE80),
        'saved_memory': (0xFF86198F, 0xFFE879F9),
        'attachments': (0xFF025A8C, 0xFF38BDF8),
        'draft': (0xFF4A1888, 0xFFFDE047),
        'deferred_mcp_tools': (0xFF273449, 0xFF94A3B8),
        'reserve': (0xFF5A5652, 0xFFCBC6C0),
      };

  static int contextSegmentArgb(String kind, {required bool isDark}) {
    final pair = contextSegmentPalette[kind] ?? (0xFF475569, 0xFFA8B3C2);
    return isDark ? pair.$2 : pair.$1;
  }

  /// Distinct WCAG-checked, zero-red light/dark ARGB colors keyed by storage footprint category.
  /// Spaced across blue, teal, amber, and violet hues so adjacent segments stay clearly legible.
  static const Map<String, (int, int)> storageSegmentPalette =
      <String, (int, int)>{
        'database': (0xFF1D4ED8, 0xFF60A5FA),
        'attachments': (0xFF0B5F58, 0xFF2DD4BF),
        'cache': (0xFF8A5A00, 0xFFF59E0B),
        'other': (0xFF6D28D9, 0xFFB084FC),
      };

  static int storageSegmentArgb(String kind, {required bool isDark}) {
    final pair = storageSegmentPalette[kind] ?? (0xFF475569, 0xFFA8B3C2);
    return isDark ? pair.$2 : pair.$1;
  }

  /// Linear RGB blend of opaque [a] toward [b] by [t] in `0.0..1.0`.
  static int lerpArgb(int a, int b, double t) {
    final ct = t.clamp(0.0, 1.0);
    int ch(int shift) =>
        (((a >> shift) & 0xFF) +
                (((b >> shift) & 0xFF) - ((a >> shift) & 0xFF)) * ct)
            .round()
            .clamp(0, 255);
    return (0xFF << 24) | (ch(16) << 16) | (ch(8) << 8) | ch(0);
  }

  /// Picks high-contrast ink for filled accent controls (`>= minRatio`).
  /// Prefers warm off-white or dark brown ink and falls back to pure white or black only if needed.
  static int bestOnFill(int bgArgb, {double minRatio = 4.5}) {
    const warmIvory = 0xFFFCFAF7;
    const crispWhite = 0xFFFFFFFF;
    const warmInk = 0xFF161411;
    const black = 0xFF000000;
    final lightRatio = contrastRatio(warmIvory, bgArgb);
    final darkRatio = contrastRatio(warmInk, bgArgb);
    if (lightRatio >= darkRatio) {
      return lightRatio >= minRatio ? warmIvory : crispWhite;
    }
    return darkRatio >= minRatio ? warmInk : black;
  }

  /// Minimum WCAG 2.2 contrast ratio of [fgArgb] across all [surfaces].
  static double minContrastAcross(int fgArgb, List<int> surfaces) {
    var worst = 21.0;
    for (final bg in surfaces) {
      final c = contrastRatio(fgArgb, bg);
      if (c < worst) worst = c;
    }
    return worst;
  }

  /// Adjusts [fgArgb] toward [towardArgb] in perceptual OKLCH space until it reaches
  /// [minRatio] (and optional [minApcaLc]) across every surface in [surfaces], preserving
  /// hue and gamut-clamped chroma.
  static int ensureContrast(
    int fgArgb,
    List<int> surfaces, {
    required int towardArgb,
    double minRatio = 4.5,
    double minApcaLc = 0.0,
  }) {
    bool passes(int cand) =>
        minContrastAcross(cand, surfaces) >= minRatio &&
        (minApcaLc <= 0.0 || minApcaAcross(cand, surfaces) >= minApcaLc);
    if (surfaces.isEmpty || passes(fgArgb)) {
      return fgArgb;
    }
    final isPole = towardArgb == 0xFFFFFFFF || towardArgb == 0xFF000000;
    final src = BistreOklch.fromArgb(fgArgb);
    final dst = BistreOklch.fromArgb(towardArgb);
    final targetL = towardArgb == 0xFFFFFFFF ? 1.0 : 0.0;
    var lo = 0.0;
    var hi = 1.0;
    var best = towardArgb;
    for (var step = 0; step < 16; step++) {
      final mid = (lo + hi) * 0.5;
      final cand = isPole
          ? BistreOklch(
              src.l + (targetL - src.l) * mid,
              src.c * (1.0 - mid * 0.25),
              src.h,
            ).toArgb()
          : BistreOklch.lerp(src, dst, mid).toArgb();
      if (passes(cand)) {
        best = cand;
        hi = mid;
      } else {
        lo = mid;
      }
    }
    return best;
  }

  /// Derives an opaque interactive control border meeting WCAG 1.4.11 (`>= minRatio`).
  static int ensureBorderContrast(
    int borderArgb,
    List<int> surfaces, {
    required bool isDark,
    double minRatio = 3.0,
  }) {
    final seed = ((borderArgb >> 24) & 0xFF) < 0xFF && surfaces.isNotEmpty
        ? alphaBlend(borderArgb, surfaces.first)
        : (borderArgb | 0xFF000000);
    return ensureContrast(
      seed,
      surfaces,
      towardArgb: isDark ? 0xFFFFFFFF : 0xFF000000,
      minRatio: minRatio,
    );
  }

  /// Solves a single syntax token ARGB color so it reaches >= [minRatio] on [bgArgb].
  static int solveSyntaxToken(
    int bgArgb,
    int fgArgb, {
    double minRatio = 4.5,
  }) => ensureContrast(
    fgArgb,
    <int>[bgArgb],
    towardArgb: isDarkBackground(bgArgb) ? 0xFFFFFFFF : 0xFF000000,
    minRatio: minRatio,
  );

  /// Solves 5 syntax token ARGB colors so each reaches >= [minRatio] on [bgArgb].
  static (int, int, int, int, int) solveSyntaxTokens(
    int bgArgb,
    int base,
    int comment,
    int string,
    int keyword,
    int typeOrNumber, {
    double minRatio = 4.5,
  }) {
    final toward = isDarkBackground(bgArgb) ? 0xFFFFFFFF : 0xFF000000;
    final surfaces = <int>[bgArgb];
    int s(int c) =>
        ensureContrast(c, surfaces, towardArgb: toward, minRatio: minRatio);
    return (s(base), s(comment), s(string), s(keyword), s(typeOrNumber));
  }

  /// Solves ink, accent, status, hairline, and control-border ARGB tokens across 4 surfaces.
  static ({
    int inkPrimary,
    int inkSecondary,
    int inkMuted,
    int accentWax,
    int onAccentWax,
    int accentBrass,
    int statusOk,
    int statusWarn,
    int statusErr,
    int borderHairline,
    int borderControl,
    int hoverTint,
  })
  solveThemeTokens({
    required bool isDark,
    required bool highContrast,
    required bool isCustomAccent,
    required bool hasCustomSurface,
    required int bgCanvas,
    required int bgSurface,
    required int bgElevated,
    required int baseHoverTint,
    required int inkPrimary,
    required int inkSecondary,
    required int inkMuted,
    required int accentWax,
    required int accentBrass,
    required int statusOk,
    required int statusWarn,
    required int statusErr,
    required int borderHairline,
    required int borderControl,
  }) {
    final toward = isDark ? 0xFFFFFFFF : 0xFF000000;
    final minInk = highContrast ? 7.0 : 4.5;
    final baseSurfaces = <int>[bgCanvas, bgSurface, bgElevated];
    final pri = ensureContrast(
      inkPrimary,
      baseSurfaces,
      towardArgb: toward,
      minRatio: highContrast ? 7.5 : 7.0,
      minApcaLc: highContrast ? 75.0 : 60.0,
    );
    final hover = highContrast
        ? (((isDark ? 0x24 : 0x1C) << 24) | (pri & 0x00FFFFFF))
        : (hasCustomSurface
              ? ((0x14 << 24) | (pri & 0x00FFFFFF))
              : baseHoverTint);
    final surfaces = <int>[...baseSurfaces, alphaBlend(hover, bgSurface)];
    int solve(int c, [double? min]) => ensureContrast(
      c,
      surfaces,
      towardArgb: toward,
      minRatio: min ?? minInk,
    );
    final wax = solve(accentWax);
    final brass = isCustomAccent
        ? deriveSecondaryAccent(wax, surfaces, isDark: isDark, minRatio: minInk)
        : solve(accentBrass);
    final solvedHairline = highContrast
        ? ensureBorderContrast(borderHairline, baseSurfaces, isDark: isDark)
        : borderHairline;
    final solvedControl = ensureBorderContrast(
      borderControl,
      baseSurfaces,
      isDark: isDark,
      minRatio: highContrast ? 7.0 : 3.0,
    );
    return (
      inkPrimary: pri,
      inkSecondary: solve(inkSecondary, highContrast ? 7.0 : 5.5),
      inkMuted: solve(inkMuted),
      accentWax: wax,
      onAccentWax: bestOnFill(wax, minRatio: highContrast ? 7.0 : 4.5),
      accentBrass: brass,
      statusOk: solve(statusOk),
      statusWarn: solve(statusWarn),
      statusErr: solve(statusErr),
      borderHairline: solvedHairline,
      borderControl: solvedControl,
      hoverTint: hover,
    );
  }

  /// Derives a distinct secondary accent (`accentBrass`) from a custom user hex accent
  /// in OKLCH space and guarantees WCAG 2.2 AA readability across [surfaces].
  static int deriveSecondaryAccent(
    int primaryArgb,
    List<int> surfaces, {
    required bool isDark,
    double minRatio = 4.5,
  }) {
    final base = BistreOklch.fromArgb(primaryArgb);
    final nextHue = (base.h + 22.0) % 360.0;
    final nextChroma = math.min(base.c * 0.92, isDark ? 0.095 : 0.098);
    final nextLight = isDark
        ? (base.l + 0.055).clamp(0.74, 0.86)
        : (base.l + 0.050).clamp(0.36, 0.48);
    final shifted = BistreOklch(nextLight, nextChroma, nextHue).toArgb();
    return ensureContrast(
      shifted,
      surfaces,
      towardArgb: isDark ? 0xFFFFFFFF : 0xFF000000,
      minRatio: minRatio,
    );
  }

  /// Computes an opaque pressed/hovered fill from [fillArgb] by shifting OKLCH lightness
  /// away from [onFillArgb] while guaranteeing at least [minRatio] WCAG contrast (W3C G18).
  static int opaqueStateFill(
    int fillArgb, {
    required int onFillArgb,
    double amount = 0.14,
    double minRatio = 4.5,
  }) {
    final pole = isDarkBackground(onFillArgb) ? 0xFFFFFFFF : 0xFF000000;
    final src = BistreOklch.fromArgb(fillArgb | 0xFF000000);
    final deltaL = isDarkBackground(onFillArgb)
        ? amount * 0.45
        : -amount * 0.45;
    final shifted = src.withLightness(src.l + deltaL).toArgb();
    return ensureContrast(
      shifted,
      <int>[onFillArgb | 0xFF000000],
      towardArgb: pole,
      minRatio: minRatio,
    );
  }

  /// Derives a darker code-block surface in OKLCH (`delta L ~ -0.025`).
  static int deriveCodeSurface(
    int bgCanvas,
    int bgSurface, {
    required bool isDark,
  }) {
    final canvas = BistreOklch.fromArgb(bgCanvas);
    final surface = BistreOklch.fromArgb(bgSurface);
    final mid = BistreOklch.lerp(canvas, surface, 0.45);
    final targetL = isDark
        ? math.max(0.14, canvas.l - 0.026)
        : math.max(0.80, math.min(canvas.l, surface.l) - 0.024);
    return BistreOklch(targetL, math.min(mid.c, 0.036), mid.h).toArgb();
  }

  /// Parses `#RRGGBB` / `RRGGBB` into an opaque ARGB int, or `null` if invalid.
  static int? tryParseHexArgb(String raw) {
    final cleaned = raw.trim().replaceFirst('#', '');
    if (cleaned.length != 6) return null;
    final rgb = int.tryParse(cleaned, radix: 16);
    return rgb == null ? null : (0xFF000000 | rgb);
  }
}

/// Optional per-surface custom `#RRGGBB` theme token overrides persisted in `settings.ui_prefs`.
class BistreCustomThemeOverrides {
  const BistreCustomThemeOverrides({
    this.bgCanvas,
    this.bgSurface,
    this.bgElevated,
    this.inkPrimary,
    this.inkSecondary,
    this.inkMuted,
    this.accentWax,
    this.accentBrass,
    this.borderHairline,
    this.statusOk,
    this.statusWarn,
    this.statusErr,
    this.autoContrast = true,
  });

  static const BistreCustomThemeOverrides empty = BistreCustomThemeOverrides();
  static final List<String> keys = List<String>.unmodifiable(
    'bgCanvas,bgSurface,bgElevated,inkPrimary,inkSecondary,inkMuted,'
            'accentWax,accentBrass,borderHairline,statusOk,statusWarn,statusErr'
        .split(','),
  );

  final String? bgCanvas, bgSurface, bgElevated, inkPrimary, inkSecondary;
  final String? inkMuted, accentWax, accentBrass, borderHairline, statusOk;
  final String? statusWarn, statusErr;
  final bool autoContrast;

  bool get isEmpty => keys.every((k) => token(k) == null);

  String? token(String key) => switch (key) {
    'bgCanvas' => bgCanvas,
    'bgSurface' => bgSurface,
    'bgElevated' => bgElevated,
    'inkPrimary' => inkPrimary,
    'inkSecondary' => inkSecondary,
    'inkMuted' => inkMuted,
    'accentWax' => accentWax,
    'accentBrass' => accentBrass,
    'borderHairline' => borderHairline,
    'statusOk' => statusOk,
    'statusWarn' => statusWarn,
    'statusErr' => statusErr,
    _ => null,
  };

  static BistreCustomThemeOverrides _build(
    String? Function(String) pick,
    bool autoContrast,
  ) => BistreCustomThemeOverrides(
    bgCanvas: pick('bgCanvas'),
    bgSurface: pick('bgSurface'),
    bgElevated: pick('bgElevated'),
    inkPrimary: pick('inkPrimary'),
    inkSecondary: pick('inkSecondary'),
    inkMuted: pick('inkMuted'),
    accentWax: pick('accentWax'),
    accentBrass: pick('accentBrass'),
    borderHairline: pick('borderHairline'),
    statusOk: pick('statusOk'),
    statusWarn: pick('statusWarn'),
    statusErr: pick('statusErr'),
    autoContrast: autoContrast,
  );

  BistreCustomThemeOverrides withToken(String key, String? rawHex) {
    final clean = (rawHex == null || rawHex.trim().isEmpty)
        ? null
        : rawHex.trim().toUpperCase();
    return _build((k) => k == key ? clean : token(k), autoContrast);
  }

  BistreCustomThemeOverrides copyWithAutoContrast(bool value) =>
      _build(token, value);

  Map<String, Object?> toWireMap() => <String, Object?>{
    for (final k in keys)
      if (token(k) case final v?) k: v,
    'autoContrast': autoContrast,
  };

  static BistreCustomThemeOverrides fromWireMap(Object? raw) {
    if (raw is! Map<String, Object?>) return empty;
    String? hex(String k) {
      final v = raw[k];
      return v is String && BistreContrast.tryParseHexArgb(v) != null
          ? v.trim().toUpperCase()
          : null;
    }

    return _build(hex, raw['autoContrast'] as bool? ?? true);
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is BistreCustomThemeOverrides &&
          other.autoContrast == autoContrast &&
          keys.every((k) => other.token(k) == token(k)));

  @override
  int get hashCode =>
      Object.hashAll(<Object?>[for (final k in keys) token(k), autoContrast]);
}
