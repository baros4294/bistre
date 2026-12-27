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

  /// Distinct WCAG-checked light/dark ARGB colors keyed by context breakdown segment kind.
  static const Map<String, (int, int)> contextSegmentPalette =
      <String, (int, int)>{
        'messages': (0xFF2563EB, 0xFF60A5FA),
        'system_prompt': (0xFF7C3AED, 0xFFC084FC),
        'built_in_tools': (0xFFA16207, 0xFFF59E0B),
        'mcp_tools': (0xFF0F766E, 0xFF2DD4BF),
        'project_instructions': (0xFF1E3A8A, 0xFF818CF8),
        'workspace_instructions': (0xFFDC2626, 0xFFF87171),
        'workspace_rules': (0xFFC2410C, 0xFFFB923C),
        'skills_index': (0xFF657A0C, 0xFFA3E635),
        'loaded_skills': (0xFF15803D, 0xFF4ADE80),
        'saved_memory': (0xFFC026A3, 0xFFF472B6),
        'attachments': (0xFF0369A1, 0xFF38BDF8),
        'draft': (0xFF831843, 0xFFFDE047),
        'deferred_mcp_tools': (0xFF334155, 0xFF94A3B8),
        'reserve': (0xFF64748B, 0xFFCBD5E1),
      };

  static int contextSegmentArgb(String kind, {required bool isDark}) {
    final pair = contextSegmentPalette[kind] ?? (0xFF475569, 0xFFA8B3C2);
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

  /// Picks high-contrast ink on filled accent pills (`>= minRatio`), preferring warm ivory/ink.
  static int bestOnFill(int bgArgb, {double minRatio = 4.5}) {
    const warmIvory = 0xFFFFFDF8;
    const warmInk = 0xFF19120D;
    const white = 0xFFFFFFFF;
    const black = 0xFF000000;
    final lightRatio = contrastRatio(warmIvory, bgArgb);
    final darkRatio = contrastRatio(warmInk, bgArgb);
    if (lightRatio >= darkRatio) {
      return lightRatio >= minRatio ? warmIvory : white;
    }
    return darkRatio >= minRatio ? warmInk : black;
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

  static (double h, double s, double l) _argbToHsl(int argb) {
    final r = ((argb >> 16) & 0xFF) / 255.0;
    final g = ((argb >> 8) & 0xFF) / 255.0;
    final b = (argb & 0xFF) / 255.0;
    final maxC = math.max(r, math.max(g, b));
    final minC = math.min(r, math.min(g, b));
    final l = (maxC + minC) * 0.5;
    final d = maxC - minC;
    if (d == 0.0) return (0.0, 0.0, l);
    final s = d / (1.0 - (2.0 * l - 1.0).abs());
    final double h;
    if (maxC == r) {
      h = 60.0 * (((g - b) / d) % 6.0);
    } else if (maxC == g) {
      h = 60.0 * (((b - r) / d) + 2.0);
    } else {
      h = 60.0 * (((r - g) / d) + 4.0);
    }
    return (h < 0 ? h + 360.0 : h, s.clamp(0.0, 1.0), l.clamp(0.0, 1.0));
  }

  static int _hslToArgb(double h, double s, double l) {
    final c = (1.0 - (2.0 * l - 1.0).abs()) * s;
    final hPrime = (h % 360.0) / 60.0;
    final x = c * (1.0 - (hPrime % 2.0 - 1.0).abs());
    final m = l - c * 0.5;
    final (r1, g1, b1) = switch (hPrime.floor()) {
      0 => (c, x, 0.0),
      1 => (x, c, 0.0),
      2 => (0.0, c, x),
      3 => (0.0, x, c),
      4 => (x, 0.0, c),
      _ => (c, 0.0, x),
    };
    int ch(double v) => ((v + m) * 255.0).round().clamp(0, 255);
    return (0xFF << 24) | (ch(r1) << 16) | (ch(g1) << 8) | ch(b1);
  }

  /// Adjusts [fgArgb] toward [towardArgb] until it reaches [minRatio] across every surface
  /// in [surfaces], preserving hue and saturation via HSL lightness for white/black poles.
  static int ensureContrast(
    int fgArgb,
    List<int> surfaces, {
    required int towardArgb,
    double minRatio = 4.5,
  }) {
    if (surfaces.isEmpty || minContrastAcross(fgArgb, surfaces) >= minRatio) {
      return fgArgb;
    }
    final targetL = towardArgb == 0xFFFFFFFF
        ? 1.0
        : towardArgb == 0xFF000000
        ? 0.0
        : null;
    final hsl = targetL != null ? _argbToHsl(fgArgb) : null;
    var lo = 0.0;
    var hi = 1.0;
    var best = towardArgb;
    for (var step = 0; step < 14; step++) {
      final mid = (lo + hi) * 0.5;
      final cand = hsl != null
          ? _hslToArgb(hsl.$1, hsl.$2, hsl.$3 + (targetL! - hsl.$3) * mid)
          : lerpArgb(fgArgb, towardArgb, mid);
      if (minContrastAcross(cand, surfaces) >= minRatio) {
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
      minRatio: highContrast ? 4.5 : 3.0,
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
    int ch(double v) => v.round().clamp(0, 255);
    // Gentle warm/cool hue rotation (~24 deg channel shift) keeping perceptual harmony.
    final sr = ch(r * 0.84 + g * 0.14 + b * 0.02 + (isDark ? 18 : -14));
    final sg = ch(r * 0.04 + g * 0.86 + b * 0.14 + (isDark ? 12 : -8));
    final sb = ch(r * 0.12 + g * 0.02 + b * 0.82 + (isDark ? 24 : -18));
    final shifted = (0xFF << 24) | (sr << 16) | (sg << 8) | sb;
    return ensureContrast(
      shifted,
      surfaces,
      towardArgb: isDark ? 0xFFFFFFFF : 0xFF000000,
      minRatio: minRatio,
    );
  }

  /// Computes an opaque pressed/hovered fill from [fillArgb] that visibly shifts luminance
  /// away from [onFillArgb] while guaranteeing at least [minRatio] WCAG contrast (W3C G18).
  static int opaqueStateFill(
    int fillArgb, {
    required int onFillArgb,
    double amount = 0.14,
    double minRatio = 4.5,
  }) {
    final pole = isDarkBackground(onFillArgb) ? 0xFFFFFFFF : 0xFF000000;
    final shifted = lerpArgb(fillArgb | 0xFF000000, pole, amount);
    return ensureContrast(
      shifted,
      <int>[onFillArgb | 0xFF000000],
      towardArgb: pole,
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
