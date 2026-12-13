import 'dart:collection';
import 'dart:math' as math;
import 'dart:ui' show Color;

import 'bistre_perceptual_color.dart';

/// Solved perceptually verified palette tokens returned by [BistrePaletteSolver].
typedef SolvedPalette = ({
  bool isDark,
  Color inkPrimary,
  Color inkSecondary,
  Color inkMuted,
  Color accentWax,
  Color onAccentWax,
  Color accentBrass,
  Color statusOk,
  Color statusWarn,
  Color statusErr,
  Color codeBg,
});

/// Memoized OKLCH + APCA + CVD palette solver for [BistreThemeData.resolve].
abstract final class BistrePaletteSolver {
  static const int _kMaxCacheEntries = 16;
  static final LinkedHashMap<Object, SolvedPalette> _cache =
      LinkedHashMap<Object, SolvedPalette>();

  static SolvedPalette solvePalette({
    required Color bgCanvas,
    required Color bgSurface,
    required Color bgElevated,
    required Color rawInkPrimary,
    required Color rawInkSecondary,
    required Color rawInkMuted,
    required Color primaryAccent,
    required Color brassAccent,
    required bool isCustomAccent,
    required bool hasCustomCanvas,
    required bool hasCustomInkPrimary,
    bool highContrast = false,
  }) {
    final key = (
      bgCanvas.toARGB32(),
      bgSurface.toARGB32(),
      bgElevated.toARGB32(),
      rawInkPrimary.toARGB32(),
      rawInkSecondary.toARGB32(),
      rawInkMuted.toARGB32(),
      primaryAccent.toARGB32(),
      brassAccent.toARGB32(),
      isCustomAccent,
      hasCustomCanvas,
      hasCustomInkPrimary,
      highContrast,
    );
    final cached = _cache.remove(key);
    if (cached != null) {
      _cache[key] = cached;
      return cached;
    }

    final (lCanv, aCanv, bCanv) = BistrePerceptualColor.rgbToOklab(bgCanvas);
    final cCanv = math.sqrt(aCanv * aCanv + bCanv * bCanv);
    final hCanv =
        ((math.atan2(bCanv, aCanv) * 180.0 / math.pi) + 360.0) % 360.0;
    final effectiveDark = lCanv < 0.52;

    final (inkPrimary, inkSecondary, inkMuted) = _solveInkHierarchy(
      bgCanvas: bgCanvas,
      bgSurface: bgSurface,
      bgElevated: bgElevated,
      lCanv: lCanv,
      cCanv: cCanv,
      hCanv: hCanv,
      effectiveDark: effectiveDark,
      rawInkPrimary: rawInkPrimary,
      rawInkSecondary: rawInkSecondary,
      rawInkMuted: rawInkMuted,
      hasCustomCanvas: hasCustomCanvas,
      hasCustomInkPrimary: hasCustomInkPrimary,
      highContrast: highContrast,
    );

    final hoverSurface = Color.alphaBlend(
      inkPrimary.withValues(alpha: 0.08),
      bgSurface,
    );
    final surfaces = <Color>[bgCanvas, bgSurface, bgElevated, hoverSurface];

    final (bestWax, bestOnWax) = _solveWaxAccent(
      primaryAccent: primaryAccent,
      inkPrimary: inkPrimary,
      surfaces: surfaces,
      lCanv: lCanv,
      effectiveDark: effectiveDark,
    );
    final bestBrass = _solveBrassAccent(
      bestWax: bestWax,
      primaryAccent: primaryAccent,
      brassAccent: brassAccent,
      isCustomAccent: isCustomAccent,
      surfaces: surfaces,
      lCanv: lCanv,
      effectiveDark: effectiveDark,
    );
    final (statusOk, statusWarn, statusErr) = _solveStatusTriplet(
      surfaces,
      effectiveDark,
    );
    final codeBg = _solveCodeBackground(
      bgCanvas: bgCanvas,
      lCanv: lCanv,
      aCanv: aCanv,
      bCanv: bCanv,
      cCanv: cCanv,
      hCanv: hCanv,
      effectiveDark: effectiveDark,
    );

    final result = (
      isDark: effectiveDark,
      inkPrimary: inkPrimary,
      inkSecondary: inkSecondary,
      inkMuted: inkMuted,
      accentWax: bestWax,
      onAccentWax: bestOnWax,
      accentBrass: bestBrass,
      statusOk: statusOk,
      statusWarn: statusWarn,
      statusErr: statusErr,
      codeBg: codeBg,
    );
    if (_cache.length >= _kMaxCacheEntries) {
      _cache.remove(_cache.keys.first);
    }
    _cache[key] = result;
    return result;
  }

  static (Color, Color, Color) _solveInkHierarchy({
    required Color bgCanvas,
    required Color bgSurface,
    required Color bgElevated,
    required double lCanv,
    required double cCanv,
    required double hCanv,
    required bool effectiveDark,
    required Color rawInkPrimary,
    required Color rawInkSecondary,
    required Color rawInkMuted,
    required bool hasCustomCanvas,
    required bool hasCustomInkPrimary,
    required bool highContrast,
  }) {
    final (lpRaw, cpRaw, hpRaw) = BistrePerceptualColor.rgbToOklch(
      rawInkPrimary,
    );
    final cpUse = (!hasCustomInkPrimary && hasCustomCanvas)
        ? math.min(cpRaw, 0.035)
        : cpRaw;
    final (lmRaw, cmRaw, hmRaw) = BistrePerceptualColor.rgbToOklch(rawInkMuted);
    final (lsRaw, csRaw, hsRaw) = BistrePerceptualColor.rgbToOklch(
      rawInkSecondary,
    );
    final cmUse = hasCustomCanvas ? math.min(cmRaw, 0.025) : cmRaw;
    final csUse = hasCustomCanvas ? math.min(csRaw, 0.030) : csRaw;
    final hmUse = (hasCustomCanvas && cCanv > 0.008) ? hCanv : hmRaw;
    final hsUse = (hasCustomCanvas && cCanv > 0.008) ? hCanv : hsRaw;
    final wcFloor = highContrast ? 7.04 : 4.54;

    var inkPrimary = BistrePerceptualColor.oklchToColor(
      effectiveDark ? 0.965 : 0.14,
      cpUse,
      hpRaw,
    );
    var inkSecondary = rawInkSecondary;
    var inkMuted = rawInkMuted;

    for (var pass = 0; pass < 2; pass++) {
      if (effectiveDark) {
        (inkPrimary, inkSecondary, inkMuted) = _solveDarkInkPass(
          bgCanvas: bgCanvas,
          bgSurface: bgSurface,
          bgElevated: bgElevated,
          lCanv: lCanv,
          inkPrimary: inkPrimary,
          lpRaw: lpRaw,
          cpUse: cpUse,
          hpUse: hpRaw,
          lsRaw: lsRaw,
          csUse: csUse,
          hsUse: hsUse,
          lmRaw: lmRaw,
          cmUse: cmUse,
          hmUse: hmUse,
          wcFloor: wcFloor,
          highContrast: highContrast,
        );
      } else {
        (inkPrimary, inkSecondary, inkMuted) = _solveLightInkPass(
          bgCanvas: bgCanvas,
          bgSurface: bgSurface,
          bgElevated: bgElevated,
          lCanv: lCanv,
          inkPrimary: inkPrimary,
          lpRaw: lpRaw,
          cpUse: cpUse,
          hpUse: hpRaw,
          lsRaw: lsRaw,
          csUse: csUse,
          hsUse: hsUse,
          lmRaw: lmRaw,
          cmUse: cmUse,
          hmUse: hmUse,
          wcFloor: wcFloor,
          highContrast: highContrast,
        );
      }
    }
    return (inkPrimary, inkSecondary, inkMuted);
  }

  static (Color, Color, Color) _solveDarkInkPass({
    required Color bgCanvas,
    required Color bgSurface,
    required Color bgElevated,
    required double lCanv,
    required Color inkPrimary,
    required double lpRaw,
    required double cpUse,
    required double hpUse,
    required double lsRaw,
    required double csUse,
    required double hsUse,
    required double lmRaw,
    required double cmUse,
    required double hmUse,
    required double wcFloor,
    required bool highContrast,
  }) {
    var hover = Color.alphaBlend(inkPrimary.withValues(alpha: 0.08), bgSurface);
    var surfaces = <Color>[bgCanvas, bgSurface, bgElevated, hover];
    final sLo = math.max(0.50, lCanv + 0.02);
    var mutMin = BistrePerceptualColor.solveLForSurfaces(
      targetL: sLo,
      targetC: cmUse,
      targetH: hmUse,
      surfaces: surfaces,
      isDark: true,
      reqLc: 60.4,
      reqWcag: wcFloor,
      lBoundLow: sLo,
    );
    var secMin = BistrePerceptualColor.solveLForSurfaces(
      targetL: sLo,
      targetC: csUse,
      targetH: hsUse,
      surfaces: surfaces,
      isDark: true,
      reqLc: 65.4,
      reqWcag: wcFloor,
      lBoundLow: sLo,
    );
    final priMin = BistrePerceptualColor.solveLForSurfaces(
      targetL: sLo,
      targetC: cpUse,
      targetH: hpUse,
      surfaces: surfaces,
      isDark: true,
      reqLc: 75.4,
      reqWcag: 7.04,
      lBoundLow: sLo,
    );
    var lMutMin = BistrePerceptualColor.rgbToOklch(mutMin).$1;
    var lSecMin = BistrePerceptualColor.rgbToOklch(secMin).$1;
    final lPriMin = BistrePerceptualColor.rgbToOklch(priMin).$1;

    if (lMutMin > 0.885 || lSecMin > 0.932) {
      final wcFb = highContrast ? 7.01 : 4.502;
      final wcFbStrict = highContrast ? 7.02 : 4.503;
      const pri = Color(0xFFFFFFFF);
      hover = Color.alphaBlend(pri.withValues(alpha: 0.08), bgSurface);
      surfaces = <Color>[bgCanvas, bgSurface, bgElevated, hover];
      mutMin = BistrePerceptualColor.solveLForSurfaces(
        targetL: sLo,
        targetC: cmUse * 0.4,
        targetH: hmUse,
        surfaces: surfaces,
        isDark: true,
        reqLc: 60.03,
        reqWcag: wcFbStrict,
        lBoundLow: sLo,
      );
      secMin = BistrePerceptualColor.solveLForSurfaces(
        targetL: sLo,
        targetC: csUse * 0.4,
        targetH: hsUse,
        surfaces: surfaces,
        isDark: true,
        reqLc: 65.03,
        reqWcag: wcFbStrict,
        lBoundLow: sLo,
      );
      lMutMin = BistrePerceptualColor.rgbToOklch(mutMin).$1;
      lSecMin = BistrePerceptualColor.rgbToOklch(secMin).$1;
      final mut =
          BistrePerceptualColor.clearsSurfaces(mutMin, surfaces, 60.01, wcFb)
          ? BistrePerceptualColor.solveLForSurfaces(
              targetL: math.min(
                math.max(0.894, math.min(0.960, lMutMin + 0.003)),
                math.max(lMutMin, 0.850),
              ),
              targetC: cmUse * 0.4,
              targetH: hmUse,
              surfaces: surfaces,
              isDark: true,
              reqLc: 60.02,
              reqWcag: wcFb,
              lBoundLow: sLo,
              lBoundHigh: math.max(0.894, math.min(0.960, lMutMin + 0.003)),
            )
          : BistrePerceptualColor.solveLForSurfaces(
              targetL: 0.892,
              targetC: cmUse * 0.4,
              targetH: hmUse,
              surfaces: surfaces,
              isDark: true,
              reqLc: 0.0,
              reqWcag: 4.502,
              lBoundLow: sLo,
              lBoundHigh: 0.894,
            );
      final lMutAct = BistrePerceptualColor.rgbToOklch(mut).$1;
      final sec =
          BistrePerceptualColor.clearsSurfaces(secMin, surfaces, 65.01, wcFb)
          ? () {
              final secGap = lMutAct <= 0.896 ? 0.041 : 0.020;
              final secLo = math.min(
                0.980,
                math.max(lSecMin, lMutAct + secGap),
              );
              final secHi = math.max(0.939, math.min(0.988, secLo + 0.004));
              return BistrePerceptualColor.solveLForSurfaces(
                targetL: secLo,
                targetC: csUse * 0.4,
                targetH: hsUse,
                surfaces: surfaces,
                isDark: true,
                reqLc: 65.02,
                reqWcag: wcFb,
                lBoundLow: secLo,
                lBoundHigh: secHi,
              );
            }()
          : () {
              final lSecLo = math.min(0.939, lMutAct + 0.041);
              return BistrePerceptualColor.solveLForSurfaces(
                targetL: math.min(0.938, math.max(lSecLo, 0.936)),
                targetC: csUse * 0.4,
                targetH: hsUse,
                surfaces: surfaces,
                isDark: true,
                reqLc: 0.0,
                reqWcag: 4.502,
                lBoundLow: lSecLo,
                lBoundHigh: 0.939,
              );
            }();
      return (pri, sec, mut);
    }

    final lPriReq = math.max(
      math.max(lPriMin, lSecMin + 0.065),
      math.max(lMutMin + 0.112, 0.955),
    );
    final pri = lPriReq <= 0.996
        ? BistrePerceptualColor.solveLForSurfaces(
            targetL: math.min(
              0.996,
              math.max(lPriReq, lpRaw >= 0.955 ? lpRaw : 0.965),
            ),
            targetC: cpUse,
            targetH: hpUse,
            surfaces: surfaces,
            isDark: true,
            reqLc: 75.4,
            reqWcag: 7.04,
            lBoundLow: math.min(0.996, lPriReq),
          )
        : const Color(0xFFFFFFFF);
    hover = Color.alphaBlend(pri.withValues(alpha: 0.08), bgSurface);
    surfaces = <Color>[bgCanvas, bgSurface, bgElevated, hover];
    final lPri = BistrePerceptualColor.rgbToOklch(pri).$1;
    final mutHi = math.max(lMutMin + 0.015, lPri - 0.108);
    final mut = BistrePerceptualColor.solveLForSurfaces(
      targetL: math.max(
        lMutMin + 0.003,
        math.min(mutHi, lmRaw > 0.52 ? lmRaw : 0.73),
      ),
      targetC: cmUse,
      targetH: hmUse,
      surfaces: surfaces,
      isDark: true,
      reqLc: 60.4,
      reqWcag: wcFloor,
      lBoundLow: lMutMin,
      lBoundHigh: mutHi,
    );
    final lMut = BistrePerceptualColor.rgbToOklch(mut).$1;
    final secLo = math.max(lSecMin, lMut + 0.044);
    final secHi = math.max(secLo + 0.010, lPri - 0.063);
    final sec = BistrePerceptualColor.solveLForSurfaces(
      targetL: math.max(
        secLo + 0.003,
        math.min(secHi, lsRaw > 0.52 ? lsRaw : 0.84),
      ),
      targetC: csUse,
      targetH: hsUse,
      surfaces: surfaces,
      isDark: true,
      reqLc: 65.4,
      reqWcag: wcFloor,
      lBoundLow: secLo,
      lBoundHigh: secHi,
    );
    return (pri, sec, mut);
  }

  static (Color, Color, Color) _solveLightInkPass({
    required Color bgCanvas,
    required Color bgSurface,
    required Color bgElevated,
    required double lCanv,
    required Color inkPrimary,
    required double lpRaw,
    required double cpUse,
    required double hpUse,
    required double lsRaw,
    required double csUse,
    required double hsUse,
    required double lmRaw,
    required double cmUse,
    required double hmUse,
    required double wcFloor,
    required bool highContrast,
  }) {
    var hover = Color.alphaBlend(inkPrimary.withValues(alpha: 0.08), bgSurface);
    var surfaces = <Color>[bgCanvas, bgSurface, bgElevated, hover];
    final sHi = math.min(0.58, lCanv - 0.02);
    var mutMax = BistrePerceptualColor.solveLForSurfaces(
      targetL: sHi,
      targetC: cmUse,
      targetH: hmUse,
      surfaces: surfaces,
      isDark: false,
      reqLc: 60.4,
      reqWcag: wcFloor,
      lBoundHigh: sHi,
    );
    var secMax = BistrePerceptualColor.solveLForSurfaces(
      targetL: sHi,
      targetC: csUse,
      targetH: hsUse,
      surfaces: surfaces,
      isDark: false,
      reqLc: 65.4,
      reqWcag: wcFloor,
      lBoundHigh: sHi,
    );
    final priMax = BistrePerceptualColor.solveLForSurfaces(
      targetL: sHi,
      targetC: cpUse,
      targetH: hpUse,
      surfaces: surfaces,
      isDark: false,
      reqLc: 75.4,
      reqWcag: 7.04,
      lBoundHigh: sHi,
    );
    var lMutMax = BistrePerceptualColor.rgbToOklch(mutMax).$1;
    var lSecMax = BistrePerceptualColor.rgbToOklch(secMax).$1;
    final lPriMax = BistrePerceptualColor.rgbToOklch(priMax).$1;

    if (lMutMax < 0.120 || lSecMax < 0.070) {
      final wcFb = highContrast ? 7.01 : 4.502;
      final wcFbStrict = highContrast ? 7.02 : 4.503;
      const pri = Color(0xFF000000);
      hover = Color.alphaBlend(pri.withValues(alpha: 0.08), bgSurface);
      surfaces = <Color>[bgCanvas, bgSurface, bgElevated, hover];
      mutMax = BistrePerceptualColor.solveLForSurfaces(
        targetL: sHi,
        targetC: cmUse * 0.4,
        targetH: hmUse,
        surfaces: surfaces,
        isDark: false,
        reqLc: 60.03,
        reqWcag: wcFbStrict,
        lBoundHigh: sHi,
      );
      secMax = BistrePerceptualColor.solveLForSurfaces(
        targetL: sHi,
        targetC: csUse * 0.4,
        targetH: hsUse,
        surfaces: surfaces,
        isDark: false,
        reqLc: 65.03,
        reqWcag: wcFbStrict,
        lBoundHigh: sHi,
      );
      lMutMax = BistrePerceptualColor.rgbToOklch(mutMax).$1;
      lSecMax = BistrePerceptualColor.rgbToOklch(secMax).$1;
      final sec =
          BistrePerceptualColor.clearsSurfaces(secMax, surfaces, 65.01, wcFb) &&
              lSecMax >= 0.061
          ? () {
              final secLo = math.min(0.061, math.max(0.025, lSecMax - 0.003));
              return BistrePerceptualColor.solveLForSurfaces(
                targetL: math.max(secLo, math.min(lSecMax, 0.075)),
                targetC: csUse * 0.4,
                targetH: hsUse,
                surfaces: surfaces,
                isDark: false,
                reqLc: 65.02,
                reqWcag: wcFb,
                lBoundLow: secLo,
                lBoundHigh: sHi,
              );
            }()
          : BistrePerceptualColor.solveLForSurfaces(
              targetL: 0.062,
              targetC: csUse * 0.4,
              targetH: hsUse,
              surfaces: surfaces,
              isDark: false,
              reqLc: 0.0,
              reqWcag: 4.502,
              lBoundLow: 0.061,
              lBoundHigh: sHi,
            );
      final lSecAct = BistrePerceptualColor.rgbToOklch(sec).$1;
      final mut =
          BistrePerceptualColor.clearsSurfaces(mutMax, surfaces, 60.01, wcFb) &&
              lMutMax > lSecAct + 0.015
          ? () {
              final mutLo = math.min(
                lSecAct + 0.041,
                math.max(lSecAct + 0.015, lMutMax - 0.003),
              );
              return BistrePerceptualColor.solveLForSurfaces(
                targetL: math.max(mutLo, math.min(lMutMax, 0.125)),
                targetC: cmUse * 0.4,
                targetH: hmUse,
                surfaces: surfaces,
                isDark: false,
                reqLc: 60.02,
                reqWcag: wcFb,
                lBoundLow: mutLo,
                lBoundHigh: sHi,
              );
            }()
          : BistrePerceptualColor.solveLForSurfaces(
              targetL: lSecAct + 0.042,
              targetC: cmUse * 0.4,
              targetH: hmUse,
              surfaces: surfaces,
              isDark: false,
              reqLc: 0.0,
              reqWcag: 4.502,
              lBoundLow: lSecAct + 0.041,
              lBoundHigh: sHi,
            );
      return (pri, sec, mut);
    }

    final lPriLim = math.min(
      math.min(lPriMax, lSecMax - 0.065),
      math.min(lMutMax - 0.112, 0.18),
    );
    final pri = lPriLim >= 0.067
        ? BistrePerceptualColor.solveLForSurfaces(
            targetL: math.max(
              0.0,
              math.min(lPriLim, lpRaw <= 0.18 ? lpRaw : 0.14),
            ),
            targetC: cpUse,
            targetH: hpUse,
            surfaces: surfaces,
            isDark: false,
            reqLc: 75.4,
            reqWcag: 7.04,
            lBoundHigh: lPriLim,
          )
        : const Color(0xFF000000);
    hover = Color.alphaBlend(pri.withValues(alpha: 0.08), bgSurface);
    surfaces = <Color>[bgCanvas, bgSurface, bgElevated, hover];
    final lPri = BistrePerceptualColor.rgbToOklch(pri).$1;
    final mutLo = math.min(lMutMax - 0.015, math.max(0.112, lPri + 0.108));
    final mut = BistrePerceptualColor.solveLForSurfaces(
      targetL: math.min(
        lMutMax - 0.003,
        math.max(mutLo, lmRaw < 0.48 ? lmRaw : 0.39),
      ),
      targetC: cmUse,
      targetH: hmUse,
      surfaces: surfaces,
      isDark: false,
      reqLc: 60.4,
      reqWcag: wcFloor,
      lBoundLow: mutLo,
      lBoundHigh: lMutMax,
    );
    final lMut = BistrePerceptualColor.rgbToOklch(mut).$1;
    final secHi = math.min(lSecMax, lMut - 0.044);
    final secLo = math.min(secHi - 0.010, math.max(0.067, lPri + 0.063));
    final sec = BistrePerceptualColor.solveLForSurfaces(
      targetL: math.min(
        secHi - 0.003,
        math.max(secLo, lsRaw < 0.48 ? lsRaw : 0.27),
      ),
      targetC: csUse,
      targetH: hsUse,
      surfaces: surfaces,
      isDark: false,
      reqLc: 65.4,
      reqWcag: wcFloor,
      lBoundLow: secLo,
      lBoundHigh: secHi,
    );
    return (pri, sec, mut);
  }

  static bool _clearsWaxDual(Color rgb, List<Color> surfaces) {
    if (!BistrePerceptualColor.clearsSurfaces(rgb, surfaces, 60.015, 4.502)) {
      return false;
    }
    final onC = BistrePerceptualColor.bestOnAccent(rgb);
    return BistrePerceptualColor.absLc(onC, rgb) >= 75.015 &&
        BistrePerceptualColor.wcagContrast(onC, rgb) >= 4.502;
  }

  static Color _solveLForWax(
    double targetL,
    double targetC,
    double targetH,
    List<Color> surfaces,
    bool isDark,
  ) {
    final cand0 = BistrePerceptualColor.oklchToColor(targetL, targetC, targetH);
    if (_clearsWaxDual(cand0, surfaces)) return cand0;
    final edgeL = isDark ? 1.0 : 0.0;
    final edge = BistrePerceptualColor.oklchToColor(edgeL, targetC, targetH);
    if (!_clearsWaxDual(edge, surfaces)) {
      return BistrePerceptualColor.solveLForSurfaces(
        targetL: targetL,
        targetC: targetC,
        targetH: targetH,
        surfaces: surfaces,
        isDark: isDark,
        reqLc: 60.02,
        reqWcag: 4.502,
      );
    }
    var best = edge;
    var nearL = targetL;
    var farL = edgeL;
    for (var i = 0; i < 18; i++) {
      final mid = 0.5 * (nearL + farL);
      final rgb = BistrePerceptualColor.oklchToColor(mid, targetC, targetH);
      if (_clearsWaxDual(rgb, surfaces)) {
        best = rgb;
        farL = mid;
      } else {
        nearL = mid;
      }
    }
    return best;
  }

  static (Color, Color) _solveWaxAccent({
    required Color primaryAccent,
    required Color inkPrimary,
    required List<Color> surfaces,
    required double lCanv,
    required bool effectiveDark,
  }) {
    final (lwRaw, cwRaw, hwRaw) = BistrePerceptualColor.rgbToOklch(
      primaryAccent,
    );
    final lCandidates = <double>[];
    if (effectiveDark) {
      final lMinW = math.max(0.48, lCanv + 0.02);
      if (lwRaw > lCanv) lCandidates.add(lwRaw);
      final steps = ((1.0 - lMinW) / 0.004).floor();
      for (var i = 0; i <= steps; i++) {
        lCandidates.add(lMinW + i * 0.004);
      }
      lCandidates.add(1.0);
    } else {
      final lMaxW = math.min(0.62, lCanv - 0.02);
      if (lwRaw < lCanv) lCandidates.add(lwRaw);
      final steps = (lMaxW / 0.004).floor();
      for (var i = 0; i <= steps; i++) {
        lCandidates.add(i * 0.004);
      }
      lCandidates.add(0.0);
    }
    final cCandidates = cwRaw < 0.08
        ? <double>[
            cwRaw,
            cwRaw + 0.015,
            0.045,
            0.065,
            0.085,
            0.105,
            0.125,
            0.145,
            0.165,
          ]
        : <double>[
            cwRaw,
            cwRaw * 0.99,
            cwRaw * 0.97,
            cwRaw * 0.94,
            cwRaw * 0.90,
            cwRaw * 0.84,
            cwRaw * 0.76,
            cwRaw * 0.65,
            cwRaw * 0.52,
            cwRaw * 0.38,
            math.min(0.32, cwRaw * 1.03),
          ];
    final hwUse = cwRaw > 0.012 ? hwRaw : 68.0;
    final hWaxCands = cwRaw <= 0.012
        ? <double>[hwUse]
        : <double>[hwUse, (hwUse + 3.0) % 360.0, (hwUse - 3.0 + 360.0) % 360.0];

    final waxPool = <Color>{};
    for (final hTryW in hWaxCands) {
      for (final cTry in cCandidates) {
        if (hTryW != hwUse && cTry != cwRaw) continue;
        final sDual = _solveLForWax(
          lwRaw,
          cTry,
          hTryW,
          surfaces,
          effectiveDark,
        );
        waxPool.add(sDual);
        final lwSd = BistrePerceptualColor.rgbToOklch(sDual).$1;
        for (final off in const <double>[
          -0.003,
          -0.0015,
          0.0015,
          0.003,
          0.006,
        ]) {
          if (lwSd + off >= 0.0 && lwSd + off <= 1.0) {
            waxPool.add(
              BistrePerceptualColor.oklchToColor(lwSd + off, cTry, hTryW),
            );
          }
        }
        final s1 = BistrePerceptualColor.solveLForSurfaces(
          targetL: lwRaw,
          targetC: cTry,
          targetH: hTryW,
          surfaces: surfaces,
          isDark: effectiveDark,
          reqLc: 60.02,
          reqWcag: 4.502,
        );
        waxPool.add(s1);
        final lwS1 = BistrePerceptualColor.rgbToOklch(s1).$1;
        for (final off in const <double>[-0.004, -0.002, 0.002, 0.004, 0.008]) {
          if (lwS1 + off >= 0.0 && lwS1 + off <= 1.0) {
            waxPool.add(
              BistrePerceptualColor.oklchToColor(lwS1 + off, cTry, hTryW),
            );
          }
        }
        for (final lTry in lCandidates) {
          waxPool.add(BistrePerceptualColor.oklchToColor(lTry, cTry, hTryW));
        }
      }
    }

    (double, Color) evalWax(Color cand) {
      final (minLcSurf, minWcSurf) = BistrePerceptualColor.minMetrics(
        cand,
        surfaces,
      );
      final candOn = BistrePerceptualColor.bestOnAccent(cand);
      final onLc = BistrePerceptualColor.absLc(candOn, cand);
      final onWc = BistrePerceptualColor.wcagContrast(candOn, cand);
      final cvdP = BistrePerceptualColor.minCvdDist(cand, inkPrimary);
      final (la, ca, ha) = BistrePerceptualColor.rgbToOklch(cand);
      final dh = cwRaw > 0.015 ? BistrePerceptualColor.hueDiff(ha, hwRaw) : 0.0;
      var sc =
          -((ca - cwRaw).abs() * 68.0 + dh * 1.25 + (la - lwRaw).abs() * 1.8);
      sc += minWcSurf >= 4.502
          ? 4000.0 + (minWcSurf >= 4.53 ? 150.0 : 0.0)
          : (minWcSurf / 4.502) * 2200.0;
      sc += onWc >= 4.502
          ? 4000.0 + (onWc >= 4.53 ? 150.0 : 0.0)
          : (onWc / 4.502) * 2200.0;
      sc += minLcSurf >= 60.01
          ? 4000.0 + (minLcSurf >= 60.25 ? 150.0 : 0.0)
          : (minLcSurf / 60.01) * 2500.0;
      sc += onLc >= 75.01
          ? 4000.0 + (onLc >= 75.25 ? 150.0 : 0.0)
          : (onLc / 75.01) * 2500.0;
      sc += cvdP >= 0.0752
          ? 1500.0 + (cvdP >= 0.078 ? 100.0 : 0.0)
          : (cvdP / 0.0752) * 900.0;
      return (sc, candOn);
    }

    var bestWax = primaryAccent;
    var bestOnWax = BistrePerceptualColor.bestOnAccent(primaryAccent);
    var bestScore = -1e9;
    for (final c in waxPool) {
      final (sc, onC) = evalWax(c);
      if (sc > bestScore) {
        bestScore = sc;
        bestWax = c;
        bestOnWax = onC;
      }
    }
    for (final nb in BistrePerceptualColor.srgbNeighbors(bestWax)) {
      final (sc, onC) = evalWax(nb);
      if (sc > bestScore) {
        bestScore = sc;
        bestWax = nb;
        bestOnWax = onC;
      }
    }
    return (bestWax, bestOnWax);
  }

  static Color _solveBrassAccent({
    required Color bestWax,
    required Color primaryAccent,
    required Color brassAccent,
    required bool isCustomAccent,
    required List<Color> surfaces,
    required double lCanv,
    required bool effectiveDark,
  }) {
    final (_, cwRaw, _) = BistrePerceptualColor.rgbToOklch(primaryAccent);
    final (lwFin, cwFin, hwFin) = BistrePerceptualColor.rgbToOklch(bestWax);
    final double lbTarget;
    final double cbTarget;
    final double hbTarget;
    if (isCustomAccent) {
      if (cwRaw < 0.015) {
        hbTarget = 75.0;
        cbTarget = 0.085;
      } else {
        final diffToBrass = ((75.0 - hwFin + 540.0) % 360.0) - 180.0;
        final hueShift = diffToBrass.abs() >= 18.0
            ? (diffToBrass > 0 ? 20.0 : -20.0)
            : (hwFin > 75.0 ? -20.0 : 20.0);
        hbTarget = (hwFin + hueShift + 360.0) % 360.0;
        cbTarget = math.max(
          0.065,
          math.min(0.18, cwFin > 0.05 ? cwFin * 0.88 : 0.085),
        );
      }
      lbTarget = lwFin + (effectiveDark ? -0.075 : 0.075);
    } else {
      (lbTarget, cbTarget, hbTarget) = BistrePerceptualColor.rgbToOklch(
        brassAccent,
      );
    }

    final lCandsB = <double>[];
    if (effectiveDark) {
      final lMinB = math.max(0.48, lCanv + 0.02);
      if (lbTarget > lCanv) lCandsB.add(lbTarget);
      for (var i = 0; i <= ((1.0 - lMinB) / 0.006).floor(); i++) {
        lCandsB.add(lMinB + i * 0.006);
      }
      lCandsB.add(1.0);
    } else {
      final lMaxB = math.min(0.62, lCanv - 0.02);
      if (lbTarget < lCanv) lCandsB.add(lbTarget);
      for (var i = 0; i <= (lMaxB / 0.006).floor(); i++) {
        lCandsB.add(i * 0.006);
      }
      lCandsB.add(0.0);
    }

    final waxLab = BistrePerceptualColor.rgbToOklab(bestWax);
    double evalBrass(Color candB) {
      final (minLcB, minWcB) = BistrePerceptualColor.minMetrics(
        candB,
        surfaces,
      );
      final deWax = BistrePerceptualColor.oklabDist(
        BistrePerceptualColor.rgbToOklab(candB),
        waxLab,
      );
      final (lbC, cbC, hbC) = BistrePerceptualColor.rgbToOklch(candB);
      final dhB = BistrePerceptualColor.hueDiff(hbC, hbTarget);
      final dhWax = BistrePerceptualColor.hueDiff(hbC, hwFin);
      var sB =
          -((cbC - cbTarget).abs() * 42.0 +
              dhB * 0.70 +
              (lbC - lbTarget).abs() * 4.2);
      if (isCustomAccent && cwFin > 0.02 && dhWax > 42.0) {
        sB -= (dhWax - 42.0) * 2.0;
      }
      sB += minWcB >= 4.502
          ? 4000.0 + (minWcB >= 4.53 ? 150.0 : 0.0)
          : (minWcB / 4.502) * 2200.0;
      sB += minLcB >= 60.01
          ? 4000.0 + (minLcB >= 60.25 ? 150.0 : 0.0)
          : (minLcB / 60.01) * 2500.0;
      if (deWax >= 0.0505 && deWax <= 0.25) {
        sB += 1400.0 + (deWax >= 0.060 && deWax <= 0.20 ? 160.0 : 0.0);
      } else if (deWax < 0.0505) {
        sB += (deWax / 0.0505) * 900.0;
      } else {
        sB += math.max(0.0, 1400.0 - (deWax - 0.25) * 800.0);
      }
      return sB;
    }

    final dhListB = isCustomAccent
        ? const <double>[0.0, 4.0, -4.0, 8.0, -8.0]
        : const <double>[0.0, 5.0, -5.0, 10.0, -10.0, 16.0, -16.0];
    final brassPool = <Color>{};
    for (final dhTry in dhListB) {
      final hTry = (hbTarget + dhTry + 360.0) % 360.0;
      for (final cScale in const <double>[
        1.06,
        1.0,
        0.96,
        0.90,
        0.82,
        0.72,
        0.58,
        0.42,
      ]) {
        final cbTry = cbTarget * cScale;
        final solvedB = BistrePerceptualColor.solveLForSurfaces(
          targetL: lbTarget,
          targetC: cbTry,
          targetH: hTry,
          surfaces: surfaces,
          isDark: effectiveDark,
          reqLc: 60.03,
          reqWcag: 4.503,
        );
        final lbS = BistrePerceptualColor.rgbToOklch(solvedB).$1;
        for (final lTry in <double>[
          lbS,
          lbS - 0.003,
          lbS + 0.003,
          ...lCandsB,
        ]) {
          if (lTry >= 0.0 && lTry <= 1.0) {
            brassPool.add(
              BistrePerceptualColor.oklchToColor(lTry, cbTry, hTry),
            );
          }
        }
      }
    }

    var bestBrass = brassAccent;
    var bestScore = -1e9;
    for (final c in brassPool) {
      final sB = evalBrass(c);
      if (sB > bestScore) {
        bestScore = sB;
        bestBrass = c;
      }
    }
    for (final nb in BistrePerceptualColor.srgbNeighbors(bestBrass)) {
      final sB = evalBrass(nb);
      if (sB > bestScore) {
        bestScore = sB;
        bestBrass = nb;
      }
    }
    return bestBrass;
  }

  static (Color, Color, Color) _solveStatusTriplet(
    List<Color> surfaces,
    bool isDark,
  ) {
    final stLo = isDark ? 0.50 : 0.0;
    final stHi = isDark ? 0.995 : 0.58;
    final okLs = isDark
        ? const [0.68, 0.71, 0.73, 0.75, 0.77, 0.80, 0.83, 0.86]
        : const [0.48, 0.45, 0.42, 0.39, 0.36, 0.32, 0.28, 0.24];
    final wnLs = isDark
        ? const [0.82, 0.84, 0.86, 0.88, 0.90, 0.93, 0.96]
        : const [0.52, 0.50, 0.48, 0.45, 0.42, 0.38];
    final erLs = isDark
        ? const [0.58, 0.62, 0.66, 0.68, 0.70, 0.73, 0.76]
        : const [0.42, 0.39, 0.36, 0.33, 0.30, 0.25, 0.20, 0.14];

    final okCands = <Color>[
      for (final l in okLs)
        for (final (c, h) in const [
          (0.185, 155.0),
          (0.165, 155.0),
          (0.175, 159.0),
          (0.175, 168.0),
          (0.165, 176.0),
        ])
          BistrePerceptualColor.solveLForSurfaces(
            targetL: l,
            targetC: c,
            targetH: h,
            surfaces: surfaces,
            isDark: isDark,
            reqLc: 60.05,
            reqWcag: 4.505,
            lBoundLow: stLo,
            lBoundHigh: stHi,
          ),
    ];
    final warnCands = <Color>[
      for (final l in wnLs)
        for (final (c, h) in const [
          (0.185, 75.0),
          (0.165, 75.0),
          (0.175, 79.0),
          (0.185, 92.0),
        ])
          BistrePerceptualColor.solveLForSurfaces(
            targetL: l,
            targetC: c,
            targetH: h,
            surfaces: surfaces,
            isDark: isDark,
            reqLc: 60.05,
            reqWcag: 4.505,
            lBoundLow: stLo,
            lBoundHigh: stHi,
          ),
    ];
    final errCands = <Color>[
      for (final l in erLs)
        for (final (c, h) in const [
          (0.205, 28.0),
          (0.185, 28.0),
          (0.195, 24.0),
          (0.205, 18.0),
        ])
          BistrePerceptualColor.solveLForSurfaces(
            targetL: l,
            targetC: c,
            targetH: h,
            surfaces: surfaces,
            isDark: isDark,
            reqLc: 60.05,
            reqWcag: 4.505,
            lBoundLow: stLo,
            lBoundHigh: stHi,
          ),
    ];

    if (!isDark) {
      final okWc = BistrePerceptualColor.solveLForSurfaces(
        targetL: stHi,
        targetC: 0.14,
        targetH: 155.0,
        surfaces: surfaces,
        isDark: false,
        reqLc: 0.0,
        reqWcag: 4.54,
        lBoundHigh: stHi,
      );
      final wnWc = BistrePerceptualColor.solveLForSurfaces(
        targetL: stHi,
        targetC: 0.14,
        targetH: 75.0,
        surfaces: surfaces,
        isDark: false,
        reqLc: 0.0,
        reqWcag: 4.54,
        lBoundHigh: stHi,
      );
      final erWc = BistrePerceptualColor.solveLForSurfaces(
        targetL: stHi,
        targetC: 0.16,
        targetH: 28.0,
        surfaces: surfaces,
        isDark: false,
        reqLc: 0.0,
        reqWcag: 4.54,
        lBoundHigh: stHi,
      );
      final lOkLim = BistrePerceptualColor.rgbToOklch(okWc).$1;
      final lWnLim = BistrePerceptualColor.rgbToOklch(wnWc).$1;
      final lErLim = BistrePerceptualColor.rgbToOklch(erWc).$1;
      if (lOkLim < 0.48) {
        errCands.addAll([
          BistrePerceptualColor.oklchToColor(0.0, 0.0, 28.0),
          BistrePerceptualColor.oklchToColor(
            math.max(0.068, lErLim * 0.22),
            0.16,
            28.0,
          ),
        ]);
        okCands.addAll([
          BistrePerceptualColor.oklchToColor(
            math.max(0.088, lOkLim * 0.50),
            0.14,
            155.0,
          ),
          BistrePerceptualColor.oklchToColor(
            math.max(0.098, lOkLim * 0.60),
            0.14,
            155.0,
          ),
        ]);
        warnCands.addAll([
          wnWc,
          BistrePerceptualColor.oklchToColor(
            math.max(0.115, lWnLim * 0.94),
            0.14,
            75.0,
          ),
        ]);
      }
    } else {
      final okWc = BistrePerceptualColor.solveLForSurfaces(
        targetL: stLo,
        targetC: 0.15,
        targetH: 155.0,
        surfaces: surfaces,
        isDark: true,
        reqLc: 0.0,
        reqWcag: 4.54,
        lBoundLow: stLo,
      );
      final wnWc = BistrePerceptualColor.solveLForSurfaces(
        targetL: stLo,
        targetC: 0.15,
        targetH: 75.0,
        surfaces: surfaces,
        isDark: true,
        reqLc: 0.0,
        reqWcag: 4.54,
        lBoundLow: stLo,
      );
      final erWc = BistrePerceptualColor.solveLForSurfaces(
        targetL: stLo,
        targetC: 0.17,
        targetH: 28.0,
        surfaces: surfaces,
        isDark: true,
        reqLc: 0.0,
        reqWcag: 4.54,
        lBoundLow: stLo,
      );
      final lOkLim = BistrePerceptualColor.rgbToOklch(okWc).$1;
      final lWnLim = BistrePerceptualColor.rgbToOklch(wnWc).$1;
      final lErLim = BistrePerceptualColor.rgbToOklch(erWc).$1;
      if (lOkLim > 0.76) {
        errCands.addAll([
          erWc,
          BistrePerceptualColor.oklchToColor(
            math.min(0.99, lErLim + (0.99 - lErLim) * 0.08),
            0.17,
            28.0,
          ),
        ]);
        okCands.add(
          BistrePerceptualColor.oklchToColor(
            math.min(0.99, lOkLim + (0.99 - lOkLim) * 0.48),
            0.15,
            155.0,
          ),
        );
        warnCands.add(
          BistrePerceptualColor.oklchToColor(
            math.min(0.995, lWnLim + (0.995 - lWnLim) * 0.92),
            0.15,
            75.0,
          ),
        );
      }
    }

    List<(Color, double, double, double, List<(double, double, double)>)> prep(
      List<Color> cands,
      double hRef,
    ) {
      final seen = <Color>{};
      final out =
          <(Color, double, double, double, List<(double, double, double)>)>[];
      for (final c in cands) {
        if (!seen.add(c)) continue;
        final (lcV, wcV) = BistrePerceptualColor.minMetrics(c, surfaces);
        final (_, cV, hV) = BistrePerceptualColor.rgbToOklch(c);
        final dh = cV > 0.01 ? BistrePerceptualColor.hueDiff(hV, hRef) : 0.0;
        out.add((
          c,
          lcV,
          wcV,
          cV * 20.0 - dh * 0.6,
          [
            BistrePerceptualColor.cvdOklab(c, 0),
            BistrePerceptualColor.cvdOklab(c, 1),
            BistrePerceptualColor.cvdOklab(c, 2),
          ],
        ));
      }
      return out;
    }

    final okPrep = prep(okCands, 155.0);
    final wnPrep = prep(warnCands, 75.0);
    final erPrep = prep(errCands, 28.0);
    var best = (okCands.first, warnCands.first, errCands.first);
    var bestScore = -1e9;
    for (final (okC, lcOk, wcOk, uOk, cvdOk) in okPrep) {
      for (final (wnC, lcWn, wcWn, uWn, cvdWn) in wnPrep) {
        final dOw = math.min(
          BistrePerceptualColor.oklabDist(cvdOk[0], cvdWn[0]),
          math.min(
            BistrePerceptualColor.oklabDist(cvdOk[1], cvdWn[1]),
            BistrePerceptualColor.oklabDist(cvdOk[2], cvdWn[2]),
          ),
        );
        for (final (erC, lcEr, wcEr, uEr, cvdEr) in erPrep) {
          final dOe = math.min(
            BistrePerceptualColor.oklabDist(cvdOk[0], cvdEr[0]),
            math.min(
              BistrePerceptualColor.oklabDist(cvdOk[1], cvdEr[1]),
              BistrePerceptualColor.oklabDist(cvdOk[2], cvdEr[2]),
            ),
          );
          final dWe = math.min(
            BistrePerceptualColor.oklabDist(cvdWn[0], cvdEr[0]),
            math.min(
              BistrePerceptualColor.oklabDist(cvdWn[1], cvdEr[1]),
              BistrePerceptualColor.oklabDist(cvdWn[2], cvdEr[2]),
            ),
          );
          final minD = math.min(dOw, math.min(dOe, dWe));
          final minLcAll = math.min(lcOk, math.min(lcWn, lcEr));
          final meanLcAll = (lcOk + lcWn + lcEr) / 3.0;
          final minWcAll = math.min(wcOk, math.min(wcWn, wcEr));
          var sc = uOk + uWn + uEr;
          sc += minWcAll >= 4.502
              ? 4000.0 + (minWcAll >= 4.53 ? 150.0 : 0.0)
              : (minWcAll / 4.502) * 2200.0;
          sc += minLcAll >= 60.01
              ? 4000.0 + (minLcAll >= 60.25 ? 150.0 : 0.0)
              : (minLcAll / 60.01) * 1800.0 + (meanLcAll / 60.01) * 700.0;
          sc += minD >= 0.0752
              ? 1500.0 +
                    (minD >= 0.079 ? 100.0 : 0.0) +
                    math.min(minD, 0.12) * 20.0
              : (minD / 0.0752) * 900.0;
          if (sc > bestScore) {
            bestScore = sc;
            best = (okC, wnC, erC);
          }
        }
      }
    }
    return best;
  }

  static Color _solveCodeBackground({
    required Color bgCanvas,
    required double lCanv,
    required double aCanv,
    required double bCanv,
    required double cCanv,
    required double hCanv,
    required bool effectiveDark,
  }) {
    final cCodeTarget = math.max(0.0, cCanv - math.min(0.003, cCanv * 0.05));
    final dirs = effectiveDark
        ? const <double>[1.0, -1.0]
        : const <double>[-1.0, 1.0];
    var bestCodeBg = bgCanvas;
    var bestCodeScore = -1e9;
    for (final dSign in dirs) {
      for (final dMag in const <double>[
        0.032,
        0.035,
        0.029,
        0.040,
        0.050,
        0.068,
        0.076,
      ]) {
        final lTryC = lCanv + dSign * dMag;
        if (lTryC < 0.0 || lTryC > 1.0) continue;
        final candCode = BistrePerceptualColor.oklchToColor(
          lTryC,
          cCodeTarget,
          hCanv,
        );
        final (lcAct, acAct, bcAct) = BistrePerceptualColor.rgbToOklab(
          candCode,
        );
        final dlAct = (lcAct - lCanv).abs();
        final cClash = math.sqrt(
          (acAct - aCanv) * (acAct - aCanv) + (bcAct - bCanv) * (bcAct - bCanv),
        );
        var scCode = -cClash * 100.0 - (dlAct - 0.032).abs() * 20.0;
        if (dlAct >= 0.014 && dlAct <= 0.082 && cClash <= 0.015) {
          scCode += 200.0;
          if (dlAct >= 0.020 && dlAct <= 0.065) scCode += 40.0;
          if (dSign == dirs.first &&
              ((effectiveDark && lcAct < 0.50) ||
                  (!effectiveDark && lcAct > 0.53))) {
            scCode += 10.0;
          }
        }
        if (scCode > bestCodeScore) {
          bestCodeScore = scCode;
          bestCodeBg = candCode;
        }
      }
    }
    return bestCodeBg;
  }
}
