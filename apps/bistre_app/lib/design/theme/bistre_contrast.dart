import 'dart:math' as math;

import 'bistre_oklch.dart';
import 'bistre_theme_overrides.dart';

export 'bistre_theme_overrides.dart';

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

  /// Distinct WCAG-checked, zero-red archival light/dark ARGB colors keyed by context breakdown segment kind.
  static const Map<String, (int, int)> contextSegmentPalette =
      <String, (int, int)>{
        'messages': (0xFF2F5275, 0xFF89B5DF),
        'system_prompt': (0xFF5E4466, 0xFFC6A6CF),
        'built_in_tools': (0xFF765018, 0xFFDFB878),
        'mcp_tools': (0xFF1E5E55, 0xFF7EC5B9),
        'project_instructions': (0xFF3D4C6E, 0xFF99AED6),
        'workspace_instructions': (0xFF5E3A20, 0xFFD9A97E),
        'workspace_rules': (0xFF7C4A1E, 0xFFDFAB79),
        'skills_index': (0xFF4E5B24, 0xFFB4C57D),
        'loaded_skills': (0xFF285E41, 0xFF8DCBA4),
        'saved_memory': (0xFF66415E, 0xFFCC9DC2),
        'attachments': (0xFF25596D, 0xFF83BCD2),
        'draft': (0xFF6E5620, 0xFFD9C280),
        'deferred_mcp_tools': (0xFF4D555E, 0xFFA8B1BC),
      };

  static int contextSegmentArgb(String kind, {required bool isDark}) {
    final pair = contextSegmentPalette[kind] ?? (0xFF4D555E, 0xFFA8B1BC);
    return isDark ? pair.$2 : pair.$1;
  }

  /// Distinct WCAG-checked, zero-red archival light/dark ARGB colors keyed by storage footprint category.
  static const Map<String, (int, int)> storageSegmentPalette =
      <String, (int, int)>{
        'database': (0xFF57351C, 0xFFE5B583),
        'attachments': (0xFF1E5E55, 0xFF7EC5B9),
        'cache': (0xFF765018, 0xFFDFB878),
        'other': (0xFF5E4466, 0xFFC6A6CF),
      };

  static int storageSegmentArgb(String kind, {required bool isDark}) {
    final pair = storageSegmentPalette[kind] ?? (0xFF475569, 0xFFA8B3C2);
    return isDark ? pair.$2 : pair.$1;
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

  /// Solves a single syntax token ARGB color so it reaches >= [minRatio] on [bgArgb]
  /// and caps dark-mode halation at `|Lc| <= 90.0` while preserving `>= [minRatio]`.
  static int solveSyntaxToken(int bgArgb, int fgArgb, {double minRatio = 4.5}) {
    final dark = isDarkBackground(bgArgb);
    final surfaces = <int>[bgArgb];
    final solved = ensureContrast(
      fgArgb,
      surfaces,
      towardArgb: dark ? 0xFFFFFFFF : 0xFF000000,
      minRatio: minRatio,
    );
    if (!dark) return solved;
    final capped = capDarkHalation(solved, bgArgb, surfaces, minApcaLc: 45.0);
    return contrastRatio(capped, bgArgb) >= minRatio ? capped : solved;
  }

  /// Solves 5 syntax token ARGB colors so each reaches >= [minRatio] on [bgArgb]
  /// and caps dark-mode halation at `|Lc| <= 90.0`.
  static (int, int, int, int, int) solveSyntaxTokens(
    int bgArgb,
    int base,
    int comment,
    int string,
    int keyword,
    int typeOrNumber, {
    double minRatio = 4.5,
  }) {
    int s(int c) => solveSyntaxToken(bgArgb, c, minRatio: minRatio);
    return (s(base), s(comment), s(string), s(keyword), s(typeOrNumber));
  }

  /// Caps dark-mode primary ink against [bgCanvas] to `|Lc| <= maxApcaLc` (anti-halation)
  /// while keeping `|Lc| >= minApcaLc` across every surface in [surfaces].
  static int capDarkHalation(
    int fgArgb,
    int bgCanvas,
    List<int> surfaces, {
    double maxApcaLc = 90.0,
    double minApcaLc = 75.0,
  }) {
    if (apcaAbsLc(fgArgb, bgCanvas) <= maxApcaLc) return fgArgb;
    final src = BistreOklch.fromArgb(fgArgb);
    final bg = BistreOklch.fromArgb(bgCanvas);
    var lo = bg.l;
    var hi = src.l;
    var best = fgArgb;
    for (var step = 0; step < 16; step++) {
      final mid = (lo + hi) * 0.5;
      final cand = BistreOklch(mid, src.c, src.h).toArgb();
      final canvasLc = apcaAbsLc(cand, bgCanvas);
      final minLc = minApcaAcross(cand, surfaces);
      if (canvasLc > maxApcaLc) {
        hi = mid;
      } else if (minLc < minApcaLc) {
        lo = mid;
      } else {
        best = cand;
        lo = mid;
      }
    }
    return best;
  }

  /// Solves ink, accent, status, hairline, control-border, selection, hover, and scrim ARGB tokens.
  static BistreSolvedThemeTokens solveThemeTokens({
    required bool isDark,
    required bool highContrast,
    required bool isCustomAccent,
    required bool hasCustomSurface,
    required int bgCanvas,
    required int bgSurface,
    required int bgElevated,
    required int baseHoverTint,
    required int baseScrim,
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
    var pri = ensureContrast(
      inkPrimary,
      baseSurfaces,
      towardArgb: toward,
      minRatio: highContrast ? 7.5 : 7.0,
      minApcaLc: 75.0,
    );
    if (isDark && !highContrast) {
      pri = capDarkHalation(pri, bgCanvas, baseSurfaces);
    }
    final hover = highContrast
        ? alphaBlend(
            ((isDark ? 0x24 : 0x1C) << 24) | (pri & 0x00FFFFFF),
            bgSurface,
          )
        : (hasCustomSurface
              ? ((0x14 << 24) | (pri & 0x00FFFFFF))
              : baseHoverTint);
    final surfaces = <int>[...baseSurfaces, alphaBlend(hover, bgSurface)];
    if (highContrast) {
      pri = ensureContrast(
        pri,
        surfaces,
        towardArgb: toward,
        minRatio: 7.5,
        minApcaLc: 75.0,
      );
    }
    int solve(int c, {double? minRatio, double minApcaLc = 0.0}) =>
        ensureContrast(
          c,
          surfaces,
          towardArgb: toward,
          minRatio: minRatio ?? minInk,
          minApcaLc: minApcaLc,
        );
    final wax = solve(accentWax, minApcaLc: 60.0);
    final brass = isCustomAccent
        ? deriveSecondaryAccent(wax, surfaces, isDark: isDark, minRatio: minInk)
        : solve(accentBrass, minApcaLc: 60.0);
    final selectionFill = highContrast
        ? alphaBlend(
            ((isDark ? 0x38 : 0x42) << 24) | (brass & 0x00FFFFFF),
            isDark ? bgCanvas : bgSurface,
          )
        : (((isDark ? 0x3D : 0x38) << 24) | (brass & 0x00FFFFFF));
    final scrim = highContrast
        ? (isDark ? 0xFF000000 : (pri | 0xFF000000))
        : (hasCustomSurface
              ? (isDark ? 0x990A0908 : ((0x52 << 24) | (pri & 0x00FFFFFF)))
              : baseScrim);
    final borderSurfaces = highContrast ? surfaces : baseSurfaces;
    final solvedHairline = highContrast
        ? ensureBorderContrast(borderHairline, borderSurfaces, isDark: isDark)
        : borderHairline;
    final solvedControl = ensureBorderContrast(
      borderControl,
      borderSurfaces,
      isDark: isDark,
      minRatio: highContrast ? 7.0 : 3.0,
    );
    return (
      inkPrimary: pri,
      inkSecondary: solve(
        inkSecondary,
        minRatio: highContrast ? 7.0 : 5.5,
        minApcaLc: 60.0,
      ),
      inkMuted: solve(inkMuted, minApcaLc: 45.0),
      accentWax: wax,
      onAccentWax: bestOnFill(wax, minRatio: highContrast ? 7.0 : 4.5),
      accentBrass: brass,
      statusOk: solve(statusOk, minApcaLc: 60.0),
      statusWarn: solve(statusWarn, minApcaLc: 60.0),
      statusErr: solve(statusErr, minApcaLc: 60.0),
      borderHairline: solvedHairline,
      borderControl: solvedControl,
      selectionFill: selectionFill,
      hoverTint: hover,
      scrim: scrim,
    );
  }

  /// Resolves an interactive control hover/press border ARGB color, staying fully
  /// opaque (`alpha == 0xFF`) with high contrast when [reducedEffects] is enabled.
  static int resolveHoverBorder({
    required int inkPrimary,
    required int inkSecondary,
    required bool isDark,
    required bool reducedEffects,
  }) => reducedEffects
      ? (inkPrimary | 0xFF000000)
      : (((isDark ? 0x8C : 0x73) << 24) | (inkSecondary & 0x00FFFFFF));

  /// Derives a distinct secondary accent (`accentBrass`) from a custom user hex accent
  /// in OKLCH space and guarantees WCAG 2.2 AA and APCA readability across [surfaces].
  static int deriveSecondaryAccent(
    int primaryArgb,
    List<int> surfaces, {
    required bool isDark,
    double minRatio = 4.5,
    double minApcaLc = 60.0,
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
      minApcaLc: minApcaLc,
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
