import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart'
    show ValueListenable, debugPrint, visibleForTesting;
import 'package:flutter/widgets.dart';

import 'bistre_decorations.dart'
    show folioBorderColor, folioRecessedFill, isTouchPlatform;
import 'bistre_theme.dart';
import 'lazy_font_gate.dart' show CodeHighlightGate;

/// Lazy loader for the analytical SDF rounded-box carved-well fragment shader
/// (`shaders/carved_well.frag`). Keeps Frame 0 and headless tests instant via a
/// zero-blur analytical gradient fallback until the GPU shader compiles once.
final class FolioCarvedShaderRegistry {
  FolioCarvedShaderRegistry._();

  static const String assetPath = 'shaders/carved_well.frag';
  static ui.FragmentProgram? _program;
  static Future<void>? _inFlight;
  static bool _failed = false;
  static final ValueNotifier<int> readyRevision = ValueNotifier<int>(0);

  static ui.FragmentProgram? maybeProgram() {
    final existing = _program;
    if (existing != null) return existing;
    if (!CodeHighlightGate.isReady) return null;
    if (_inFlight == null && !_failed) {
      _inFlight = ui.FragmentProgram.fromAsset(assetPath).then(
        (prog) {
          _program = prog;
          _inFlight = null;
          readyRevision.value++;
        },
        onError: (Object err) {
          _inFlight = null;
          _failed = true;
          debugPrint('[bistre] carved_well shader unavailable: $err');
        },
      );
    }
    return null;
  }

  /// Triggers the one-time async GPU fragment shader compile during idle time.
  static Future<void> warmUp() {
    maybeProgram();
    return _inFlight ?? Future<void>.value();
  }

  @visibleForTesting
  static void resetForTest() {
    _program = null;
    _inFlight = null;
    _failed = false;
  }
}

/// Directional 3D physical bevel overlay painted around lifted slabs and
/// pushable keycaps using Skia fast-path `RRect` strokes (refined top catchlight
/// rim, soft flanks, grounded lower lip; zero `saveLayer`, zero `RSuperellipse`,
/// bypassed in High Contrast).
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
        surface: theme.bgElevated,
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
    required this.surface,
    required this.radius,
    required this.topOnly,
  });

  final bool isDark;
  final Color accent;
  final Color surface;
  final BorderRadius radius;
  final bool topOnly;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final rect = Offset.zero & size;

    // Refined overhead studio catchlight derived from active palette in OKLCH:
    // warm champagne-ivory top edge without harsh dark-mode neon glare.
    final topRim = isDark
        ? Color.lerp(
            accent,
            const Color(0xFFFFF4E0),
            0.52,
          )!.withValues(alpha: 0.28)
        : const Color(0xFFFFFFFF).withValues(alpha: 0.90);
    final midFlank = isDark
        ? accent.withValues(alpha: 0.11)
        : BistreHsv.shiftOklchLightness(surface, -0.18).withValues(alpha: 0.34);
    final bottomEdge = isDark
        ? BistreHsv.shiftOklchLightness(surface, -0.06).withValues(alpha: 0.58)
        : BistreHsv.shiftOklchLightness(surface, -0.34).withValues(alpha: 0.36);

    final outerPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.05
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: <Color>[topRim, midFlank, bottomEdge],
        stops: const <double>[0.0, 0.34, 1.0],
      ).createShader(rect);

    final innerPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.9
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: isDark
            ? <Color>[
                Color.lerp(
                  accent,
                  const Color(0xFFFFF4E0),
                  0.60,
                )!.withValues(alpha: 0.12),
                const Color(0x00000000),
                const Color(0xFF14110E).withValues(alpha: topOnly ? 0.0 : 0.18),
              ]
            : <Color>[
                const Color(0xFFFFFFFF).withValues(alpha: 0.78),
                const Color(0x00FFFFFF),
                BistreHsv.shiftOklchLightness(
                  surface,
                  -0.40,
                ).withValues(alpha: topOnly ? 0.0 : 0.08),
              ],
        stops: const <double>[0.0, 0.24, 1.0],
      ).createShader(rect);

    final rr = radius.toRRect(rect);
    canvas
      ..drawRRect(rr.deflate(0.55), outerPaint)
      ..drawRRect(rr.deflate(1.55), innerPaint);
  }

  @override
  bool shouldRepaint(_Folio3DBevelPainter old) =>
      old.isDark != isDark ||
      old.accent != accent ||
      old.surface != surface ||
      old.radius != radius ||
      old.topOnly != topOnly;
}

/// Milled metallic 3D inner specular bevel for primary pushable CTAs and
/// circular orbs (Send, New chat, Stop, User coin). On desktop hover, sweeps a
/// zero-idle-cost brushed metallic catchlight across the face.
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
        accent: theme.accentWax,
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
    required this.accent,
    required this.radius,
    required this.circular,
    required this.engravedGroove,
    required this.hoverNorm,
  }) : super(repaint: hoverNorm);

  final bool isDark;
  final Color accent;
  final BorderRadius radius;
  final bool circular;
  final bool engravedGroove;
  final ValueListenable<Offset?>? hoverNorm;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final rect = Offset.zero & size;
    final lightTint = BistreHsv.shiftOklchLightness(accent, 0.34);
    final darkTint = BistreHsv.shiftOklchLightness(accent, -0.28);

    final pointer = hoverNorm?.value;
    if (pointer != null) {
      final sheenPaint = Paint()
        ..shader = RadialGradient(
          center: Alignment(pointer.dx * 0.85, pointer.dy * 0.85),
          radius: circular ? 0.95 : 0.72,
          colors: <Color>[
            Color.lerp(
              lightTint,
              const Color(0xFFFFFFFF),
              0.55,
            )!.withValues(alpha: isDark ? 0.28 : 0.30),
            lightTint.withValues(alpha: isDark ? 0.10 : 0.11),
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

    final bevelPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.05
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: <Color>[
          Color.lerp(
            lightTint,
            const Color(0xFFFFFFFF),
            0.45,
          )!.withValues(alpha: isDark ? 0.54 : 0.62),
          lightTint.withValues(alpha: 0.18),
          darkTint.withValues(alpha: isDark ? 0.46 : 0.38),
        ],
        stops: const <double>[0.0, 0.36, 1.0],
      ).createShader(rect);

    final topGlint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.85
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: <Color>[
          const Color(0xFFFFFFFF).withValues(alpha: isDark ? 0.26 : 0.38),
          const Color(0x00FFFFFF),
          lightTint.withValues(alpha: isDark ? 0.10 : 0.12),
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
      canvas.drawRRect(rr.deflate(1.70), topGlint);
      if (engravedGroove && size.height >= 34 && size.width >= 80) {
        final groovePaint = Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 0.75
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: <Color>[
              darkTint.withValues(alpha: isDark ? 0.30 : 0.24),
              lightTint.withValues(alpha: isDark ? 0.20 : 0.24),
            ],
          ).createShader(rect);
        canvas.drawRRect(rr.deflate(3.1), groovePaint);
      }
    }
  }

  @override
  bool shouldRepaint(_FolioMetallicBevelPainter old) =>
      old.isDark != isDark ||
      old.accent != accent ||
      old.radius != radius ||
      old.circular != circular ||
      old.engravedGroove != engravedGroove ||
      old.hoverNorm != hoverNorm;
}

/// True 3D carved inset well painter rendering physically accurate directional
/// inner shadows along top & side interior walls plus a bright lower catch-edge
/// lip using a 1-pass SDF `FragmentShader` (`shaders/carved_well.frag`) with a
/// zero-blur analytical gradient fallback (zero `Path.combine`, zero
/// `MaskFilter.blur`, zero `RSuperellipse`).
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
        accent: theme.accentBrass,
        walnut: walnut,
        radius: radius,
        depth: depth,
        drawBottomLip: drawBorder,
      ),
      foregroundPainter: _CarvedInnerShadowPainter(
        isDark: theme.isDark,
        borderColor: border,
        accent: theme.accentBrass,
        radius: radius,
        depth: depth,
        walnut: walnut,
        drawBorder: drawBorder,
      ),
      child: radius == BorderRadius.zero
          ? child
          : ClipRRect(borderRadius: radius, child: child),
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
    required this.accent,
    required this.walnut,
    required this.radius,
    required this.depth,
    required this.drawBottomLip,
  });

  final bool isDark;
  final Color fill;
  final Color accent;
  final bool walnut;
  final BorderRadius radius;
  final double depth;
  final bool drawBottomLip;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final rect = Offset.zero & size;
    final rr = radius.toRRect(rect);

    if (drawBottomLip) {
      final lipColor = isDark
          ? Color.lerp(
              accent,
              const Color(0xFFFFF4E0),
              0.45,
            )!.withValues(alpha: 0.14)
          : const Color(0xFFFFFFFF).withValues(alpha: 0.86);
      canvas.drawRRect(
        rr.shift(const Offset(0, 0.9)),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 0.95
          ..color = lipColor,
      );
    }

    final topColor = walnut
        ? (isDark ? const Color(0xFF191410) : const Color(0xFF3E2616))
        : (isDark ? fill : BistreHsv.shiftOklchLightness(fill, -0.022));
    final bottomColor = walnut
        ? (isDark ? const Color(0xFF2A2119) : const Color(0xFF6B4830))
        : BistreHsv.shiftOklchLightness(fill, isDark ? 0.024 : 0.016);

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
        : <Color>[topColor, fill, bottomColor];
    canvas.drawRRect(
      rr,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: colors,
          stops: const <double>[0.0, 0.28, 1.0],
        ).createShader(rect),
    );

    if (walnut) {
      canvas.save();
      canvas.clipRRect(rr);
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
      old.accent != accent ||
      old.walnut != walnut ||
      old.radius != radius ||
      old.depth != depth ||
      old.drawBottomLip != drawBottomLip;
}

class _CarvedInnerShadowPainter extends CustomPainter {
  _CarvedInnerShadowPainter({
    required this.isDark,
    required this.borderColor,
    required this.accent,
    required this.radius,
    required this.depth,
    required this.walnut,
    required this.drawBorder,
  }) : super(repaint: FolioCarvedShaderRegistry.readyRevision);

  final bool isDark;
  final Color borderColor;
  final Color accent;
  final BorderRadius radius;
  final double depth;
  final bool walnut;
  final bool drawBorder;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final rect = Offset.zero & size;
    final rr = radius.toRRect(rect);
    final d = depth.clamp(0.0, 1.35);

    final uniformRadius =
        rr.tlRadiusX == rr.trRadiusX &&
        rr.tlRadiusX == rr.blRadiusX &&
        rr.tlRadiusX == rr.brRadiusX &&
        rr.tlRadiusX == rr.tlRadiusY &&
        rr.trRadiusX == rr.trRadiusY &&
        rr.blRadiusX == rr.blRadiusY &&
        rr.brRadiusX == rr.brRadiusY;
    final program = (!walnut && uniformRadius && rr.tlRadiusX > 0.0 && d > 0.02)
        ? FolioCarvedShaderRegistry.maybeProgram()
        : null;
    if (program != null) {
      final shadowTone = isDark
          ? const Color(0xFF15120F)
          : const Color(0xFF2E1E10);
      final shadowAlpha = (isDark ? 0.34 : 0.14) * d;
      final lipTone = isDark
          ? Color.lerp(accent, const Color(0xFFFFF4E0), 0.45)!
          : const Color(0xFFFFFFFF);
      final lipAlpha = isDark ? 0.16 : 0.55;
      final shader = program.fragmentShader()
        ..setFloat(0, size.width)
        ..setFloat(1, size.height)
        ..setFloat(2, rr.tlRadiusX)
        ..setFloat(3, d)
        ..setFloat(4, 0.0)
        ..setFloat(5, 0.0)
        ..setFloat(6, 0.0)
        ..setFloat(7, 0.0)
        ..setFloat(8, 0.0)
        ..setFloat(9, 0.0)
        ..setFloat(10, 0.0)
        ..setFloat(11, 0.0)
        ..setFloat(12, shadowTone.r)
        ..setFloat(13, shadowTone.g)
        ..setFloat(14, shadowTone.b)
        ..setFloat(15, shadowAlpha.clamp(0.0, 0.85))
        ..setFloat(16, lipTone.r)
        ..setFloat(17, lipTone.g)
        ..setFloat(18, lipTone.b)
        ..setFloat(19, lipAlpha);
      try {
        canvas.drawRect(rect, Paint()..shader = shader);
      } finally {
        shader.dispose();
      }
    } else if (d > 0.02) {
      final shadowTone = isDark
          ? const Color(0xFF15120F)
          : (walnut ? const Color(0xFF1B0D05) : const Color(0xFF2E1E10));
      final topAlpha = (isDark ? 0.22 : (walnut ? 0.36 : 0.11)) * d;
      final sideAlpha = topAlpha * 0.45;
      final topBandH = math.min(size.height * 0.45, 7.5 * d);
      final sideBandW = math.min(size.width * 0.18, 4.5 * d);

      canvas.save();
      canvas.clipRRect(rr);

      // Smooth top-wall carved cast shadow + tight upper ambient occlusion crease.
      final topRect = Rect.fromLTWH(0, 0, size.width, topBandH);
      canvas.drawRect(
        topRect,
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: <Color>[
              shadowTone.withValues(alpha: topAlpha),
              shadowTone.withValues(alpha: topAlpha * 0.38),
              shadowTone.withValues(alpha: 0.0),
            ],
            stops: const <double>[0.0, 0.36, 1.0],
          ).createShader(topRect),
      );

      // Left & right carved flank shadows.
      if (sideBandW > 0.5) {
        final leftRect = Rect.fromLTWH(0, 0, sideBandW, size.height);
        final rightRect = Rect.fromLTWH(
          size.width - sideBandW,
          0,
          sideBandW,
          size.height,
        );
        canvas
          ..drawRect(
            leftRect,
            Paint()
              ..shader = ui.Gradient.linear(
                Offset(leftRect.left, 0),
                Offset(leftRect.right, 0),
                <Color>[
                  shadowTone.withValues(alpha: sideAlpha),
                  shadowTone.withValues(alpha: 0.0),
                ],
              ),
          )
          ..drawRect(
            rightRect,
            Paint()
              ..shader = ui.Gradient.linear(
                Offset(rightRect.right, 0),
                Offset(rightRect.left, 0),
                <Color>[
                  shadowTone.withValues(alpha: sideAlpha),
                  shadowTone.withValues(alpha: 0.0),
                ],
              ),
          );
      }
      canvas.restore();
    }

    if (!drawBorder) return;

    final topBorder = isDark
        ? const Color(0xFF15120E).withValues(alpha: 0.68)
        : BistreHsv.shiftOklchLightness(borderColor, -0.14);
    final botBorder = isDark
        ? Color.lerp(
            accent,
            const Color(0xFFFFF4E0),
            0.45,
          )!.withValues(alpha: 0.22)
        : Color.lerp(borderColor, const Color(0xFFFFFFFF), 0.52)!;
    canvas.drawRRect(
      rr.deflate(0.5),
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
      old.accent != accent ||
      old.radius != radius ||
      old.depth != depth ||
      old.walnut != walnut ||
      old.drawBorder != drawBorder;
}
