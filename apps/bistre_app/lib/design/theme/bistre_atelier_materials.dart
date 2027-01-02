import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

import 'bistre_decorations.dart';
import 'bistre_theme.dart';

export 'bistre_sculpt_painters.dart';

/// Subtle tactile cotton-rag paper / oiled-walnut studio atmosphere painted
/// behind the Desk, Floating Folio Sheet, Onboarding, and lifted sheets
/// (`RepaintBoundary`-isolated, zero per-frame allocations, bypassed in HC).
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
    return Stack(
      fit: StackFit.passthrough,
      children: [
        Positioned.fill(
          child: RepaintBoundary(
            child: IgnorePointer(
              child: CustomPaint(
                painter: _PaperLinenPainter(
                  baseColor: bg,
                  isDark: theme.isDark,
                  accent: theme.accentBrass,
                  vignette: vignette,
                  subtle: subtle,
                ),
              ),
            ),
          ),
        ),
        child,
      ],
    );
  }
}

class _PaperLinenPainter extends CustomPainter {
  const _PaperLinenPainter({
    required this.baseColor,
    required this.isDark,
    required this.accent,
    required this.vignette,
    required this.subtle,
  });

  final Color baseColor;
  final bool isDark;
  final Color accent;
  final bool vignette;
  final bool subtle;

  static const double _kTile = 96.0;

  // Pre-baked deterministic isotropic cotton-rag micro-grain point clouds
  // (dark tooth + bright tooth) and delicate organic silk fibers per 96x96 tile.
  static final ({
    Float32List darkDots,
    Float32List lightDots,
    List<(double, double, double, double, bool)> fibers,
  })
  _kTileData = _buildTileData();

  static ({
    Float32List darkDots,
    Float32List lightDots,
    List<(double, double, double, double, bool)> fibers,
  })
  _buildTileData() {
    final rng = math.Random(4294);
    const grainCount = 170;
    final dark = Float32List(grainCount * 2);
    final light = Float32List(grainCount * 2);
    for (var i = 0; i < grainCount; i++) {
      dark[i * 2] = rng.nextDouble() * _kTile;
      dark[i * 2 + 1] = rng.nextDouble() * _kTile;
      light[i * 2] = rng.nextDouble() * _kTile;
      light[i * 2 + 1] = rng.nextDouble() * _kTile;
    }
    final fibers = List<(double, double, double, double, bool)>.unmodifiable(
      List.generate(34, (_) {
        final x = rng.nextDouble() * _kTile;
        final y = rng.nextDouble() * _kTile;
        final len = 2.4 + rng.nextDouble() * 4.8;
        final angle = (rng.nextDouble() - 0.5) * 0.55;
        return (
          x,
          y,
          len * math.cos(angle),
          len * math.sin(angle),
          rng.nextBool(),
        );
      }),
    );
    return (darkDots: dark, lightDots: light, fibers: fibers);
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final rect = Offset.zero & size;
    canvas.drawRect(rect, Paint()..color = baseColor);

    if (vignette) {
      final glowCenter = Offset(size.width * 0.5, size.height * 0.14);
      final glowRadius = math.max(size.width, size.height) * 0.92;
      final glowColor = isDark
          ? accent.withValues(alpha: 0.085)
          : const Color(0xFFFFFFFF).withValues(alpha: 0.48);
      final edgeShade = isDark
          ? const Color(0xFF16120E).withValues(alpha: 0.18)
          : const Color(0xFF3E2916).withValues(alpha: 0.082);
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

    // Authentic organic cotton-rag micro-grain (Light) / satin walnut tooth (Dark).
    final fiberInk = isDark ? const Color(0xFFF2DFC2) : const Color(0xFF4A331E);
    final strength = subtle ? 0.52 : 1.0;
    final darkGrainPaint = Paint()
      ..strokeWidth = 1.0
      ..strokeCap = StrokeCap.square
      ..color = fiberInk.withValues(alpha: (isDark ? 0.026 : 0.036) * strength);
    final lightGrainPaint = Paint()
      ..strokeWidth = 1.0
      ..strokeCap = StrokeCap.square
      ..color = const Color(0xFFFFFFFF)
          .withValues(alpha: (isDark ? 0.018 : 0.085) * strength);
    final fiberDark = Paint()
      ..strokeWidth = 0.65
      ..strokeCap = StrokeCap.round
      ..color = fiberInk.withValues(alpha: (isDark ? 0.020 : 0.028) * strength);
    final fiberLight = Paint()
      ..strokeWidth = 0.65
      ..strokeCap = StrokeCap.round
      ..color = const Color(0xFFFFFFFF)
          .withValues(alpha: (isDark ? 0.014 : 0.062) * strength);

    final cols = (size.width / _kTile).ceil();
    final rows = (size.height / _kTile).ceil();
    final data = _kTileData;
    for (var r = 0; r < rows; r++) {
      final by = r * _kTile;
      for (var c = 0; c < cols; c++) {
        final bx = c * _kTile;
        canvas.save();
        canvas.translate(bx, by);
        canvas.drawRawPoints(
          ui.PointMode.points,
          data.darkDots,
          darkGrainPaint,
        );
        canvas.drawRawPoints(
          ui.PointMode.points,
          data.lightDots,
          lightGrainPaint,
        );
        for (final (fx, fy, dx, dy, darkTone) in data.fibers) {
          canvas.drawLine(
            Offset(fx, fy),
            Offset(fx + dx, fy + dy),
            darkTone ? fiberDark : fiberLight,
          );
        }
        canvas.restore();
      }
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

/// Physical overhead cardstock / candlelit oiled-walnut studio dome gradient
/// for lifted slabs (returns `null` in High Contrast / `reducedEffects`).
LinearGradient? folioCardSurfaceGradient(BistreThemeData theme, {Color? base}) {
  if (theme.reducedEffects) return null;
  final c = base ?? theme.bgElevated;
  final top = theme.isDark
      ? Color.lerp(c, const Color(0xFF4C3F32), 0.34)!
      : Color.lerp(c, const Color(0xFFFFFFFF), 0.72)!;
  final upperMid = theme.isDark
      ? Color.lerp(c, const Color(0xFF362C23), 0.24)!
      : Color.lerp(c, const Color(0xFFFFFEFB), 0.32)!;
  final bottom = theme.isDark
      ? Color.lerp(c, const Color(0xFF1A1511), 0.32)!
      : Color.lerp(c, const Color(0xFFE3D7C3), 0.30)!;
  return LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: <Color>[top, upperMid, c, bottom],
    stops: const <double>[0.0, 0.24, 0.54, 1.0],
  );
}

/// True 3D domed radial metallic bronze sheen for circular seals (Send orb,
/// New chat button, User avatar coin, Stop orb).
RadialGradient? satinBronzeOrbGradient(
  BistreThemeData theme, {
  Color? baseColor,
  bool hovered = false,
  bool pressed = false,
}) {
  if (theme.reducedEffects) return null;
  final base = baseColor ?? theme.accentWax;
  final spec = Color.lerp(
    base,
    theme.isDark ? const Color(0xFFFFF9EC) : const Color(0xFFFFF3DA),
    pressed ? 0.18 : (hovered ? 0.62 : 0.54),
  )!;
  final mid = Color.lerp(
    base,
    theme.isDark ? const Color(0xFFF5D5A6) : const Color(0xFFE0A765),
    pressed ? 0.04 : 0.22,
  )!;
  final deep = Color.lerp(
    base,
    theme.isDark ? const Color(0xFF4A290D) : const Color(0xFF381A06),
    pressed ? 0.42 : 0.36,
  )!;
  return RadialGradient(
    center: const Alignment(-0.32, -0.38),
    radius: 0.92,
    colors: <Color>[spec, mid, base, deep],
    stops: const <double>[0.0, 0.30, 0.68, 1.0],
  );
}

/// Recessed pressed-into-paper well decoration for BoxDecoration-only callers.
BoxDecoration folioRecessedWellDecoration(
  BistreThemeData theme, {
  BorderRadius? radius,
  Color? fill,
  Color? borderColor,
  List<BoxShadow>? boxShadow,
}) {
  final bg = fill ?? folioRecessedFill(theme);
  final rad = radius ?? BistreRadius.card;
  final border = borderColor ?? folioBorderColor(theme);
  if (theme.reducedEffects) {
    return BoxDecoration(
      color: bg,
      borderRadius: rad,
      border: Border.all(color: border),
      boxShadow: boxShadow,
    );
  }
  final topShade = Color.lerp(
    bg,
    theme.isDark ? const Color(0xFF15120F) : const Color(0xFF3A2616),
    theme.isDark ? 0.24 : 0.085,
  )!;
  final bottomLift = Color.lerp(
    bg,
    theme.isDark ? const Color(0xFF3E3328) : const Color(0xFFFFFFFF),
    theme.isDark ? 0.14 : 0.42,
  )!;
  return BoxDecoration(
    gradient: LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      colors: <Color>[topShade, bg, bottomLift],
      stops: const <double>[0.0, 0.28, 1.0],
    ),
    borderRadius: rad,
    border: Border.all(color: border),
    boxShadow: boxShadow,
  );
}

/// Deep carved walnut-espresso recessed track decoration.
BoxDecoration folioWalnutTrackDecoration(
  BistreThemeData theme, {
  BorderRadius? radius,
}) {
  final rad = radius ?? BistreRadius.card;
  if (theme.reducedEffects) {
    return BoxDecoration(
      color: theme.bgSurface,
      borderRadius: rad,
      border: Border.all(color: theme.borderControl),
    );
  }
  return BoxDecoration(
    gradient: LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      colors: theme.isDark
          ? const <Color>[
              Color(0xFF171310),
              Color(0xFF1E1914),
              Color(0xFF251E18),
            ]
          : const <Color>[
              Color(0xFF3E281A),
              Color(0xFF543926),
              Color(0xFF664833),
            ],
      stops: const <double>[0.0, 0.45, 1.0],
    ),
    borderRadius: rad,
    border: Border.all(
      color: theme.isDark ? const Color(0xFF3C2F22) : const Color(0xFF321E12),
    ),
    boxShadow: <BoxShadow>[
      BoxShadow(
        color: (theme.isDark ? theme.scrim : const Color(0xFF2B180B))
            .withValues(alpha: theme.isDark ? 0.45 : 0.18),
        blurRadius: 5,
        offset: const Offset(0, 1.5),
      ),
    ],
  );
}

/// Architectural double-line bookplate filigree 3D frame with delicate inward
/// scalloped corner notches wrapping Bistre's signature cards (Tool Approval,
/// Onboarding Quick Setup, Assistant Editor).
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
          theme.accentWax.withValues(alpha: theme.isDark ? 0.40 : 0.28),
          folioBorderColor(theme),
        );
  final innerHairline = theme.isDark
      ? theme.accentBrass.withValues(alpha: 0.32)
      : theme.accentWax.withValues(alpha: 0.26);
  Widget framed = ClipRSuperellipse(
    borderRadius: innerClipRadius,
    child: Folio3DBevelOverlay(
      radius: innerClipRadius,
      superellipse: true,
      child: child,
    ),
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
    decoration: ShapeDecoration(
      color: theme.reducedEffects ? (fill ?? theme.bgElevated) : null,
      gradient: folioCardSurfaceGradient(theme, base: fill),
      shape: RoundedSuperellipseBorder(
        borderRadius: outerRadius,
        side: BorderSide(color: outerBorder),
      ),
      shadows: shadows ?? folioFloatingShadows(theme),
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

    // Classic bookplate filigree rectangle with inward scalloped corner notches.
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
      canvas.drawPath(
        path.shift(const Offset(0, 1.8)),
        Paint()
          ..color = (theme.isDark ? theme.scrim : const Color(0xFF2E1808))
              .withValues(alpha: theme.isDark ? 0.54 : 0.24)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2.2),
      );
    }
    final fillPaint = Paint();
    if (reducedEffects) {
      fillPaint.color = theme.accentWax;
    } else {
      fillPaint.shader = LinearGradient(
        colors: theme.isDark
            ? const <Color>[
                Color(0xFFA06E38),
                Color(0xFFE4B474),
                Color(0xFFB47F44),
              ]
            : const <Color>[
                Color(0xFF7B481B),
                Color(0xFFBD8447),
                Color(0xFF734217),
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
            : (theme.isDark ? const Color(0xFFF3D29D) : const Color(0xFF562E0D))
                  .withValues(alpha: 0.65),
    );
  }

  @override
  bool shouldRepaint(_RibbonBookmarkPainter old) =>
      old.theme != theme || old.reducedEffects != reducedEffects;
}

/// Sculpted 3D domed circular antique-brass medallion plaque for signature headers.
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
  return DecoratedBox(
    decoration: BoxDecoration(
      shape: BoxShape.circle,
      gradient: RadialGradient(
        center: const Alignment(-0.34, -0.38),
        radius: 0.92,
        colors: theme.isDark
            ? const <Color>[
                Color(0xFF9C7242),
                Color(0xFF634220),
                Color(0xFF2D1C0E),
              ]
            : const <Color>[
                Color(0xFFFFF0CF),
                Color(0xFFE0B173),
                Color(0xFFA06A31),
              ],
      ),
      border: Border.all(
        color: theme.isDark ? const Color(0xFFC89962) : const Color(0xFF7D5023),
        width: 1.15,
      ),
      boxShadow: <BoxShadow>[
        BoxShadow(
          color: (theme.isDark ? theme.scrim : const Color(0xFF3E230E))
              .withValues(alpha: theme.isDark ? 0.56 : 0.28),
          blurRadius: 8,
          offset: const Offset(0, 3),
        ),
        BoxShadow(
          color: (theme.isDark ? theme.scrim : const Color(0xFF3E230E))
              .withValues(alpha: theme.isDark ? 0.42 : 0.16),
          blurRadius: 2.5,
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
            color:
                (theme.isDark
                        ? const Color(0xFFF5D8A8)
                        : const Color(0xFFFFFAF0))
                    .withValues(alpha: 0.55),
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
  return DecoratedBox(
    decoration: BoxDecoration(
      shape: BoxShape.circle,
      gradient: LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: theme.isDark
            ? const <Color>[
                Color(0xFF382E25),
                Color(0xFF282019),
                Color(0xFF1D1712),
              ]
            : const <Color>[
                Color(0xFFFFFEFA),
                Color(0xFFF3ECDE),
                Color(0xFFE3D7C2),
              ],
      ),
      border: Border.all(
        color: theme.isDark ? const Color(0xFF5A4837) : const Color(0xFFD5C6AE),
        width: 1.25,
      ),
      boxShadow: <BoxShadow>[
        BoxShadow(
          color: (theme.isDark ? theme.scrim : const Color(0xFF3A2412))
              .withValues(alpha: theme.isDark ? 0.56 : 0.16),
          blurRadius: 18,
          spreadRadius: -1,
          offset: const Offset(0, 7),
        ),
        BoxShadow(
          color: (theme.isDark ? theme.scrim : const Color(0xFF2B180A))
              .withValues(alpha: theme.isDark ? 0.44 : 0.12),
          blurRadius: 4,
          offset: const Offset(0, 2),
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
            colors: theme.isDark
                ? const <Color>[Color(0xFF1E1813), Color(0xFF2B221A)]
                : const <Color>[Color(0xFFE2D6C1), Color(0xFFFAF5EA)],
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
              color: theme.isDark
                  ? const Color(0xFF231C16)
                  : const Color(0xFFF6F1E5),
              border: Border.all(
                color:
                    (theme.isDark
                            ? const Color(0xFFF5D8A8)
                            : const Color(0xFFFFFFFF))
                        .withValues(alpha: theme.isDark ? 0.22 : 0.85),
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
