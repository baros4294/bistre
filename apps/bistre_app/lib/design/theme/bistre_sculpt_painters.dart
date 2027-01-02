import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/widgets.dart';

import 'bistre_decorations.dart'
    show folioBorderColor, folioRecessedFill, isTouchPlatform;
import 'bistre_theme.dart';

/// Directional 3D physical bevel overlay painted around lifted slabs using
/// continuous superellipse geometry (top ivory or champagne-gold grazing
/// specular rim, warm tapered flanks, grounded lower chamfer lip).
/// Zero `saveLayer`, completely bypassed in High Contrast (`reducedEffects`).
class Folio3DBevelOverlay extends StatelessWidget {
  const Folio3DBevelOverlay({
    super.key,
    required this.child,
    this.radius = BistreRadius.card,
    this.topOnly = false,
    this.superellipse = false,
  });

  final Widget child;
  final BorderRadius radius;
  final bool topOnly;
  final bool superellipse;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    if (theme.reducedEffects) return child;
    return CustomPaint(
      foregroundPainter: _Folio3DBevelPainter(
        isDark: theme.isDark,
        accent: theme.accentBrass,
        radius: radius,
        topOnly: topOnly,
        superellipse: superellipse,
      ),
      child: child,
    );
  }
}

class _Folio3DBevelPainter extends CustomPainter {
  const _Folio3DBevelPainter({
    required this.isDark,
    required this.accent,
    required this.radius,
    required this.topOnly,
    required this.superellipse,
  });

  final bool isDark;
  final Color accent;
  final BorderRadius radius;
  final bool topOnly;
  final bool superellipse;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final rect = Offset.zero & size;

    // 1. Directional outer 3D bevel stroke (grazing champagne-gold top rim in
    // Dark candlelit lighting; crisp overhead ivory rim in Light).
    final bevelColors = isDark
        ? <Color>[
            const Color(0xFFF8DFB6).withValues(alpha: 0.52),
            accent.withValues(alpha: 0.22),
            const Color(0xFF14100C).withValues(alpha: 0.68),
          ]
        : <Color>[
            const Color(0xFFFFFFFF).withValues(alpha: 0.96),
            const Color(0xFFC5B398).withValues(alpha: 0.56),
            const Color(0xFF7A634A).withValues(alpha: 0.58),
          ];
    final outerPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: bevelColors,
        stops: const <double>[0.0, 0.36, 1.0],
      ).createShader(rect);

    // 2. Inset luminous top catchlight chamfer so the slab reads ~2.5 mm thick.
    final gleamColors = isDark
        ? <Color>[
            const Color(0xFFFFE8C0).withValues(alpha: 0.20),
            const Color(0x00000000),
            const Color(0xFF120E0A).withValues(alpha: topOnly ? 0.0 : 0.24),
          ]
        : <Color>[
            const Color(0xFFFFFFFF).withValues(alpha: 0.94),
            const Color(0x00FFFFFF),
            const Color(0xFF6B533B).withValues(alpha: topOnly ? 0.0 : 0.12),
          ];
    final innerPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.0
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: gleamColors,
        stops: const <double>[0.0, 0.26, 1.0],
      ).createShader(rect);

    if (superellipse) {
      canvas
        ..drawRSuperellipse(
          radius.toRSuperellipse(rect).deflate(0.6),
          outerPaint,
        )
        ..drawRSuperellipse(
          radius.toRSuperellipse(rect).deflate(1.75),
          innerPaint,
        );
    } else {
      canvas
        ..drawRRect(radius.toRRect(rect).deflate(0.6), outerPaint)
        ..drawRRect(radius.toRRect(rect).deflate(1.75), innerPaint);
    }
  }

  @override
  bool shouldRepaint(_Folio3DBevelPainter old) =>
      old.isDark != isDark ||
      old.accent != accent ||
      old.radius != radius ||
      old.topOnly != topOnly ||
      old.superellipse != superellipse;
}

/// Milled metallic satin-bronze 3D inner specular bevel for primary CTAs,
/// circular bronze orbs (Send, New chat, Stop, User coin), and engraved plaques.
/// On desktop pointer hover, sweeps a zero-idle-cost brushed champagne specular
/// catchlight smoothly across the surface (bypassed on touch, HC, reduced motion).
class FolioMetallicBevelOverlay extends StatefulWidget {
  const FolioMetallicBevelOverlay({
    super.key,
    required this.child,
    this.radius = BistreRadius.control,
    this.circular = false,
    this.engravedGroove = false,
    this.interactiveSheen = true,
  });

  final Widget child;
  final BorderRadius radius;
  final bool circular;
  final bool engravedGroove;
  final bool interactiveSheen;

  @override
  State<FolioMetallicBevelOverlay> createState() =>
      _FolioMetallicBevelOverlayState();
}

class _FolioMetallicBevelOverlayState extends State<FolioMetallicBevelOverlay> {
  ValueNotifier<Offset?>? _hoverNorm;

  @override
  void dispose() {
    _hoverNorm?.dispose();
    super.dispose();
  }

  void _updateHover(Offset localPos, Size size) {
    if (!size.isFinite || size.width <= 0 || size.height <= 0) return;
    final nx = ((localPos.dx / size.width) * 2.0 - 1.0).clamp(-1.0, 1.0);
    final ny = ((localPos.dy / size.height) * 2.0 - 1.0).clamp(-1.0, 1.0);
    final next = Offset(nx, ny);
    final n = _hoverNorm;
    if (n != null) {
      final prev = n.value;
      if (prev != null &&
          (prev.dx - nx).abs() < 0.025 &&
          (prev.dy - ny).abs() < 0.025) {
        return;
      }
      n.value = next;
    } else {
      _hoverNorm = ValueNotifier<Offset?>(next);
      if (mounted) setState(() {});
    }
  }

  void _clearHover() {
    if (_hoverNorm?.value != null) _hoverNorm!.value = null;
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    if (theme.reducedEffects) return widget.child;
    final enableSheen =
        widget.interactiveSheen &&
        !isTouchPlatform &&
        !BistreMotion.shouldReduceMotion(context);
    final painted = CustomPaint(
      foregroundPainter: _FolioMetallicBevelPainter(
        isDark: theme.isDark,
        radius: widget.radius,
        circular: widget.circular,
        engravedGroove: widget.engravedGroove,
        hoverNorm: enableSheen ? _hoverNorm : null,
      ),
      child: widget.child,
    );
    if (!enableSheen) return painted;
    return MouseRegion(
      opaque: false,
      onHover: (e) {
        final box = context.findRenderObject();
        if (box is RenderBox && box.hasSize) {
          _updateHover(e.localPosition, box.size);
        }
      },
      onExit: (_) => _clearHover(),
      child: painted,
    );
  }
}

class _FolioMetallicBevelPainter extends CustomPainter {
  _FolioMetallicBevelPainter({
    required this.isDark,
    required this.radius,
    required this.circular,
    required this.engravedGroove,
    required this.hoverNorm,
  }) : super(repaint: hoverNorm);

  final bool isDark;
  final BorderRadius radius;
  final bool circular;
  final bool engravedGroove;
  final ValueListenable<Offset?>? hoverNorm;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final rect = Offset.zero & size;

    // Pointer-responsive brushed-bronze specular sheen on desktop hover (zero saveLayer).
    final pointer = hoverNorm?.value;
    if (pointer != null) {
      final sheenPaint = Paint()
        ..shader = RadialGradient(
          center: Alignment(pointer.dx * 0.85, pointer.dy * 0.85),
          radius: circular ? 0.95 : 0.72,
          colors: <Color>[
            (isDark ? const Color(0xFFFFF5DE) : const Color(0xFFFFF9EC))
                .withValues(alpha: isDark ? 0.28 : 0.30),
            const Color(0xFFFFEAC4).withValues(alpha: isDark ? 0.10 : 0.11),
            const Color(0x00FFFFFF),
          ],
          stops: const <double>[0.0, 0.45, 1.0],
        ).createShader(rect);
      if (circular) {
        final r = size.shortestSide * 0.5;
        if (r > 1.0) canvas.drawCircle(rect.center, r, sheenPaint);
      } else {
        canvas.drawRRect(radius.toRRect(rect), sheenPaint);
      }
    }

    // Crisp machined metallic chamfer: sunlit top edge, warm sides, grounded lower bevel.
    final bevelPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.1
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: <Color>[
          (isDark ? const Color(0xFFFFF6E4) : const Color(0xFFFFF3DA))
              .withValues(alpha: isDark ? 0.58 : 0.66),
          const Color(0xFFE0AC6D).withValues(alpha: 0.18),
          const Color(0xFF281104).withValues(alpha: isDark ? 0.46 : 0.38),
        ],
        stops: const <double>[0.0, 0.36, 1.0],
      ).createShader(rect);

    // Fine top specular hairline directly inside the chamfer.
    final topGlint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.9
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: <Color>[
          const Color(0xFFFFFFFF).withValues(alpha: isDark ? 0.30 : 0.42),
          const Color(0x00FFFFFF),
          const Color(0xFFFFE5B8).withValues(alpha: isDark ? 0.10 : 0.12),
        ],
        stops: const <double>[0.0, 0.30, 1.0],
      ).createShader(rect);

    if (circular) {
      final center = rect.center;
      final r = (size.shortestSide * 0.5) - 1.05;
      if (r <= 1.0) return;
      canvas.drawCircle(center, r, bevelPaint);
      canvas.drawCircle(center, r - 1.0, topGlint);
    } else {
      final rr = radius.toRRect(rect);
      canvas.drawRRect(rr.deflate(0.85), bevelPaint);
      canvas.drawRRect(rr.deflate(1.75), topGlint);
      if (engravedGroove && size.height >= 34 && size.width >= 80) {
        // Double-stepped machined bronze nameplate inner groove.
        final groovePaint = Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 0.75
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: <Color>[
              const Color(0xFF2A1204).withValues(alpha: isDark ? 0.34 : 0.28),
              const Color(0xFFFFF2D4).withValues(alpha: isDark ? 0.22 : 0.28),
            ],
          ).createShader(rect);
        canvas.drawRRect(rr.deflate(3.1), groovePaint);
      }
    }
  }

  @override
  bool shouldRepaint(_FolioMetallicBevelPainter old) =>
      old.isDark != isDark ||
      old.radius != radius ||
      old.circular != circular ||
      old.engravedGroove != engravedGroove ||
      old.hoverNorm != hoverNorm;
}

/// True 3D carved inset well painter rendering crisp directional inner shadows
/// along the top & side interior walls plus a bright lower catch-edge lip.
/// Used for inputs, search bars, code bodies, dropdown wells, and segmented troughs.
class FolioCarvedWell extends StatelessWidget {
  const FolioCarvedWell({
    super.key,
    required this.child,
    this.radius = BistreRadius.card,
    this.fill,
    this.borderColor,
    this.outerShadows,
    this.depth = 1.0,
    this.walnut = false,
    this.drawBorder = true,
  });

  final Widget child;
  final BorderRadius radius;
  final Color? fill;
  final Color? borderColor;
  final List<BoxShadow>? outerShadows;
  final double depth;
  final bool walnut;
  final bool drawBorder;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final bg = fill ?? folioRecessedFill(theme);
    final border = borderColor ?? folioBorderColor(theme);
    if (theme.reducedEffects) {
      return DecoratedBox(
        decoration: BoxDecoration(
          color: bg,
          borderRadius: radius,
          border: drawBorder ? Border.all(color: border) : null,
          boxShadow: outerShadows,
        ),
        child: child,
      );
    }
    Widget well = CustomPaint(
      painter: _CarvedWellBasePainter(
        isDark: theme.isDark,
        fill: bg,
        walnut: walnut,
        radius: radius,
        drawBottomLip: drawBorder,
      ),
      foregroundPainter: _CarvedInnerShadowPainter(
        isDark: theme.isDark,
        borderColor: border,
        radius: radius,
        depth: depth,
        walnut: walnut,
        drawBorder: drawBorder,
      ),
      child: radius == BorderRadius.zero
          ? child
          : ClipRSuperellipse(borderRadius: radius, child: child),
    );
    if (outerShadows != null && outerShadows!.isNotEmpty) {
      well = DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: radius,
          boxShadow: outerShadows,
        ),
        child: well,
      );
    }
    return well;
  }
}

class _CarvedWellBasePainter extends CustomPainter {
  const _CarvedWellBasePainter({
    required this.isDark,
    required this.fill,
    required this.walnut,
    required this.radius,
    required this.drawBottomLip,
  });

  final bool isDark;
  final Color fill;
  final bool walnut;
  final BorderRadius radius;
  final bool drawBottomLip;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final rect = Offset.zero & size;
    final rse = radius.toRSuperellipse(rect);

    if (drawBottomLip) {
      // Crisp luminous bottom specular lip directly beneath the carved opening.
      final lipColor = isDark
          ? const Color(0xFFF5DBB3).withValues(alpha: 0.16)
          : const Color(0xFFFFFFFF).withValues(alpha: 0.88);
      canvas.drawRSuperellipse(
        rse.shift(const Offset(0, 0.9)),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 0.95
          ..color = lipColor,
      );
    }

    final colors = walnut
        ? (isDark
              ? const <Color>[
                  Color(0xFF191410),
                  Color(0xFF211A14),
                  Color(0xFF2A2119),
                ]
              : const <Color>[
                  Color(0xFF3E2616),
                  Color(0xFF563823),
                  Color(0xFF6B4830),
                ])
        : <Color>[
            Color.lerp(
              fill,
              isDark ? const Color(0xFF181410) : const Color(0xFF4A3420),
              isDark ? 0.22 : 0.036,
            )!,
            fill,
            Color.lerp(
              fill,
              isDark ? const Color(0xFF3E3429) : const Color(0xFFFFFFFF),
              isDark ? 0.14 : 0.28,
            )!,
          ];
    canvas.drawRSuperellipse(
      rse,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: colors,
          stops: const <double>[0.0, 0.24, 1.0],
        ).createShader(rect),
    );

    // Delicate oiled-walnut grain striations inside carved walnut channels.
    if (walnut) {
      canvas.save();
      canvas.clipRSuperellipse(rse);
      final grainDark = Paint()
        ..color = const Color(0xFF1F1108)
            .withValues(alpha: isDark ? 0.22 : 0.18)
        ..strokeWidth = 0.9;
      final grainWarm = Paint()
        ..color = const Color(0xFFD6A876)
            .withValues(alpha: isDark ? 0.07 : 0.10)
        ..strokeWidth = 0.7;
      for (var y = 3.0; y < size.height; y += 5.5) {
        canvas.drawLine(Offset(0, y), Offset(size.width, y + 0.6), grainDark);
        canvas.drawLine(
          Offset(0, y + 2.2),
          Offset(size.width, y + 1.8),
          grainWarm,
        );
      }
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(_CarvedWellBasePainter old) =>
      old.isDark != isDark ||
      old.fill != fill ||
      old.walnut != walnut ||
      old.radius != radius ||
      old.drawBottomLip != drawBottomLip;
}

class _CarvedInnerShadowPainter extends CustomPainter {
  const _CarvedInnerShadowPainter({
    required this.isDark,
    required this.borderColor,
    required this.radius,
    required this.depth,
    required this.walnut,
    required this.drawBorder,
  });

  final bool isDark;
  final Color borderColor;
  final BorderRadius radius;
  final double depth;
  final bool walnut;
  final bool drawBorder;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final rect = Offset.zero & size;
    final rse = radius.toRSuperellipse(rect);

    canvas.save();
    canvas.clipRSuperellipse(rse);

    // Inverted frame path casts a clean directional inward shadow from top & side rims.
    final outerBounds = rect.inflate(14.0);
    final holePath = Path()..addRSuperellipse(rse);
    final framePath = Path.combine(
      PathOperation.difference,
      Path()..addRect(outerBounds),
      holePath,
    );

    final shadowTone = isDark
        ? const Color(0xFF16120E)
        : (walnut ? const Color(0xFF1B0D05) : const Color(0xFF3A2515));
    final d = depth.clamp(0.5, 1.2);

    // Calibrated optical inset shadow: crisp carved recess without bruising light fills.
    canvas.save();
    canvas.translate(0.0, 1.65 * d);
    canvas.drawPath(
      framePath,
      Paint()
        ..color = shadowTone.withValues(
          alpha: (isDark ? 0.42 : (walnut ? 0.42 : 0.115)) * d,
        )
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, 2.35 * d),
    );
    canvas.restore();

    // Fine ambient-occlusion crease directly under the top milled edge.
    canvas.save();
    canvas.translate(0.0, 0.70 * d);
    canvas.drawPath(
      framePath,
      Paint()
        ..color = shadowTone.withValues(
          alpha: (isDark ? 0.34 : (walnut ? 0.30 : 0.088)) * d,
        )
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, 0.75 * d),
    );
    canvas.restore();

    canvas.restore();

    if (!drawBorder) return;

    // Directional recessed border (subtle darker top rim, warm luminous bottom catch-edge).
    final topBorder = isDark
        ? const Color(0xFF16120E).withValues(alpha: 0.64)
        : Color.lerp(borderColor, const Color(0xFF4A311B), 0.28)!;
    final botBorder = isDark
        ? const Color(0xFFF5DBB3).withValues(alpha: 0.22)
        : Color.lerp(borderColor, const Color(0xFFFFFFFF), 0.52)!;
    canvas.drawRSuperellipse(
      rse.deflate(0.5),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.0
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: <Color>[topBorder, borderColor, botBorder],
          stops: const <double>[0.0, 0.42, 1.0],
        ).createShader(rect),
    );
  }

  @override
  bool shouldRepaint(_CarvedInnerShadowPainter old) =>
      old.isDark != isDark ||
      old.borderColor != borderColor ||
      old.radius != radius ||
      old.depth != depth ||
      old.walnut != walnut ||
      old.drawBorder != drawBorder;
}
