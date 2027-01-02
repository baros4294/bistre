import 'dart:math' as math;

/// Perceptually uniform OKLCH color value (`l` in `0..1`, `c >= 0`, `h` in `0..360`).
///
/// Pure Dart (`dart:math` only, zero Flutter dependency). Uses Björn Ottosson's
/// Oklab matrices and binary-search sRGB gamut chroma clamping so tonal ramps,
/// anti-halation dark inks, and custom accents never clip channels or shift hue.
class BistreOklch {
  const BistreOklch(this.l, this.c, this.h);

  final double l;
  final double c;
  final double h;

  /// Converts an 8-bit sRGB channel (`0..255`) to linear light (`0.0..1.0`).
  static double srgbChannelToLinear(int channel) =>
      _srgbToLinear(channel / 255.0);

  /// Converts an opaque sRGB ARGB integer to perceptual [BistreOklch].
  factory BistreOklch.fromArgb(int argb) {
    final r = srgbChannelToLinear((argb >> 16) & 0xFF);
    final g = srgbChannelToLinear((argb >> 8) & 0xFF);
    final b = srgbChannelToLinear(argb & 0xFF);

    final lmsL = 0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b;
    final lmsM = 0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b;
    final lmsS = 0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b;

    final l_ = _cbrt(lmsL);
    final m_ = _cbrt(lmsM);
    final s_ = _cbrt(lmsS);

    final light = 0.2104542553 * l_ + 0.7936177850 * m_ - 0.0040720468 * s_;
    final a = 1.9779984951 * l_ - 2.4285922050 * m_ + 0.4505937099 * s_;
    final bv = 0.0259040371 * l_ + 0.7827717662 * m_ - 0.8086757660 * s_;

    final chroma = math.sqrt(a * a + bv * bv);
    final hueRad = math.atan2(bv, a);
    final hue = chroma < 1e-6
        ? 0.0
        : (hueRad * 180.0 / math.pi + 360.0) % 360.0;
    return BistreOklch(light.clamp(0.0, 1.0), chroma, hue);
  }

  BistreOklch withLightness(double nextL) =>
      BistreOklch(nextL.clamp(0.0, 1.0), c, h);

  /// Shifts perceptual lightness of an opaque sRGB ARGB integer by [deltaL]
  /// (`-1.0..1.0`) with automatic sRGB gamut chroma clamping.
  static int shiftArgbLightness(int argb, double deltaL) {
    final ok = BistreOklch.fromArgb(argb);
    return ok.withLightness(ok.l + deltaL).toArgb();
  }

  /// Clamps chroma into the sRGB gamut at fixed `(l, h)` via binary search.
  BistreOklch clampToSrgbGamut() {
    final clampedL = l.clamp(0.0, 1.0);
    if (clampedL <= 0.0 || clampedL >= 1.0 || c <= 0.0) {
      return BistreOklch(clampedL, 0.0, h);
    }
    if (_isInSrgbGamut(clampedL, c, h)) {
      return BistreOklch(clampedL, c, h);
    }
    var lo = 0.0;
    var hi = c;
    for (var i = 0; i < 18; i++) {
      final mid = (lo + hi) * 0.5;
      if (_isInSrgbGamut(clampedL, mid, h)) {
        lo = mid;
      } else {
        hi = mid;
      }
    }
    return BistreOklch(clampedL, lo, h);
  }

  /// Converts to an opaque sRGB ARGB integer with gamut-aware chroma clamping.
  int toArgb() {
    final safe = clampToSrgbGamut();
    final (r, g, b) = _toLinearRgb(safe.l, safe.c, safe.h);
    final ri = (_linearToSrgb(r) * 255.0).round().clamp(0, 255);
    final gi = (_linearToSrgb(g) * 255.0).round().clamp(0, 255);
    final bi = (_linearToSrgb(b) * 255.0).round().clamp(0, 255);
    return (0xFF << 24) | (ri << 16) | (gi << 8) | bi;
  }

  /// Perceptually uniform interpolation between [a] and [b] in OKLCH space.
  static BistreOklch lerp(BistreOklch a, BistreOklch b, double t) {
    final ct = t.clamp(0.0, 1.0);
    final l = a.l + (b.l - a.l) * ct;
    final c = a.c + (b.c - a.c) * ct;
    final double h;
    if (a.c < 1e-4) {
      h = b.h;
    } else if (b.c < 1e-4) {
      h = a.h;
    } else {
      var dh = (b.h - a.h + 540.0) % 360.0 - 180.0;
      if (dh < -180.0) dh += 360.0;
      h = (a.h + dh * ct + 360.0) % 360.0;
    }
    return BistreOklch(l, c, h);
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is BistreOklch && other.l == l && other.c == c && other.h == h);

  @override
  int get hashCode => Object.hash(l, c, h);

  @override
  String toString() =>
      'BistreOklch(L:${l.toStringAsFixed(3)}, C:${c.toStringAsFixed(3)}, H:${h.toStringAsFixed(1)})';

  static double _cbrt(double x) {
    if (x == 0.0) return 0.0;
    return x < 0.0
        ? -math.pow(-x, 1.0 / 3.0).toDouble()
        : math.pow(x, 1.0 / 3.0).toDouble();
  }

  static double _srgbToLinear(double u) =>
      u <= 0.04045 ? u / 12.92 : math.pow((u + 0.055) / 1.055, 2.4).toDouble();

  static double _linearToSrgb(double x) {
    final c = x.clamp(0.0, 1.0);
    return c <= 0.0031308
        ? 12.92 * c
        : 1.055 * math.pow(c, 1.0 / 2.4).toDouble() - 0.055;
  }

  static (double r, double g, double b) _toLinearRgb(
    double light,
    double chroma,
    double hueDeg,
  ) {
    final rad = hueDeg * math.pi / 180.0;
    final a = chroma * math.cos(rad);
    final bv = chroma * math.sin(rad);
    final l_ = light + 0.3963377774 * a + 0.2158037573 * bv;
    final m_ = light - 0.1055613458 * a - 0.0638541728 * bv;
    final s_ = light - 0.0894841775 * a - 1.2914855480 * bv;
    final l = l_ * l_ * l_;
    final m = m_ * m_ * m_;
    final s = s_ * s_ * s_;
    return (
      4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
      -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
      -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s,
    );
  }

  static bool _isInSrgbGamut(double light, double chroma, double hueDeg) {
    const eps = 1e-5;
    final (r, g, b) = _toLinearRgb(light, chroma, hueDeg);
    return r >= -eps &&
        r <= 1.0 + eps &&
        g >= -eps &&
        g <= 1.0 + eps &&
        b >= -eps &&
        b <= 1.0 + eps;
  }
}
