import 'package:flutter/widgets.dart';

import 'bistre_decorations.dart' show folioBorderColor, folioRecessedFill;
import 'bistre_theme.dart';

/// Directional 3D physical bevel overlay painted around lifted slabs (top ivory
/// or champagne-gold specular rim, warm side edges, grounded lower lip shade).
/// Zero `saveLayer`, completely bypassed in High Contrast (`reducedEffects`).
class Folio3DBevelOverlay extends StatelessWidget {
  const Folio3DBevelOverlay({
    super.key,
    required this.child,
    this.radius = BistreRadius.card,
    this.topOnly = false,
  });

  final Widget child;
  final BorderRadius radius;
  final bool topOnly;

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
  });

  final bool isDark;
  final Color accent;
  final BorderRadius radius;
  final bool topOnly;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final rect = Offset.zero & size;
    final outer = radius.toRRect(rect).deflate(0.6);
    final inner = radius.toRRect(rect).deflate(1.7);

    // 1. Directional outer 3D bevel stroke (lit overhead, grounded at bottom).
    final bevelColors = isDark
        ? <Color>[
            const Color(0xFFF6DAB0).withValues(alpha: 0.38),
            accent.withValues(alpha: 0.16),
            const Color(0xFF1A1511).withValues(alpha: 0.58),
          ]
        : <Color>[
            const Color(0xFFFFFFFF).withValues(alpha: 0.92),
            const Color(0xFFC5B196).withValues(alpha: 0.54),
            const Color(0xFF816A50).withValues(alpha: 0.54),
          ];
    final outerPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.15
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: bevelColors,
        stops: const <double>[0.0, 0.42, 1.0],
      ).createShader(rect);
    canvas.drawRRect(outer, outerPaint);

    // 2. Inset luminous top catchlight rim so the slab reads ~2 mm thick.
    final gleamColors = isDark
        ? <Color>[
            const Color(0xFFFBE4BC).withValues(alpha: 0.16),
            const Color(0x00000000),
            const Color(0x00000000),
          ]
        : <Color>[
            const Color(0xFFFFFFFF).withValues(alpha: 0.88),
            const Color(0x00FFFFFF),
            const Color(0xFF6B533B).withValues(alpha: topOnly ? 0.0 : 0.09),
          ];
    final innerPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.95
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: gleamColors,
        stops: const <double>[0.0, 0.28, 1.0],
      ).createShader(rect);
    canvas.drawRRect(inner, innerPaint);
  }

  @override
  bool shouldRepaint(_Folio3DBevelPainter old) =>
      old.isDark != isDark ||
      old.accent != accent ||
      old.radius != radius ||
      old.topOnly != topOnly;
}

/// Milled metallic satin-bronze 3D inner specular bevel for primary CTAs,
/// circular bronze orbs (Send, New chat, User coin), and engraved plaques.
class FolioMetallicBevelOverlay extends StatelessWidget {
  const FolioMetallicBevelOverlay({
    super.key,
    required this.child,
    this.radius = BistreRadius.control,
    this.circular = false,
  });

  final Widget child;
  final BorderRadius radius;
  final bool circular;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    if (theme.reducedEffects) return child;
    return CustomPaint(
      foregroundPainter: _FolioMetallicBevelPainter(
        isDark: theme.isDark,
        radius: radius,
        circular: circular,
      ),
      child: child,
    );
  }
}

class _FolioMetallicBevelPainter extends CustomPainter {
  const _FolioMetallicBevelPainter({
    required this.isDark,
    required this.radius,
    required this.circular,
  });

  final bool isDark;
  final BorderRadius radius;
  final bool circular;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final rect = Offset.zero & size;
    // Crisp machined metallic chamfer: sunlit top edge, clean sides, subtle lower bevel.
    final bevelPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.05
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: <Color>[
          (isDark ? const Color(0xFFFFF4DE) : const Color(0xFFFFF1D4))
              .withValues(alpha: isDark ? 0.48 : 0.56),
          const Color(0xFFDDA86A).withValues(alpha: 0.14),
          const Color(0xFF281104).withValues(alpha: isDark ? 0.42 : 0.34),
        ],
        stops: const <double>[0.0, 0.38, 1.0],
      ).createShader(rect);

    // Fine top specular hairline directly inside the chamfer (zero foggy radial blob).
    final topGlint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.85
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: <Color>[
          const Color(0xFFFFFFFF).withValues(alpha: isDark ? 0.24 : 0.34),
          const Color(0x00FFFFFF),
        ],
        stops: const <double>[0.0, 0.26],
      ).createShader(rect);

    if (circular) {
      final center = rect.center;
      final r = (size.shortestSide * 0.5) - 1.1;
      if (r <= 1.0) return;
      canvas.drawCircle(center, r, bevelPaint);
      canvas.drawCircle(center, r - 0.9, topGlint);
    } else {
      canvas.drawRRect(radius.toRRect(rect).deflate(0.85), bevelPaint);
      canvas.drawRRect(radius.toRRect(rect).deflate(1.75), topGlint);
    }
  }

  @override
  bool shouldRepaint(_FolioMetallicBevelPainter old) =>
      old.isDark != isDark || old.radius != radius || old.circular != circular;
}

/// True 3D carved inset well painter rendering real GPU-blurred inner shadows
/// along the top & side interior walls plus a bright lower catch-edge lip.
/// Used for inputs, search bars, code bodies, dropdown wells, and segmented troughs.
class FolioCarvedWell extends StatelessWidget {
  const FolioCarvedWell({
    super.key,
    required this.child,
    this.radius = BistreRadius.card,
    this.fill,
    this.borderColor,
    this.depth = 1.0,
    this.walnut = false,
  });

  final Widget child;
  final BorderRadius radius;
  final Color? fill;
  final Color? borderColor;
  final double depth;
  final bool walnut;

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
          border: Border.all(color: border),
        ),
        child: child,
      );
    }
    return CustomPaint(
      painter: _CarvedWellBasePainter(
        isDark: theme.isDark,
        fill: bg,
        walnut: walnut,
        radius: radius,
      ),
      foregroundPainter: _CarvedInnerShadowPainter(
        isDark: theme.isDark,
        borderColor: border,
        radius: radius,
        depth: depth,
        walnut: walnut,
      ),
      child: ClipRRect(borderRadius: radius, child: child),
    );
  }
}

class _CarvedWellBasePainter extends CustomPainter {
  const _CarvedWellBasePainter({
    required this.isDark,
    required this.fill,
    required this.walnut,
    required this.radius,
  });

  final bool isDark;
  final Color fill;
  final bool walnut;
  final BorderRadius radius;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final rect = Offset.zero & size;
    final rrect = radius.toRRect(rect);

    // Bright bottom specular outer lip directly beneath the carved opening.
    final lipColor = isDark
        ? const Color(0xFFF3D9B1).withValues(alpha: 0.14)
        : const Color(0xFFFFFFFF).withValues(alpha: 0.88);
    canvas.drawRRect(
      rrect.shift(const Offset(0, 1.0)),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.0
        ..color = lipColor,
    );

    final colors = walnut
        ? (isDark
              ? const <Color>[
                  Color(0xFF171310),
                  Color(0xFF1E1914),
                  Color(0xFF261F18),
                ]
              : const <Color>[
                  Color(0xFF3E281A),
                  Color(0xFF543926),
                  Color(0xFF664833),
                ])
        : <Color>[
            Color.lerp(
              fill,
              isDark ? const Color(0xFF15120F) : const Color(0xFF422C1A),
              isDark ? 0.24 : 0.085,
            )!,
            fill,
            Color.lerp(
              fill,
              isDark ? const Color(0xFF3A3026) : const Color(0xFFFFFFFF),
              isDark ? 0.10 : 0.34,
            )!,
          ];
    canvas.drawRRect(
      rrect,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: colors,
          stops: const <double>[0.0, 0.30, 1.0],
        ).createShader(rect),
    );
  }

  @override
  bool shouldRepaint(_CarvedWellBasePainter old) =>
      old.isDark != isDark ||
      old.fill != fill ||
      old.walnut != walnut ||
      old.radius != radius;
}

class _CarvedInnerShadowPainter extends CustomPainter {
  const _CarvedInnerShadowPainter({
    required this.isDark,
    required this.borderColor,
    required this.radius,
    required this.depth,
    required this.walnut,
  });

  final bool isDark;
  final Color borderColor;
  final BorderRadius radius;
  final double depth;
  final bool walnut;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final rect = Offset.zero & size;
    final rrect = radius.toRRect(rect);

    canvas.save();
    canvas.clipRRect(rrect);

    // Inverted frame path casts a true blurred inward shadow from top & side rims.
    final outerBounds = rect.inflate(18.0);
    final holePath = Path()..addRRect(rrect);
    final framePath = Path.combine(
      PathOperation.difference,
      Path()..addRect(outerBounds),
      holePath,
    );

    final shadowTone = isDark
        ? const Color(0xFF13100D)
        : (walnut ? const Color(0xFF1E0F06) : const Color(0xFF3A2312));

    // Soft primary carved inner depth shadow (offset downward from overhead light).
    canvas.save();
    canvas.translate(0.0, 2.6 * depth);
    canvas.drawPath(
      framePath,
      Paint()
        ..color = shadowTone.withValues(
          alpha:
              (isDark ? 0.56 : (walnut ? 0.42 : 0.19)) * depth.clamp(0.6, 1.3),
        )
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, 4.2 * depth),
    );
    canvas.restore();

    // Tight crisp ambient-occlusion crease along the upper inner wall.
    canvas.save();
    canvas.translate(0.3, 1.0 * depth);
    canvas.drawPath(
      framePath,
      Paint()
        ..color = shadowTone.withValues(
          alpha:
              (isDark ? 0.48 : (walnut ? 0.34 : 0.15)) * depth.clamp(0.6, 1.3),
        )
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, 1.3 * depth),
    );
    canvas.restore();

    canvas.restore();

    // Directional recessed border (darker top rim, lighter warm bottom catch-edge).
    final topBorder = isDark
        ? const Color(0xFF15120F).withValues(alpha: 0.72)
        : Color.lerp(borderColor, const Color(0xFF4A311B), 0.36)!;
    final botBorder = isDark
        ? const Color(0xFFF3D9B1).withValues(alpha: 0.22)
        : Color.lerp(borderColor, const Color(0xFFFFFFFF), 0.52)!;
    canvas.drawRRect(
      rrect.deflate(0.5),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.05
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: <Color>[topBorder, borderColor, botBorder],
          stops: const <double>[0.0, 0.45, 1.0],
        ).createShader(rect),
    );
  }

  @override
  bool shouldRepaint(_CarvedInnerShadowPainter old) =>
      old.isDark != isDark ||
      old.borderColor != borderColor ||
      old.radius != radius ||
      old.depth != depth ||
      old.walnut != walnut;
}
