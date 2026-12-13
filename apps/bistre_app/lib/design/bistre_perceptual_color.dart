import 'dart:math' as math;
import 'dart:ui' show Color;

/// Pure-Dart perceptual color math (sRGB <-> linear RGB <-> OKLab <-> OKLCH,
/// WCAG 2.1 relative luminance, SA98G APCA 0.0.98G-4g, and 4-observer CVD
/// simulation for Protanopia, Deuteranopia, and Tritanopia).
abstract final class BistrePerceptualColor {
  static int _r8(Color c) => (c.r * 255.0).round().clamp(0, 255);
  static int _g8(Color c) => (c.g * 255.0).round().clamp(0, 255);
  static int _b8(Color c) => (c.b * 255.0).round().clamp(0, 255);

  static Color _fromRgb8(int r, int g, int b) =>
      Color.fromARGB(0xFF, r.clamp(0, 255), g.clamp(0, 255), b.clamp(0, 255));

  static double _srgbToLin(int c) {
    final v = c / 255.0;
    return v <= 0.04045
        ? v / 12.92
        : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
  }

  static double _linToSrgbFloat(double v) {
    if (v <= 0.0) return 0.0;
    if (v >= 1.0) return 255.0;
    final s = v <= 0.0031308
        ? 12.92 * v
        : 1.055 * math.pow(v, 1.0 / 2.4).toDouble() - 0.055;
    return s * 255.0;
  }

  static (double, double, double) _rgbToLin(Color c) =>
      (_srgbToLin(_r8(c)), _srgbToLin(_g8(c)), _srgbToLin(_b8(c)));

  // Björn Ottosson exact OKLab / OKLCH transforms.
  static (double, double, double) _linToOklab(double r, double g, double b) {
    final l = 0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b;
    final m = 0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b;
    final s = 0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b;
    final lCbrt = l > 0.0 ? math.pow(l, 1.0 / 3.0).toDouble() : 0.0;
    final mCbrt = m > 0.0 ? math.pow(m, 1.0 / 3.0).toDouble() : 0.0;
    final sCbrt = s > 0.0 ? math.pow(s, 1.0 / 3.0).toDouble() : 0.0;
    final bigL =
        0.2104542553 * lCbrt + 0.7936177850 * mCbrt - 0.0040720468 * sCbrt;
    final bigA =
        1.9779984951 * lCbrt - 2.4285922050 * mCbrt + 0.4505937099 * sCbrt;
    final bigB =
        0.0259040371 * lCbrt + 0.7827717662 * mCbrt - 0.8086757660 * sCbrt;
    return (bigL, bigA, bigB);
  }

  static (double, double, double) rgbToOklab(Color c) {
    final (r, g, b) = _rgbToLin(c);
    return _linToOklab(r, g, b);
  }

  static (double, double, double) _oklabToLin(double bigL, double a, double b) {
    final lCbrt = bigL + 0.3963377774 * a + 0.2158037573 * b;
    final mCbrt = bigL - 0.1055613458 * a - 0.0638541728 * b;
    final sCbrt = bigL - 0.0894841775 * a - 1.2914855480 * b;
    final l = lCbrt * lCbrt * lCbrt;
    final m = mCbrt * mCbrt * mCbrt;
    final s = sCbrt * sCbrt * sCbrt;
    final r = 4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s;
    final g = -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s;
    final bl = -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s;
    return (r, g, bl);
  }

  static (double, double, double) _oklabToLch(double bigL, double a, double b) {
    final c = math.sqrt(a * a + b * b);
    final h = ((math.atan2(b, a) * 180.0 / math.pi) + 360.0) % 360.0;
    return (bigL, c, h);
  }

  static (double, double, double) rgbToOklch(Color c) {
    final (bigL, a, b) = rgbToOklab(c);
    return _oklabToLch(bigL, a, b);
  }

  static bool _inGamut(double r, double g, double b, [double eps = 1e-6]) =>
      r >= -eps &&
      r <= 1.0 + eps &&
      g >= -eps &&
      g <= 1.0 + eps &&
      b >= -eps &&
      b <= 1.0 + eps;

  /// Constant-hue gamut boundary search (16 bisection iterations).
  static double _maxChromaAtLh(double bigL, double hDeg, [double cCap = 0.38]) {
    if (bigL <= 0.001 || bigL >= 0.9999) return 0.0;
    final rad = hDeg * math.pi / 180.0;
    final ca = math.cos(rad);
    final sa = math.sin(rad);
    final (r0, g0, b0) = _oklabToLin(bigL, cCap * ca, cCap * sa);
    if (_inGamut(r0, g0, b0)) return cCap;
    var lo = 0.0;
    var hi = cCap;
    for (var i = 0; i < 16; i++) {
      final mid = 0.5 * (lo + hi);
      final (r, g, b) = _oklabToLin(bigL, mid * ca, mid * sa);
      if (_inGamut(r, g, b)) {
        lo = mid;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  static Color oklchToColor(double bigL, double c, double hDeg) {
    final lClamped = bigL.clamp(0.0, 1.0);
    final cMax = _maxChromaAtLh(lClamped, hDeg, math.max(c, 0.0001));
    final cUse = math.min(c, cMax);
    final rad = hDeg * math.pi / 180.0;
    final (r, g, b) = _oklabToLin(
      lClamped,
      cUse * math.cos(rad),
      cUse * math.sin(rad),
    );
    return _fromRgb8(
      _linToSrgbFloat(r).round(),
      _linToSrgbFloat(g).round(),
      _linToSrgbFloat(b).round(),
    );
  }

  // Dual Contrast Metrics: WCAG 2.1 + SA98G APCA 0.0.98G-4g.
  static double wcagContrast(Color a, Color b) {
    final la = a.computeLuminance();
    final lb = b.computeLuminance();
    final hi = la > lb ? la : lb;
    final lo = la > lb ? lb : la;
    return (hi + 0.05) / (lo + 0.05);
  }

  static double _apcaY(Color c) {
    final r = math.pow(_r8(c) / 255.0, 2.4).toDouble();
    final g = math.pow(_g8(c) / 255.0, 2.4).toDouble();
    final b = math.pow(_b8(c) / 255.0, 2.4).toDouble();
    final y = 0.2126729 * r + 0.7151522 * g + 0.0721750 * b;
    return y < 0.022 ? y + math.pow(0.022 - y, 1.414).toDouble() : y;
  }

  /// Signed APCA 0.0.98G-4g Lc in [-108, +106] using canonical loClip = 0.1.
  static double apcaLc(Color fg, Color bg) {
    final yTxt = _apcaY(fg);
    final yBg = _apcaY(bg);
    if ((yBg - yTxt).abs() < 0.0005) return 0.0;
    if (yBg > yTxt) {
      final sapc =
          (math.pow(yBg, 0.56).toDouble() - math.pow(yTxt, 0.57).toDouble()) *
          1.14;
      return sapc < 0.1 ? 0.0 : (sapc - 0.027) * 100.0;
    }
    final sapc =
        (math.pow(yBg, 0.65).toDouble() - math.pow(yTxt, 0.62).toDouble()) *
        1.14;
    return sapc > -0.1 ? 0.0 : (sapc + 0.027) * 100.0;
  }

  static double absLc(Color fg, Color bg) => apcaLc(fg, bg).abs();

  static (double, double) minMetrics(Color fg, List<Color> surfaces) {
    var minLc = double.infinity;
    var minWc = double.infinity;
    for (final s in surfaces) {
      final lc = absLc(fg, s);
      final wc = wcagContrast(fg, s);
      if (lc < minLc) minLc = lc;
      if (wc < minWc) minWc = wc;
    }
    return (minLc, minWc);
  }

  static bool clearsSurfaces(
    Color fg,
    List<Color> surfaces,
    double reqLc,
    double reqWc,
  ) {
    for (final s in surfaces) {
      if (wcagContrast(fg, s) < reqWc || absLc(fg, s) < reqLc) return false;
    }
    return true;
  }

  // 4-Observer CVD Simulation (Machado 2009 / Viénot linear RGB matrices).
  static (double, double, double) cvdOklab(Color c, int mode) {
    final (r, g, b) = _rgbToLin(c);
    final double rn;
    final double gn;
    final double bn;
    if (mode == 0) {
      rn = 0.152286 * r + 1.052583 * g - 0.204868 * b;
      gn = 0.114503 * r + 0.786281 * g + 0.099216 * b;
      bn = -0.003882 * r - 0.048116 * g + 1.051998 * b;
    } else if (mode == 1) {
      rn = 0.367322 * r + 0.860646 * g - 0.227968 * b;
      gn = 0.280085 * r + 0.672501 * g + 0.047414 * b;
      bn = -0.011820 * r + 0.042940 * g + 0.968881 * b;
    } else {
      rn = 1.255528 * r - 0.076749 * g - 0.178779 * b;
      gn = -0.078411 * r + 0.930809 * g + 0.147602 * b;
      bn = 0.004733 * r + 0.691367 * g + 0.303900 * b;
    }
    return _linToOklab(
      rn.clamp(0.0, 1.0),
      gn.clamp(0.0, 1.0),
      bn.clamp(0.0, 1.0),
    );
  }

  static double oklabDist(
    (double, double, double) c1,
    (double, double, double) c2,
  ) {
    final dl = c1.$1 - c2.$1;
    final da = c1.$2 - c2.$2;
    final db = c1.$3 - c2.$3;
    return math.sqrt(dl * dl + da * da + db * db);
  }

  static double minCvdDist(Color c1, Color c2) => math.min(
    oklabDist(cvdOklab(c1, 0), cvdOklab(c2, 0)),
    math.min(
      oklabDist(cvdOklab(c1, 1), cvdOklab(c2, 1)),
      oklabDist(cvdOklab(c1, 2), cvdOklab(c2, 2)),
    ),
  );

  static double hueDiff(double h1, double h2) =>
      (((h1 - h2 + 180.0) % 360.0) - 180.0).abs();

  /// 18-step OKLCH lightness bisection across all target reading surfaces.
  static Color solveLForSurfaces({
    required double targetL,
    required double targetC,
    required double targetH,
    required List<Color> surfaces,
    required bool isDark,
    required double reqLc,
    required double reqWcag,
    double lBoundLow = 0.0,
    double lBoundHigh = 1.0,
  }) {
    final lo = math.min(lBoundLow, lBoundHigh);
    final hi = math.max(lBoundLow, lBoundHigh);
    final clampedL = targetL.clamp(lo, hi);
    final cand0 = oklchToColor(clampedL, targetC, targetH);
    if (clearsSurfaces(cand0, surfaces, reqLc, reqWcag)) return cand0;

    final exactLc = reqLc <= 0.0
        ? 0.0
        : (reqLc >= 74.0 ? 75.01 : (reqLc >= 64.0 ? 65.01 : 60.01));
    final exactWc = reqWcag <= 0.0 ? 0.0 : (reqWcag >= 6.8 ? 7.002 : 4.502);
    final edgeL = isDark ? lBoundHigh : lBoundLow;

    const cScales = <double>[1.0, 0.92, 0.82, 0.70, 0.55, 0.35, 0.15, 0.0];
    for (final (lcT, wcT) in <(double, double)>[
      (reqLc, reqWcag),
      (exactLc, exactWc),
    ]) {
      for (final cScale in cScales) {
        final cUse = targetC * cScale;
        final edge = oklchToColor(edgeL, cUse, targetH);
        if (clearsSurfaces(edge, surfaces, lcT, wcT)) {
          var best = edge;
          var nearL = clampedL;
          var farL = edgeL;
          for (var i = 0; i < 18; i++) {
            final mid = 0.5 * (nearL + farL);
            final rgb = oklchToColor(mid, cUse, targetH);
            if (clearsSurfaces(rgb, surfaces, lcT, wcT)) {
              best = rgb;
              farL = mid;
            } else {
              nearL = mid;
            }
          }
          return best;
        }
      }
    }

    var bestEdge = oklchToColor(edgeL, 0.0, targetH);
    var bestSc = -1e9;
    final lcDenom = math.max(exactLc, 1.0);
    final wcDenom = math.max(exactWc, 1.0);
    for (final cScale in const <double>[1.0, 0.8, 0.6, 0.4, 0.2, 0.0]) {
      final cand = oklchToColor(edgeL, targetC * cScale, targetH);
      final (mlc, mwc) = minMetrics(cand, surfaces);
      var sc =
          (mlc / lcDenom) * 2500.0 +
          math.min(mwc / wcDenom, 1.0) * 2000.0 +
          cScale * 5.0;
      if (mwc >= exactWc) sc += 5000.0;
      if (sc > bestSc) {
        bestSc = sc;
        bestEdge = cand;
      }
    }
    return bestEdge;
  }

  /// Selects optimal ink on filled accent pills enforcing both |Lc| >= 75 and WCAG >= 4.5.
  static Color bestOnAccent(Color wax) {
    const candidates = <Color>[
      Color(0xFFFFFDF8),
      Color(0xFFFFFFFF),
      Color(0xFF19120D),
      Color(0xFF120E0B),
      Color(0xFF000000),
    ];
    var bestC = candidates.first;
    var bestScore = -1e9;
    for (final c in candidates) {
      final lc = absLc(c, wax);
      final wc = wcagContrast(c, wax);
      var score =
          math.min(lc / 75.0, 1.2) * 50.0 +
          math.min(wc / 4.5, 1.2) * 50.0 +
          lc * 0.1 +
          wc;
      if (lc >= 75.0 && wc >= 4.5) score += 1000.0;
      if (score > bestScore) {
        bestScore = score;
        bestC = c;
      }
    }
    return bestC;
  }

  /// 27-voxel +-1 sRGB neighborhood snapping to eliminate 8-bit quantization boundary misses.
  static List<Color> srgbNeighbors(Color c) {
    final r0 = _r8(c);
    final g0 = _g8(c);
    final b0 = _b8(c);
    final out = <Color>[c];
    for (var dr = -1; dr <= 1; dr++) {
      final r = r0 + dr;
      if (r < 0 || r > 255) continue;
      for (var dg = -1; dg <= 1; dg++) {
        final g = g0 + dg;
        if (g < 0 || g > 255) continue;
        for (var db = -1; db <= 1; db++) {
          final b = b0 + db;
          if (b < 0 || b > 255 || (dr == 0 && dg == 0 && db == 0)) continue;
          out.add(_fromRgb8(r, g, b));
        }
      }
    }
    return out;
  }
}
