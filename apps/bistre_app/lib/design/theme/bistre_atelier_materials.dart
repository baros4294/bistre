import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

import 'bistre_decorations.dart';
import 'bistre_theme.dart';

export 'bistre_sculpt_painters.dart';

/// Pre-baked `96x96` seamless cotton-rag / oiled-walnut grain `ImageShader`
/// cache. Renders the entire viewport in a single GPU `drawRect` call (~36 KB
/// per `(isDark, subtle)` entry) instead of per-tile CPU point/line loops.
final class _PaperGrainTileCache {
  _PaperGrainTileCache._();

  static const int tilePx = 96;
  static final Float64List _identityMatrix = Float64List.fromList(<double>[
    1,
    0,
    0,
    0,
    0,
    1,
    0,
    0,
    0,
    0,
    1,
    0,
    0,
    0,
    0,
    1,
  ]);
  static final Map<(bool, bool), ({ui.Image image, ui.ImageShader shader})>
  _ready = <(bool, bool), ({ui.Image image, ui.ImageShader shader})>{};
  static final Set<(bool, bool)> _loading = <(bool, bool)>{};
  static int _generation = 0;
  static final ValueNotifier<int> readyRevision = ValueNotifier<int>(0);

  static ui.ImageShader? shaderFor({
    required bool isDark,
    required bool subtle,
  }) {
    final key = (isDark, subtle);
    final cached = _ready[key];
    if (cached != null) return cached.shader;
    if (_loading.add(key)) {
      final gen = _generation;
      final pixels = _generateTileRgba(isDark: isDark, subtle: subtle);
      ui.decodeImageFromPixels(
        pixels,
        tilePx,
        tilePx,
        ui.PixelFormat.rgba8888,
        (image) {
          if (gen != _generation) {
            image.dispose();
            return;
          }
          _loading.remove(key);
          final prev = _ready[key];
          final shader = ui.ImageShader(
            image,
            ui.TileMode.repeated,
            ui.TileMode.repeated,
            _identityMatrix,
          );
          _ready[key] = (image: image, shader: shader);
          prev?.shader.dispose();
          prev?.image.dispose();
          readyRevision.value++;
        },
      );
    }
    return null;
  }

  static void clear() {
    _generation++;
    for (final entry in _ready.values) {
      entry.shader.dispose();
      entry.image.dispose();
    }
    _ready.clear();
    _loading.clear();
  }

  static Uint8List _generateTileRgba({
    required bool isDark,
    required bool subtle,
  }) {
    final buf = Uint8List(tilePx * tilePx * 4);
    final rng = math.Random(4294);
    final strength = subtle ? 0.52 : 1.0;

    final darkInk = isDark ? const Color(0xFFF2DFC2) : const Color(0xFF4A331E);
    final dR = (darkInk.r * 255.0).round();
    final dG = (darkInk.g * 255.0).round();
    final dB = (darkInk.b * 255.0).round();
    final darkDotA = (isDark ? 0.026 : 0.036) * strength;
    final lightDotA = (isDark ? 0.018 : 0.085) * strength;
    final darkFiberA = (isDark ? 0.020 : 0.028) * strength;
    final lightFiberA = (isDark ? 0.014 : 0.062) * strength;

    void blendPixel(int x, int y, int r, int g, int b, double a) {
      if (a <= 0.0) return;
      final wx = x % tilePx;
      final wy = y % tilePx;
      final idx = (wy * tilePx + wx) * 4;
      final sa = a.clamp(0.0, 1.0);
      final da = buf[idx + 3] / 255.0;
      final outA = sa + da * (1.0 - sa);
      if (outA <= 0.0) return;
      // Premultiplied RGBA8888 accumulation for crisp Skia ImageShader blending.
      final inv = 1.0 - sa;
      final outR = (r * sa + buf[idx] * inv).round().clamp(0, 255);
      final outG = (g * sa + buf[idx + 1] * inv).round().clamp(0, 255);
      final outB = (b * sa + buf[idx + 2] * inv).round().clamp(0, 255);
      buf[idx] = outR;
      buf[idx + 1] = outG;
      buf[idx + 2] = outB;
      buf[idx + 3] = (outA * 255.0).round().clamp(0, 255);
    }

    const grainCount = 170;
    for (var i = 0; i < grainCount; i++) {
      final dx = (rng.nextDouble() * tilePx).floor();
      final dy = (rng.nextDouble() * tilePx).floor();
      final lx = (rng.nextDouble() * tilePx).floor();
      final ly = (rng.nextDouble() * tilePx).floor();
      blendPixel(dx, dy, dR, dG, dB, darkDotA);
      blendPixel(lx, ly, 255, 255, 255, lightDotA);
    }

    for (var i = 0; i < 34; i++) {
      final x0 = rng.nextDouble() * tilePx;
      final y0 = rng.nextDouble() * tilePx;
      final len = 2.4 + rng.nextDouble() * 4.8;
      final angle = (rng.nextDouble() - 0.5) * 0.55;
      final darkTone = rng.nextBool();
      final steps = len.ceil().clamp(2, 10);
      final cosA = math.cos(angle);
      final sinA = math.sin(angle);
      final r = darkTone ? dR : 255;
      final g = darkTone ? dG : 255;
      final b = darkTone ? dB : 255;
      final a = darkTone ? darkFiberA : lightFiberA;
      for (var s = 0; s <= steps; s++) {
        final t = s / steps;
        final px = (x0 + cosA * len * t).floor();
        final py = (y0 + sinA * len * t).floor();
        blendPixel(px, py, r, g, b, a);
      }
    }
    return buf;
  }
}

/// Releases cached `96x96` paper grain `ui.Image` GPU textures on deep idle.
void clearPaperGrainTileCache() => _PaperGrainTileCache.clear();

@visibleForTesting
void clearPaperGrainTileCacheForTest() => _PaperGrainTileCache.clear();

/// Subtle tactile cotton-rag paper / oiled-walnut studio atmosphere painted
/// behind the Desk, Floating Folio Sheet, Onboarding, and lifted sheets using
/// a single cached `96x96` `ImageShader` draw call (zero `RepaintBoundary`
/// offscreen texture churn, bypassed cleanly in High Contrast).
class BistrePaperAtmosphere extends StatelessWidget {
  const BistrePaperAtmosphere({
    super.key,
    required this.child,
    this.baseColor,
    this.vignette = true,
    this.subtle = false,
  });

  final Widget child;
  final Color? baseColor;
  final bool vignette;
  final bool subtle;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final bg = baseColor ?? theme.bgSurface;
    if (theme.reducedEffects) {
      return ColoredBox(color: bg, child: child);
    }
    return CustomPaint(
      painter: _PaperLinenPainter(
        baseColor: bg,
        isDark: theme.isDark,
        accent: theme.accentBrass,
        vignette: vignette,
        subtle: subtle,
      ),
      child: child,
    );
  }
}

class _PaperLinenPainter extends CustomPainter {
  _PaperLinenPainter({
    required this.baseColor,
    required this.isDark,
    required this.accent,
    required this.vignette,
    required this.subtle,
  }) : super(repaint: _PaperGrainTileCache.readyRevision);

  final Color baseColor;
  final bool isDark;
  final Color accent;
  final bool vignette;
  final bool subtle;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final rect = Offset.zero & size;
    canvas.drawRect(rect, Paint()..color = baseColor);

    if (vignette) {
      final glowCenter = Offset(size.width * 0.5, size.height * 0.14);
      final glowRadius = math.max(size.width, size.height) * 0.92;
      final glowColor = isDark
          ? accent.withValues(alpha: 0.075)
          : const Color(0xFFFFFFFF).withValues(alpha: 0.44);
      final edgeShade = isDark
          ? const Color(0xFF14100C).withValues(alpha: 0.16)
          : BistreHsv.shiftOklchLightness(
              baseColor,
              -0.36,
            ).withValues(alpha: 0.075);
      canvas.drawRect(
        rect,
        Paint()
          ..shader = RadialGradient(
            center: Alignment(
              (glowCenter.dx / size.width) * 2 - 1,
              (glowCenter.dy / size.height) * 2 - 1,
            ),
            radius: glowRadius / math.max(size.width, size.height),
            colors: <Color>[
              glowColor,
              baseColor.withValues(alpha: 0),
              edgeShade,
            ],
            stops: const <double>[0.0, 0.52, 1.0],
          ).createShader(rect),
      );
    }

    final shader = _PaperGrainTileCache.shaderFor(
      isDark: isDark,
      subtle: subtle,
    );
    if (shader != null) {
      canvas.drawRect(rect, Paint()..shader = shader);
    }
  }

  @override
  bool shouldRepaint(_PaperLinenPainter old) =>
      old.baseColor != baseColor ||
      old.isDark != isDark ||
      old.accent != accent ||
      old.vignette != vignette ||
      old.subtle != subtle;
}

/// Perceptual OKLCH overhead cardstock / oiled-walnut dome gradient for subtly
/// lifted slabs and pushable keycap faces (returns `null` in High Contrast).
LinearGradient? folioCardSurfaceGradient(BistreThemeData theme, {Color? base}) {
  if (theme.reducedEffects) return null;
  final c = base ?? theme.bgElevated;
  final top = theme.isDark
      ? BistreHsv.shiftOklchLightness(c, 0.036)
      : BistreHsv.shiftOklchLightness(c, 0.016);
  final upperMid = theme.isDark
      ? BistreHsv.shiftOklchLightness(c, 0.014)
      : BistreHsv.shiftOklchLightness(c, 0.007);
  final bottom = theme.isDark
      ? BistreHsv.shiftOklchLightness(c, -0.026)
      : BistreHsv.shiftOklchLightness(c, -0.018);
  return LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: <Color>[top, upperMid, c, bottom],
    stops: const <double>[0.0, 0.24, 0.58, 1.0],
  );
}

/// Sculpted 3D domed radial metallic sheen for circular seals (Send orb, New
/// chat button, User avatar coin, Stop orb), derived in OKLCH from [baseColor]
/// so Custom Color Studio accents render cleanly without hue drift.
RadialGradient? satinBronzeOrbGradient(
  BistreThemeData theme, {
  Color? baseColor,
  bool hovered = false,
  bool pressed = false,
}) {
  if (theme.reducedEffects) return null;
  final base = baseColor ?? theme.accentWax;
  final spec = BistreHsv.shiftOklchLightness(
    base,
    pressed ? 0.08 : (hovered ? 0.26 : 0.21),
  );
  final mid = BistreHsv.shiftOklchLightness(base, pressed ? 0.02 : 0.09);
  final deep = BistreHsv.shiftOklchLightness(base, pressed ? -0.18 : -0.14);
  return RadialGradient(
    center: const Alignment(-0.32, -0.38),
    radius: 0.92,
    colors: <Color>[spec, mid, base, deep],
    stops: const <double>[0.0, 0.30, 0.68, 1.0],
  );
}

/// Architectural double-line bookplate filigree 3D frame with delicate inward
/// scalloped corner notches wrapping Bistre's signature cards (Tool Approval,
/// Onboarding Quick Setup, Assistant Editor). Uses Skia-fast `RRect`.
Widget folioFiligreeFrame(
  BistreThemeData theme, {
  Key? key,
  required Widget child,
  double radius = BistreRadius.r14,
  Color? fill,
  List<BoxShadow>? shadows,
  double inset = 4.5,
}) {
  final outerRadius = BorderRadius.all(Radius.circular(radius));
  final innerClipRadius = BorderRadius.all(
    Radius.circular(math.max(0, radius - 1)),
  );
  final outerBorder = theme.reducedEffects
      ? theme.borderControl
      : BistreHsv.blendOver(
          theme.accentWax.withValues(alpha: theme.isDark ? 0.36 : 0.26),
          folioBorderColor(theme),
        );
  final innerHairline = theme.isDark
      ? theme.accentBrass.withValues(alpha: 0.28)
      : theme.accentWax.withValues(alpha: 0.24);
  Widget framed = ClipRRect(
    borderRadius: innerClipRadius,
    child: Folio3DBevelOverlay(radius: innerClipRadius, child: child),
  );
  if (!theme.reducedEffects) {
    framed = CustomPaint(
      foregroundPainter: _FiligreeBookplatePainter(
        color: innerHairline,
        inset: inset,
        notchRadius: math.min(6.0, math.max(3.5, radius * 0.40)),
      ),
      child: framed,
    );
  }
  return DecoratedBox(
    key: key,
    decoration: BoxDecoration(
      color: theme.reducedEffects ? (fill ?? theme.bgElevated) : null,
      gradient: folioCardSurfaceGradient(theme, base: fill),
      borderRadius: outerRadius,
      border: Border.all(color: outerBorder),
      boxShadow: shadows ?? folioFloatingShadows(theme),
    ),
    child: framed,
  );
}

class _FiligreeBookplatePainter extends CustomPainter {
  const _FiligreeBookplatePainter({
    required this.color,
    required this.inset,
    required this.notchRadius,
  });

  final Color color;
  final double inset;
  final double notchRadius;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.width <= inset * 2 + notchRadius * 2) return;
    if (size.height <= inset * 2 + notchRadius * 2) return;
    final l = inset;
    final t = inset;
    final r = size.width - inset;
    final b = size.height - inset;
    final n = notchRadius;
    final nr = Radius.circular(n);

    final path = Path()
      ..moveTo(l + n, t)
      ..lineTo(r - n, t)
      ..arcToPoint(Offset(r, t + n), radius: nr, clockwise: false)
      ..lineTo(r, b - n)
      ..arcToPoint(Offset(r - n, b), radius: nr, clockwise: false)
      ..lineTo(l + n, b)
      ..arcToPoint(Offset(l, b - n), radius: nr, clockwise: false)
      ..lineTo(l, t + n)
      ..arcToPoint(Offset(l + n, t), radius: nr, clockwise: false)
      ..close();

    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.85
        ..color = color,
    );
  }

  @override
  bool shouldRepaint(_FiligreeBookplatePainter old) =>
      old.color != color ||
      old.inset != inset ||
      old.notchRadius != notchRadius;
}

/// Delicate editorial bookbinding turn separator: tapered warm hairline rule
/// centered on an antique-brass diamond colophon ornament.
Widget folioColophonDivider(BistreThemeData theme) => SizedBox(
  height: 12,
  width: double.infinity,
  child: CustomPaint(
    painter: _ColophonDividerPainter(
      ruleColor: theme.reducedEffects
          ? theme.borderControl
          : theme.borderHairline,
      ornamentColor: theme.reducedEffects
          ? theme.borderControl
          : theme.accentBrass.withValues(alpha: theme.isDark ? 0.62 : 0.56),
      reducedEffects: theme.reducedEffects,
    ),
  ),
);

class _ColophonDividerPainter extends CustomPainter {
  const _ColophonDividerPainter({
    required this.ruleColor,
    required this.ornamentColor,
    required this.reducedEffects,
  });

  final Color ruleColor;
  final Color ornamentColor;
  final bool reducedEffects;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final cy = size.height * 0.5;
    final cx = size.width * 0.5;
    if (reducedEffects || size.width < 48) {
      canvas.drawLine(
        Offset(0, cy),
        Offset(size.width, cy),
        Paint()
          ..color = ruleColor
          ..strokeWidth = 1.0,
      );
      return;
    }
    const gap = 10.0;
    final leftRect = Rect.fromLTWH(0, cy - 0.5, cx - gap, 1.0);
    final rightRect = Rect.fromLTWH(
      cx + gap,
      cy - 0.5,
      size.width - (cx + gap),
      1.0,
    );
    canvas
      ..drawRect(
        leftRect,
        Paint()
          ..shader = LinearGradient(
            colors: <Color>[ruleColor.withValues(alpha: 0), ruleColor],
            stops: const <double>[0.0, 0.32],
          ).createShader(leftRect),
      )
      ..drawRect(
        rightRect,
        Paint()
          ..shader = LinearGradient(
            colors: <Color>[ruleColor, ruleColor.withValues(alpha: 0)],
            stops: const <double>[0.68, 1.0],
          ).createShader(rightRect),
      );
    const r = 2.6;
    final diamond = Path()
      ..moveTo(cx, cy - r)
      ..lineTo(cx + r, cy)
      ..lineTo(cx, cy + r)
      ..lineTo(cx - r, cy)
      ..close();
    canvas.drawPath(diamond, Paint()..color = ornamentColor);
  }

  @override
  bool shouldRepaint(_ColophonDividerPainter old) =>
      old.ruleColor != ruleColor ||
      old.ornamentColor != ornamentColor ||
      old.reducedEffects != reducedEffects;
}

/// Sculpted dove-tail notched brushed-bronze ribbon bookmark for Side Question cards.
Widget folioRibbonBookmark(BistreThemeData theme) => SizedBox(
  width: 15,
  height: 20,
  child: CustomPaint(
    painter: _RibbonBookmarkPainter(
      theme: theme,
      reducedEffects: theme.reducedEffects,
    ),
  ),
);

class _RibbonBookmarkPainter extends CustomPainter {
  const _RibbonBookmarkPainter({
    required this.theme,
    required this.reducedEffects,
  });

  final BistreThemeData theme;
  final bool reducedEffects;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final w = size.width;
    final h = size.height;
    final path = Path()
      ..moveTo(2, 0)
      ..lineTo(w - 2, 0)
      ..quadraticBezierTo(w, 0, w, 2.5)
      ..lineTo(w, h)
      ..lineTo(w * 0.5, h - 4.5)
      ..lineTo(0, h)
      ..lineTo(0, 2.5)
      ..quadraticBezierTo(0, 0, 2, 0)
      ..close();
    if (!reducedEffects) {
      final shadowInk = theme.isDark
          ? theme.scrim
          : BistreHsv.shiftOklchLightness(theme.accentWax, -0.35);
      canvas
        ..drawPath(
          path.shift(const Offset(0, 2.0)),
          Paint()
            ..color = shadowInk.withValues(alpha: theme.isDark ? 0.34 : 0.12),
        )
        ..drawPath(
          path.shift(const Offset(0, 1.0)),
          Paint()
            ..color = shadowInk.withValues(alpha: theme.isDark ? 0.44 : 0.18),
        );
    }
    final fillPaint = Paint();
    if (reducedEffects) {
      fillPaint.color = theme.accentWax;
    } else {
      final accent = theme.accentWax;
      fillPaint.shader = LinearGradient(
        colors: <Color>[
          BistreHsv.shiftOklchLightness(accent, -0.05),
          BistreHsv.shiftOklchLightness(accent, 0.12),
          BistreHsv.shiftOklchLightness(accent, -0.08),
        ],
      ).createShader(Offset.zero & size);
    }
    canvas.drawPath(path, fillPaint);
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.75
        ..color = reducedEffects
            ? theme.borderControl
            : BistreHsv.shiftOklchLightness(
                theme.accentWax,
                theme.isDark ? 0.18 : -0.18,
              ).withValues(alpha: 0.65),
    );
  }

  @override
  bool shouldRepaint(_RibbonBookmarkPainter old) =>
      old.theme != theme || old.reducedEffects != reducedEffects;
}

/// Sculpted 3D domed circular medallion plaque for signature headers, derived
/// from `theme.accentWax` in OKLCH so Custom Color Studio themes stay cohesive.
Widget folioBrassMedallion(
  BistreThemeData theme, {
  required Widget child,
  double size = 34.0,
}) {
  if (theme.reducedEffects) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.bgSurface,
        shape: BoxShape.circle,
        border: Border.all(color: theme.borderControl),
      ),
      child: SizedBox.square(
        dimension: size,
        child: Center(child: child),
      ),
    );
  }
  final accent = theme.accentWax;
  final shadowTint = theme.isDark
      ? theme.scrim
      : BistreHsv.shiftOklchLightness(accent, -0.30);
  return DecoratedBox(
    decoration: BoxDecoration(
      shape: BoxShape.circle,
      gradient: RadialGradient(
        center: const Alignment(-0.34, -0.38),
        radius: 0.92,
        colors: theme.isDark
            ? <Color>[
                BistreHsv.shiftOklchLightness(accent, -0.12),
                BistreHsv.shiftOklchLightness(accent, -0.28),
                BistreHsv.shiftOklchLightness(accent, -0.44),
              ]
            : <Color>[
                BistreHsv.shiftOklchLightness(accent, 0.42),
                BistreHsv.shiftOklchLightness(accent, 0.22),
                BistreHsv.shiftOklchLightness(accent, 0.04),
              ],
      ),
      border: Border.all(
        color: BistreHsv.shiftOklchLightness(
          accent,
          theme.isDark ? 0.0 : -0.08,
        ).withValues(alpha: 0.85),
        width: 1.15,
      ),
      boxShadow: <BoxShadow>[
        BoxShadow(
          color: shadowTint.withValues(alpha: theme.isDark ? 0.48 : 0.22),
          blurRadius: 7,
          offset: const Offset(0, 2.5),
        ),
        BoxShadow(
          color: shadowTint.withValues(alpha: theme.isDark ? 0.36 : 0.14),
          blurRadius: 2,
          offset: const Offset(0, 1),
        ),
      ],
    ),
    child: Padding(
      padding: const EdgeInsetsDirectional.all(2.5),
      child: DecoratedBox(
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(
            color: BistreHsv.shiftOklchLightness(
              accent,
              theme.isDark ? 0.22 : 0.45,
            ).withValues(alpha: 0.52),
            width: 0.9,
          ),
        ),
        child: SizedBox.square(
          dimension: size - 5,
          child: Center(child: child),
        ),
      ),
    ),
  );
}

/// Sculpted triple-ring embossed porcelain wax medallion (`84x84`) for Onboarding.
Widget folioPorcelainMedallion(
  BistreThemeData theme, {
  required Widget child,
  double size = 84.0,
}) {
  if (theme.reducedEffects) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.bgSurface,
        shape: BoxShape.circle,
        border: Border.all(color: theme.borderControl, width: 1.5),
      ),
      child: SizedBox.square(
        dimension: size,
        child: Center(child: child),
      ),
    );
  }
  final base = theme.bgElevated;
  final shadowTint = theme.isDark
      ? theme.scrim
      : BistreHsv.shiftOklchLightness(theme.inkPrimary, 0.05);
  return DecoratedBox(
    decoration: BoxDecoration(
      shape: BoxShape.circle,
      gradient: LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: <Color>[
          BistreHsv.shiftOklchLightness(base, theme.isDark ? 0.06 : 0.015),
          base,
          BistreHsv.shiftOklchLightness(base, theme.isDark ? -0.05 : -0.06),
        ],
      ),
      border: Border.all(color: folioBorderColor(theme), width: 1.25),
      boxShadow: <BoxShadow>[
        BoxShadow(
          color: shadowTint.withValues(alpha: theme.isDark ? 0.48 : 0.14),
          blurRadius: 16,
          spreadRadius: -1,
          offset: const Offset(0, 6),
        ),
        BoxShadow(
          color: shadowTint.withValues(alpha: theme.isDark ? 0.36 : 0.10),
          blurRadius: 3.5,
          offset: const Offset(0, 1.5),
        ),
      ],
    ),
    child: Padding(
      padding: const EdgeInsetsDirectional.all(5.5),
      child: DecoratedBox(
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: <Color>[
              BistreHsv.shiftOklchLightness(base, theme.isDark ? -0.04 : -0.07),
              BistreHsv.shiftOklchLightness(base, theme.isDark ? 0.02 : -0.01),
            ],
          ),
          border: Border.all(
            color: theme.accentWax.withValues(
              alpha: theme.isDark ? 0.34 : 0.24,
            ),
            width: 0.9,
          ),
        ),
        child: Padding(
          padding: const EdgeInsetsDirectional.all(3.5),
          child: DecoratedBox(
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: theme.bgCanvas,
              border: Border.all(
                color:
                    (theme.isDark
                            ? BistreHsv.shiftOklchLightness(
                                theme.accentBrass,
                                0.15,
                              )
                            : const Color(0xFFFFFFFF))
                        .withValues(alpha: theme.isDark ? 0.20 : 0.82),
              ),
            ),
            child: SizedBox.square(
              dimension: size - 18,
              child: Center(child: child),
            ),
          ),
        ),
      ),
    ),
  );
}
