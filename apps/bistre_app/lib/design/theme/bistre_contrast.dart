import 'dart:math' as math;

import 'package:flutter/foundation.dart' show immutable;

/// Pure integer-ARGB WCAG 2.1 contrast and custom-accent helper (zero Flutter UI dependency).
abstract final class BistreContrast {
  static double _linearize(int channel) {
    final s = channel / 255.0;
    return s <= 0.04045
        ? s / 12.92
        : math.pow((s + 0.055) / 1.055, 2.4).toDouble();
  }

  /// WCAG 2.1 relative luminance in `0.0..1.0`.
  static double relativeLuminance(int argb) {
    final r = _linearize((argb >> 16) & 0xFF);
    final g = _linearize((argb >> 8) & 0xFF);
    final b = _linearize(argb & 0xFF);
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

  /// Picks high-contrast ink on filled accent pills (`>= 4.5:1`), preferring warm ivory/ink.
  static int bestOnFill(int bgArgb) {
    const warmIvory = 0xFFFFFDF8;
    const warmInk = 0xFF19120D;
    const white = 0xFFFFFFFF;
    const black = 0xFF000000;
    final lightRatio = contrastRatio(warmIvory, bgArgb);
    final darkRatio = contrastRatio(warmInk, bgArgb);
    if (lightRatio >= darkRatio) {
      return lightRatio >= 4.5 ? warmIvory : white;
    }
    return darkRatio >= 4.5 ? warmInk : black;
  }

  /// Minimum WCAG 2.1 contrast ratio of [fgArgb] across all [surfaces].
  static double minContrastAcross(int fgArgb, List<int> surfaces) {
    var worst = 21.0;
    for (final bg in surfaces) {
      final c = contrastRatio(fgArgb, bg);
      if (c < worst) worst = c;
    }
    return worst;
  }

  /// Nudges [fgArgb] toward [towardArgb] (white for dark themes, black for light themes)
  /// via binary search until it reaches [minRatio] across every surface in [surfaces].
  static int ensureContrast(
    int fgArgb,
    List<int> surfaces, {
    required int towardArgb,
    double minRatio = 4.5,
  }) {
    if (surfaces.isEmpty || minContrastAcross(fgArgb, surfaces) >= minRatio) {
      return fgArgb;
    }
    var lo = 0.0;
    var hi = 1.0;
    var best = towardArgb;
    for (var step = 0; step < 14; step++) {
      final mid = (lo + hi) * 0.5;
      final cand = lerpArgb(fgArgb, towardArgb, mid);
      if (minContrastAcross(cand, surfaces) >= minRatio) {
        best = cand;
        hi = mid;
      } else {
        lo = mid;
      }
    }
    return best;
  }

  /// Derives a distinct secondary accent (`accentBrass`) from a custom user hex accent
  /// by gently shifting lightness/warmth and guaranteeing WCAG 2.1 AA across [surfaces].
  static int deriveSecondaryAccent(
    int primaryArgb,
    List<int> surfaces, {
    required bool isDark,
    double minRatio = 4.5,
  }) {
    final r = (primaryArgb >> 16) & 0xFF;
    final g = (primaryArgb >> 8) & 0xFF;
    final b = primaryArgb & 0xFF;
    // Gentle warm/cool hue rotation (~24 deg channel shift) keeping perceptual harmony.
    final sr = ((r * 0.84 + g * 0.14 + b * 0.02) + (isDark ? 18 : -14))
        .round()
        .clamp(0, 255);
    final sg = ((r * 0.04 + g * 0.86 + b * 0.14) + (isDark ? 12 : -8))
        .round()
        .clamp(0, 255);
    final sb = ((r * 0.12 + g * 0.02 + b * 0.82) + (isDark ? 24 : -18))
        .round()
        .clamp(0, 255);
    final shifted = (0xFF << 24) | (sr << 16) | (sg << 8) | sb;
    return ensureContrast(
      shifted,
      surfaces,
      towardArgb: isDark ? 0xFFFFFFFF : 0xFF000000,
      minRatio: minRatio,
    );
  }

  /// Derives a hue-harmonized code-card surface directly from [bgCanvas] and [bgSurface].
  static int deriveCodeSurface(
    int bgCanvas,
    int bgSurface, {
    required bool isDark,
  }) => isDark
      ? lerpArgb(bgCanvas, bgSurface, 0.55)
      : lerpArgb(bgCanvas, bgSurface, 0.45);

  /// Parses `#RRGGBB` / `RRGGBB` into an opaque ARGB int, or `null` if invalid.
  static int? tryParseHexArgb(String raw) {
    final cleaned = raw.trim().replaceFirst('#', '');
    if (cleaned.length != 6) return null;
    final rgb = int.tryParse(cleaned, radix: 16);
    return rgb == null ? null : (0xFF000000 | rgb);
  }
}

/// Optional per-surface custom `#RRGGBB` theme token overrides persisted in `settings.ui_prefs`.
@immutable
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

  final String? bgCanvas, bgSurface, bgElevated;
  final String? inkPrimary, inkSecondary, inkMuted;
  final String? accentWax, accentBrass, borderHairline;
  final String? statusOk, statusWarn, statusErr;
  final bool autoContrast;

  bool get isEmpty =>
      bgCanvas == null &&
      bgSurface == null &&
      bgElevated == null &&
      inkPrimary == null &&
      inkSecondary == null &&
      inkMuted == null &&
      accentWax == null &&
      accentBrass == null &&
      borderHairline == null &&
      statusOk == null &&
      statusWarn == null &&
      statusErr == null;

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

  BistreCustomThemeOverrides withToken(String key, String? rawHex) {
    final clean = (rawHex == null || rawHex.trim().isEmpty)
        ? null
        : rawHex.trim().toUpperCase();
    return BistreCustomThemeOverrides(
      bgCanvas: key == 'bgCanvas' ? clean : bgCanvas,
      bgSurface: key == 'bgSurface' ? clean : bgSurface,
      bgElevated: key == 'bgElevated' ? clean : bgElevated,
      inkPrimary: key == 'inkPrimary' ? clean : inkPrimary,
      inkSecondary: key == 'inkSecondary' ? clean : inkSecondary,
      inkMuted: key == 'inkMuted' ? clean : inkMuted,
      accentWax: key == 'accentWax' ? clean : accentWax,
      accentBrass: key == 'accentBrass' ? clean : accentBrass,
      borderHairline: key == 'borderHairline' ? clean : borderHairline,
      statusOk: key == 'statusOk' ? clean : statusOk,
      statusWarn: key == 'statusWarn' ? clean : statusWarn,
      statusErr: key == 'statusErr' ? clean : statusErr,
      autoContrast: autoContrast,
    );
  }

  BistreCustomThemeOverrides copyWithAutoContrast(bool value) =>
      BistreCustomThemeOverrides(
        bgCanvas: bgCanvas,
        bgSurface: bgSurface,
        bgElevated: bgElevated,
        inkPrimary: inkPrimary,
        inkSecondary: inkSecondary,
        inkMuted: inkMuted,
        accentWax: accentWax,
        accentBrass: accentBrass,
        borderHairline: borderHairline,
        statusOk: statusOk,
        statusWarn: statusWarn,
        statusErr: statusErr,
        autoContrast: value,
      );

  Map<String, Object?> toJson() => <String, Object?>{
    if (bgCanvas != null) 'bgCanvas': bgCanvas,
    if (bgSurface != null) 'bgSurface': bgSurface,
    if (bgElevated != null) 'bgElevated': bgElevated,
    if (inkPrimary != null) 'inkPrimary': inkPrimary,
    if (inkSecondary != null) 'inkSecondary': inkSecondary,
    if (inkMuted != null) 'inkMuted': inkMuted,
    if (accentWax != null) 'accentWax': accentWax,
    if (accentBrass != null) 'accentBrass': accentBrass,
    if (borderHairline != null) 'borderHairline': borderHairline,
    if (statusOk != null) 'statusOk': statusOk,
    if (statusWarn != null) 'statusWarn': statusWarn,
    if (statusErr != null) 'statusErr': statusErr,
    'autoContrast': autoContrast,
  };

  static BistreCustomThemeOverrides fromJson(Object? raw) {
    if (raw is! Map<String, Object?>) return empty;
    String? hex(String k) {
      final v = raw[k];
      if (v is! String) return null;
      return BistreContrast.tryParseHexArgb(v) == null
          ? null
          : v.trim().toUpperCase();
    }

    return BistreCustomThemeOverrides(
      bgCanvas: hex('bgCanvas'),
      bgSurface: hex('bgSurface'),
      bgElevated: hex('bgElevated'),
      inkPrimary: hex('inkPrimary'),
      inkSecondary: hex('inkSecondary'),
      inkMuted: hex('inkMuted'),
      accentWax: hex('accentWax'),
      accentBrass: hex('accentBrass'),
      borderHairline: hex('borderHairline'),
      statusOk: hex('statusOk'),
      statusWarn: hex('statusWarn'),
      statusErr: hex('statusErr'),
      autoContrast: raw['autoContrast'] as bool? ?? true,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is BistreCustomThemeOverrides &&
          other.bgCanvas == bgCanvas &&
          other.bgSurface == bgSurface &&
          other.bgElevated == bgElevated &&
          other.inkPrimary == inkPrimary &&
          other.inkSecondary == inkSecondary &&
          other.inkMuted == inkMuted &&
          other.accentWax == accentWax &&
          other.accentBrass == accentBrass &&
          other.borderHairline == borderHairline &&
          other.statusOk == statusOk &&
          other.statusWarn == statusWarn &&
          other.statusErr == statusErr &&
          other.autoContrast == autoContrast);

  @override
  int get hashCode => Object.hash(
    bgCanvas,
    bgSurface,
    bgElevated,
    inkPrimary,
    inkSecondary,
    inkMuted,
    accentWax,
    accentBrass,
    borderHairline,
    statusOk,
    statusWarn,
    statusErr,
    autoContrast,
  );
}
