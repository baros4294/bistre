import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/physics.dart';
import 'package:flutter/widgets.dart';

import '../theme/bistre_decorations.dart';
import '../theme/bistre_theme.dart';
import 'bistre_haptics.dart';
import 'bistre_interactive.dart';

/// Sculpted antique-brass mechanical toggle geometry constants (logical px).
abstract final class BistreSwitchMetrics {
  static const double trackWidth = 48.0;
  static const double trackHeight = 26.0;
  static const double trackRadius = 13.0;
  static const double thumbSize = 20.0;
  static const double thumbRadius = 10.0;
  static const double thumbInset = 3.0;
  static const double pressStretch = 2.0;
  static const double focusRadius = 14.0;

  static final SpringDescription glideSpring =
      SpringDescription.withDampingRatio(mass: 1.0, stiffness: 520.0);
}

/// Pure-Widgets precision architectural toggle switch: machined recessed track,
/// beveled mechanical tile thumb with knurled grip hairlines and etched polarity
/// detents, critically damped VSYNC spring glide, RTL mirroring, WCAG 2.2 AA
/// contrast, full 44 dp mobile hit area (centered, never stretched), and zero
/// `saveLayer` overhead.
class BistreSwitch extends StatefulWidget {
  const BistreSwitch({
    super.key,
    required this.value,
    required this.onChanged,
    required this.semanticsLabel,
    this.reduceMotionOverride = false,
    this.enabled = true,
  });

  final bool value, reduceMotionOverride, enabled;
  final ValueChanged<bool> onChanged;
  final String semanticsLabel;

  @override
  State<BistreSwitch> createState() => _BistreSwitchState();
}

class _BistreSwitchState extends State<BistreSwitch>
    with SingleTickerProviderStateMixin {
  late final AnimationController _glideCtrl;

  double get _target => widget.value ? 1.0 : 0.0;

  bool _shouldReduce(BuildContext context) => BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: widget.reduceMotionOverride,
  );

  @override
  void initState() {
    super.initState();
    _glideCtrl = AnimationController(vsync: this, value: _target);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_shouldReduce(context) &&
        (_glideCtrl.isAnimating || _glideCtrl.value != _target)) {
      _glideCtrl
        ..stop()
        ..value = _target;
    }
  }

  @override
  void didUpdateWidget(BistreSwitch oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.value == widget.value) return;
    if (_shouldReduce(context)) {
      _glideCtrl
        ..stop()
        ..value = _target;
      return;
    }
    final sim = SpringSimulation(
      BistreSwitchMetrics.glideSpring,
      _glideCtrl.value,
      _target,
      _glideCtrl.velocity,
      snapToEnd: true,
      tolerance: BistreMotion.springTolerance,
    );
    unawaited(_glideCtrl.animateWith(sim));
  }

  @override
  void dispose() {
    _glideCtrl.dispose();
    super.dispose();
  }

  void _toggle() {
    BistreHaptics.selection();
    widget.onChanged(!widget.value);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    final enabled = widget.enabled;
    final reduce = _shouldReduce(context);
    return AdaptiveTapTarget(
      child: BistreInteractive(
        enabled: enabled,
        toggled: widget.value,
        semanticsLabel: widget.semanticsLabel,
        pressScale: 1.0,
        focusBorderRadius: BistreSwitchMetrics.focusRadius,
        onTap: enabled ? _toggle : null,
        stateBuilder: (context, hovered, _, pressed) => Center(
          widthFactor: 1.0,
          heightFactor: 1.0,
          child: SizedBox(
            width: BistreSwitchMetrics.trackWidth,
            height: BistreSwitchMetrics.trackHeight,
            child: AnimatedBuilder(
              animation: _glideCtrl,
              builder: (context, _) => CustomPaint(
                size: const Size(
                  BistreSwitchMetrics.trackWidth,
                  BistreSwitchMetrics.trackHeight,
                ),
                painter: ArchitecturalSwitchPainter(
                  progress: _glideCtrl.value.clamp(0.0, 1.0),
                  press: reduce || !enabled || !pressed ? 0.0 : 1.0,
                  theme: theme,
                  enabled: enabled,
                  hovered: hovered,
                  isRtl: isRtl,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Zero-`saveLayer` precision architectural switch painter for [BistreSwitch].
class ArchitecturalSwitchPainter extends CustomPainter {
  const ArchitecturalSwitchPainter({
    required this.progress,
    required this.press,
    required this.theme,
    required this.enabled,
    required this.hovered,
    required this.isRtl,
  });

  static final Paint _fillPaint = Paint();
  static final Paint _strokePaint = Paint()..style = PaintingStyle.stroke;
  static final Paint _gripPaint = Paint()
    ..strokeWidth = 1.0
    ..strokeCap = StrokeCap.round;

  final double progress;
  final double press;
  final BistreThemeData theme;
  final bool enabled, hovered, isRtl;

  /// Computes the mechanical thumb tile rect in track-local coordinates with
  /// smooth velocity-coupled organic elongation during glide and press.
  Rect computeThumbRect(Size size) {
    const inset = BistreSwitchMetrics.thumbInset;
    final thumbH = size.height - inset * 2.0;
    final glideStretch = enabled && !theme.reducedEffects
        ? math.sin(math.pi * progress.clamp(0.0, 1.0)) * 2.4
        : 0.0;
    final pressStretch = enabled
        ? press * BistreSwitchMetrics.pressStretch
        : 0.0;
    final thumbW = thumbH + math.max(glideStretch, pressStretch);
    final travel = (size.width - inset * 2.0 - thumbW).clamp(0.0, size.width);
    final visualT = isRtl ? (1.0 - progress) : progress;
    return Rect.fromLTWH(inset + visualT * travel, inset, thumbW, thumbH);
  }

  /// Resolves opaque OFF and ON track fills for contrast verification and painting.
  (Color offTrack, Color onTrack) resolveTrackFills() {
    final baseOff = theme.reducedEffects
        ? theme.bgSurface
        : theme.recessedSurfaceOn(theme.bgSurface, lightDepth: 0.085);
    if (!enabled) {
      return (
        BistreHsv.blendOver(
          theme.bgCanvas.withValues(alpha: 0.45),
          theme.bgSurface,
        ),
        BistreHsv.blendOver(
          theme.accentWax.withValues(alpha: 0.36),
          theme.bgSurface,
        ),
      );
    }
    final off = hovered
        ? BistreHsv.blendOver(theme.hoverTint, baseOff)
        : baseOff;
    final on = hovered
        ? opaqueStateFill(
            theme.accentWax,
            onFill: theme.onAccentWax,
            amount: 0.10,
          )
        : theme.accentWax;
    return (off, on);
  }

  /// Resolves opaque OFF and ON thumb fills for contrast verification and painting.
  (Color offThumb, Color onThumb) resolveThumbFills() {
    if (!enabled) {
      return (
        BistreHsv.blendOver(
          theme.inkMuted.withValues(alpha: 0.32),
          theme.bgSurface,
        ),
        BistreHsv.blendOver(
          theme.onAccentWax.withValues(alpha: 0.78),
          theme.bgSurface,
        ),
      );
    }
    final off = theme.isDark
        ? BistreHsv.blendOver(
            theme.inkSecondary.withValues(alpha: 0.34),
            theme.bgElevated,
          )
        : theme.bgElevated;
    return (off, theme.onAccentWax);
  }

  /// Resolves the outer OFF-state track border color for contrast verification and painting.
  Color resolveOffBorder() =>
      enabled ? theme.borderControl : theme.borderHairline;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final t = progress.clamp(0.0, 1.0);
    final trackRect = Offset.zero & size;
    const trackRad = Radius.circular(BistreSwitchMetrics.trackRadius);
    final (offTrack, onTrack) = resolveTrackFills();

    // 1. Machined track fill + perceptual OKLCH sunlit carved channel + zero-blur analytical inner recess.
    final trackRRect = RRect.fromRectAndRadius(trackRect, trackRad);
    final trackColor = BistreHsv.lerpColor(offTrack, onTrack, t);
    final offStops = <Color>[
      BistreHsv.shiftOklchLightness(offTrack, theme.isDark ? -0.022 : -0.065),
      offTrack,
      BistreHsv.shiftOklchLightness(offTrack, theme.isDark ? 0.035 : 0.045),
    ];
    final onStops = <Color>[
      BistreHsv.shiftOklchLightness(onTrack, theme.isDark ? -0.14 : -0.06),
      BistreHsv.shiftOklchLightness(onTrack, theme.isDark ? -0.02 : 0.08),
      BistreHsv.shiftOklchLightness(onTrack, theme.isDark ? 0.08 : 0.16),
    ];
    final trackShader = !theme.reducedEffects && enabled
        ? LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: <Color>[
              Color.lerp(offStops[0], onStops[0], t)!,
              Color.lerp(offStops[1], onStops[1], t)!,
              Color.lerp(offStops[2], onStops[2], t)!,
            ],
            stops: const <double>[0.0, 0.44, 1.0],
          ).createShader(trackRect)
        : null;
    // Bright specular lower outer lip beneath the carved switch housing.
    if (!theme.reducedEffects) {
      canvas.drawRRect(
        trackRRect.shift(const Offset(0, 1.0)),
        _strokePaint
          ..strokeWidth = 1.0
          ..color =
              (theme.isDark
                      ? Color.lerp(
                          theme.accentBrass,
                          const Color(0xFFFFF4E0),
                          0.45,
                        )!
                      : const Color(0xFFFFFFFF))
                  .withValues(alpha: theme.isDark ? 0.14 : 0.85),
      );
    }
    canvas.drawRRect(
      trackRRect,
      _fillPaint
        ..shader = trackShader
        ..color = trackColor,
    );
    _fillPaint.shader = null;

    // Zero-blur analytical 3D inner recess shadow carved inside the track cavity.
    if (!theme.reducedEffects) {
      final shadowTone = theme.isDark
          ? const Color(0xFF14110E)
          : const Color(0xFF2B180A);
      final topAlpha = theme.isDark ? 0.44 : (0.19 + 0.06 * t);
      final sideAlpha = topAlpha * 0.42;
      final topBand = Rect.fromLTWH(0, 0, size.width, size.height * 0.46);
      final leftBand = Rect.fromLTWH(0, 0, 5.0, size.height);
      final rightBand = Rect.fromLTWH(size.width - 5.0, 0, 5.0, size.height);
      canvas.save();
      canvas.clipRRect(trackRRect);
      canvas
        ..drawRect(
          topBand,
          Paint()
            ..shader = LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: <Color>[
                shadowTone.withValues(alpha: topAlpha),
                shadowTone.withValues(alpha: topAlpha * 0.36),
                shadowTone.withValues(alpha: 0.0),
              ],
              stops: const <double>[0.0, 0.38, 1.0],
            ).createShader(topBand),
        )
        ..drawRect(
          leftBand,
          Paint()
            ..shader = ui.Gradient.linear(
              Offset(leftBand.left, 0),
              Offset(leftBand.right, 0),
              <Color>[
                shadowTone.withValues(alpha: sideAlpha),
                shadowTone.withValues(alpha: 0.0),
              ],
            ),
        )
        ..drawRect(
          rightBand,
          Paint()
            ..shader = ui.Gradient.linear(
              Offset(rightBand.right, 0),
              Offset(rightBand.left, 0),
              <Color>[
                shadowTone.withValues(alpha: sideAlpha),
                shadowTone.withValues(alpha: 0.0),
              ],
            ),
        );
      canvas.restore();
    }

    // 2. Crisp beveled brass/control outer casing stroke.
    final offBorder = resolveOffBorder();
    final onBorder = !enabled
        ? theme.borderHairline
        : theme.reducedEffects
        ? theme.borderControl
        : BistreHsv.shiftOklchLightness(
            theme.accentWax,
            theme.isDark ? -0.02 : -0.04,
          );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        trackRect.deflate(0.55),
        const Radius.circular(BistreSwitchMetrics.trackRadius - 0.55),
      ),
      _strokePaint
        ..strokeWidth = 1.05
        ..color = BistreHsv.lerpColor(offBorder, onBorder, t),
    );

    // 3. Subtle OFF-only recessed ring detent (clean open sunlit brass track when ON).
    _paintDetents(canvas, size, t);

    // 4. Sculpted domed 3D pearl-ivory dial knob casting a real shadow onto the track.
    _paintThumb(canvas, size, t);
  }

  void _paintDetents(Canvas canvas, Size size, double t) {
    final cy = size.height / 2.0;
    const bayInset = 12.0;
    final offX = isRtl ? bayInset : size.width - bayInset;

    if (t < 0.85) {
      final alpha =
          (enabled ? (theme.reducedEffects ? 0.85 : 0.42) : 0.24) * (1.0 - t);
      canvas.drawCircle(
        Offset(offX, cy),
        2.5,
        _strokePaint
          ..strokeWidth = 1.15
          ..color = theme.inkMuted.withValues(alpha: alpha),
      );
    }
  }

  void _paintThumb(Canvas canvas, Size size, double t) {
    final rect = computeThumbRect(size);
    final radius = Radius.circular(rect.height / 2.0);
    final thumbRRect = RRect.fromRectAndRadius(rect, radius);
    final visualT = isRtl ? (1.0 - t) : t;

    // Analytical zero-blur 3D cast shadow shifting subtly as the domed pearl knob glides.
    if (!theme.reducedEffects && enabled) {
      final shadowTone = theme.isDark
          ? const Color(0xFF14110E)
          : const Color(0xFF2B1608);
      final dx = (0.5 - visualT) * 2.2;
      final shadowRect = rect.shift(Offset(dx, 2.0)).inflate(2.8);
      canvas.drawOval(
        shadowRect,
        Paint()
          ..shader = RadialGradient(
            colors: <Color>[
              shadowTone.withValues(alpha: theme.isDark ? 0.56 : 0.28),
              shadowTone.withValues(alpha: theme.isDark ? 0.26 : 0.12),
              shadowTone.withValues(alpha: 0.0),
            ],
            stops: const <double>[0.0, 0.58, 1.0],
          ).createShader(shadowRect),
      );
    }

    final (offThumb, onThumb) = resolveThumbFills();
    final thumbColor = BistreHsv.lerpColor(offThumb, onThumb, t);
    final offKnobStops = <Color>[
      BistreHsv.shiftOklchLightness(offThumb, theme.isDark ? 0.14 : 0.02),
      offThumb,
      BistreHsv.shiftOklchLightness(offThumb, theme.isDark ? -0.14 : -0.12),
    ];
    final onKnobStops = <Color>[
      const Color(0xFFFFFFFF),
      theme.isDark
          ? Color.lerp(const Color(0xFFF6E9D2), theme.accentBrass, 0.12)!
          : const Color(0xFFF7F0E4),
      BistreHsv.shiftOklchLightness(
        theme.isDark ? const Color(0xFFD8BC94) : const Color(0xFFE0D0B8),
        theme.isDark ? -0.05 : -0.02,
      ),
    ];
    final thumbShader = !theme.reducedEffects && enabled
        ? RadialGradient(
            center: Alignment(-0.28 + 0.18 * (visualT - 0.5), -0.34),
            radius: 0.94,
            colors: <Color>[
              Color.lerp(offKnobStops[0], onKnobStops[0], t)!,
              Color.lerp(offKnobStops[1], onKnobStops[1], t)!,
              Color.lerp(offKnobStops[2], onKnobStops[2], t)!,
            ],
          ).createShader(rect)
        : null;
    canvas.drawRRect(
      thumbRRect,
      _fillPaint
        ..shader = thumbShader
        ..color = thumbColor,
    );
    _fillPaint.shader = null;

    // Fine sculpted outer rim + bright upper specular highlight ring.
    final offStroke = !enabled
        ? theme.borderHairline
        : hovered
        ? (theme.reducedEffects ? theme.borderControl : theme.accentBrass)
        : (theme.isDark ? const Color(0xFF9C8D7C) : const Color(0xFF9E8D78));
    final onStroke = enabled
        ? (theme.reducedEffects ? theme.borderControl : const Color(0xFF8C6338))
        : theme.borderControl.withValues(alpha: 0.55);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        rect.deflate(0.45),
        Radius.circular(rect.height / 2.0 - 0.45),
      ),
      _strokePaint
        ..strokeWidth = 0.95
        ..color = BistreHsv.lerpColor(offStroke, onStroke, t),
    );
    if (!theme.reducedEffects && enabled) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          rect.deflate(1.5),
          Radius.circular((rect.height / 2.0 - 1.5).clamp(1.0, 20.0)),
        ),
        _strokePaint
          ..strokeWidth = 0.85
          ..color = const Color(0xFFFFFFFF).withValues(
            alpha: theme.isDark ? (0.18 + 0.24 * t) : (0.65 + 0.22 * t),
          ),
      );
    }

    // Engraved triple vertical ceramic grip flutes (`|||`) with micro specular edge.
    final cx = rect.center.dx, cy = rect.center.dy;
    final offGrip = (theme.isDark ? const Color(0xFFD6CBB9) : theme.inkMuted)
        .withValues(
          alpha: !enabled ? 0.26 : (theme.reducedEffects ? 0.85 : 0.48),
        );
    final onGrip = const Color(
      0xFF72573C,
    ).withValues(alpha: !enabled ? 0.34 : (theme.reducedEffects ? 0.85 : 0.70));
    final gripPaint = _gripPaint
      ..color = BistreHsv.lerpColor(offGrip, onGrip, t);
    final ridgeHighlight = Paint()
      ..strokeWidth = 0.65
      ..strokeCap = StrokeCap.round
      ..color = const Color(0xFFFFFFFF).withValues(
        alpha: !enabled || theme.reducedEffects
            ? 0.0
            : (theme.isDark ? 0.28 : 0.78),
      );
    for (final (dx, halfH) in const <(double, double)>[
      (-2.6, 3.0),
      (0.0, 3.6),
      (2.6, 3.0),
    ]) {
      canvas.drawLine(
        Offset(cx + dx, cy - halfH),
        Offset(cx + dx, cy + halfH),
        gripPaint,
      );
      if (ridgeHighlight.color.a > 0) {
        canvas.drawLine(
          Offset(cx + dx + 0.75, cy - halfH + 0.3),
          Offset(cx + dx + 0.75, cy + halfH - 0.3),
          ridgeHighlight,
        );
      }
    }
  }

  @override
  bool shouldRepaint(ArchitecturalSwitchPainter old) =>
      old.progress != progress ||
      old.press != press ||
      old.theme != theme ||
      old.enabled != enabled ||
      old.hovered != hovered ||
      old.isRtl != isRtl;
}
