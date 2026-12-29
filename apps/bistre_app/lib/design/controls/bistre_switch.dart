import 'dart:async';

import 'package:flutter/physics.dart';
import 'package:flutter/widgets.dart';

import '../primitives/tap_target_expander.dart';
import '../theme/bistre_decorations.dart';
import '../theme/bistre_theme.dart';
import 'bistre_haptics.dart';
import 'bistre_interactive.dart';

/// Precision architectural toggle switch geometry constants (logical px).
abstract final class BistreSwitchMetrics {
  static const double trackWidth = 44.0;
  static const double trackHeight = 24.0;
  static const double trackRadius = 5.5;
  static const double thumbSize = 18.0;
  static const double thumbRadius = 3.5;
  static const double thumbInset = 3.0;
  static const double pressStretch = 2.5;
  static const double focusRadius = 6.5;

  static final SpringDescription glideSpring =
      SpringDescription.withDampingRatio(mass: 1.0, stiffness: 520.0);
}

/// Pure-Widgets toggle switch with a recessed hairline track, mechanical tile
/// thumb, critically damped VSYNC spring glide, tactile press compression, RTL
/// mirroring, WCAG 2.2 AA contrast, and zero `saveLayer` overhead.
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
    with TickerProviderStateMixin {
  late final AnimationController _glideCtrl;
  late final AnimationController _pressCtrl;
  late final Listenable _paintListenable;

  double get _target => widget.value ? 1.0 : 0.0;

  bool _shouldReduce(BuildContext context) => BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: widget.reduceMotionOverride,
  );

  @override
  void initState() {
    super.initState();
    _glideCtrl = AnimationController(vsync: this, value: _target);
    _pressCtrl = AnimationController(
      vsync: this,
      duration: BistreMotion.press,
      reverseDuration: BistreMotion.press,
    );
    _paintListenable = Listenable.merge(<Listenable>[_glideCtrl, _pressCtrl]);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_shouldReduce(context)) {
      if (_glideCtrl.isAnimating || _glideCtrl.value != _target) {
        _glideCtrl
          ..stop()
          ..value = _target;
      }
      if (_pressCtrl.isAnimating || _pressCtrl.value != 0.0) {
        _pressCtrl
          ..stop()
          ..value = 0.0;
      }
    }
  }

  @override
  void didUpdateWidget(BistreSwitch oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.enabled &&
        (_pressCtrl.value != 0.0 || _pressCtrl.isAnimating)) {
      _pressCtrl
        ..stop()
        ..value = 0.0;
    }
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
    _pressCtrl.dispose();
    super.dispose();
  }

  void _setPressed(bool pressed) {
    if (!widget.enabled || _shouldReduce(context)) return;
    unawaited(pressed ? _pressCtrl.forward() : _pressCtrl.reverse());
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
    return TapTargetExpander(
      minSize: minTapTarget,
      child: BistreInteractive(
        enabled: enabled,
        toggled: widget.value,
        semanticsLabel: widget.semanticsLabel,
        pressScale: 1.0,
        focusBorderRadius: BistreSwitchMetrics.focusRadius,
        onTap: enabled ? _toggle : null,
        builder: (context, hovered, _) => Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: enabled ? (_) => _setPressed(true) : null,
          onPointerUp: enabled ? (_) => _setPressed(false) : null,
          onPointerCancel: enabled ? (_) => _setPressed(false) : null,
          child: RepaintBoundary(
            child: SizedBox(
              width: BistreSwitchMetrics.trackWidth,
              height: BistreSwitchMetrics.trackHeight,
              child: AnimatedBuilder(
                animation: _paintListenable,
                builder: (context, _) => CustomPaint(
                  size: const Size(
                    BistreSwitchMetrics.trackWidth,
                    BistreSwitchMetrics.trackHeight,
                  ),
                  painter: ArchitecturalSwitchPainter(
                    progress: _glideCtrl.value.clamp(0.0, 1.0),
                    press: reduce
                        ? 0.0
                        : BistreMotion.easeOut.transform(
                            _pressCtrl.value.clamp(0.0, 1.0),
                          ),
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
      ),
    );
  }
}

/// Zero-`saveLayer` architectural switch painter for [BistreSwitch].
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

  /// Computes the thumb rectangle in track-local coordinates for a given track [size].
  Rect computeThumbRect(Size size) {
    const inset = BistreSwitchMetrics.thumbInset;
    final thumbH = size.height - inset * 2.0;
    final stretch = enabled ? press * BistreSwitchMetrics.pressStretch : 0.0;
    final thumbW = thumbH + stretch;
    final travel = (size.width - inset * 2.0 - thumbW).clamp(0.0, size.width);
    final visualT = isRtl ? (1.0 - progress) : progress;
    final left = inset + visualT * travel;
    return Rect.fromLTWH(left, inset, thumbW, thumbH);
  }

  /// Resolves opaque OFF and ON track fills for contrast verification and painting.
  (Color offTrack, Color onTrack) resolveTrackFills() {
    final baseOff = theme.reducedEffects
        ? theme.bgSurface
        : theme.recessedSurfaceOn(theme.bgSurface, lightDepth: 0.075);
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

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final t = progress.clamp(0.0, 1.0);
    final trackRect = Offset.zero & size;
    final trackRRect = RRect.fromRectAndRadius(
      trackRect,
      const Radius.circular(BistreSwitchMetrics.trackRadius),
    );
    final (offTrack, onTrack) = resolveTrackFills();
    final trackFill = BistreHsv.lerpColor(offTrack, onTrack, t);

    // 1. Track fill + subtle engraved inner recess when OFF.
    canvas.drawRRect(trackRRect, _fillPaint..color = trackFill);
    if (!theme.reducedEffects && t < 0.99) {
      final recessTint = theme.isDark ? theme.scrim : theme.inkPrimary;
      final recessAlpha = (theme.isDark ? 0.36 : 0.07) * (1.0 - t);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          trackRect.deflate(1.25),
          const Radius.circular(BistreSwitchMetrics.trackRadius - 1.0),
        ),
        _strokePaint
          ..strokeWidth = 1.0
          ..color = recessTint.withValues(alpha: recessAlpha),
      );
    }

    // 2. Outer 1 px hairline boundary (`borderControl` in High Contrast / hover).
    final offBorder = !enabled
        ? theme.borderHairline
        : (theme.reducedEffects || hovered)
        ? theme.borderControl
        : theme.borderHairline;
    final onBorder = !enabled
        ? theme.borderHairline
        : theme.reducedEffects
        ? theme.borderControl
        : onTrack;
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        trackRect.deflate(0.5),
        const Radius.circular(BistreSwitchMetrics.trackRadius - 0.5),
      ),
      _strokePaint
        ..strokeWidth = 1.0
        ..color = BistreHsv.lerpColor(offBorder, onBorder, t),
    );

    // 3. Polarity architectural detents (start `|` revealed when ON, end `[]` when OFF).
    _paintDetents(canvas, size, t);

    // 4. Tactile architectural tile thumb with micro-bevel lip and etched grip hairlines.
    _paintThumb(canvas, size, t);
  }

  void _paintDetents(Canvas canvas, Size size, double t) {
    final cy = size.height / 2.0;
    const bayInset = 12.0;
    final onX = isRtl ? size.width - bayInset : bayInset;
    final offX = isRtl ? bayInset : size.width - bayInset;

    if (t > 0.05) {
      final alpha = (enabled ? (theme.reducedEffects ? 1.0 : 0.78) : 0.52) * t;
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromCenter(center: Offset(onX, cy), width: 1.5, height: 8.0),
          const Radius.circular(0.75),
        ),
        _fillPaint..color = theme.onAccentWax.withValues(alpha: alpha),
      );
    }
    if (t < 0.95) {
      final alpha =
          (enabled ? (theme.reducedEffects ? 0.85 : 0.48) : 0.28) * (1.0 - t);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromCenter(center: Offset(offX, cy), width: 4.5, height: 4.5),
          const Radius.circular(1.2),
        ),
        _strokePaint
          ..strokeWidth = 1.2
          ..color = theme.inkMuted.withValues(alpha: alpha),
      );
    }
  }

  void _paintThumb(Canvas canvas, Size size, double t) {
    final rect = computeThumbRect(size);
    const radius = Radius.circular(BistreSwitchMetrics.thumbRadius);
    final thumbRRect = RRect.fromRectAndRadius(rect, radius);

    // Crisp 1 px architectural bottom bevel lip (zero blur, zero saveLayer).
    if (!theme.reducedEffects && enabled) {
      final lipColor = (theme.isDark ? theme.scrim : theme.inkPrimary)
          .withValues(alpha: theme.isDark ? 0.44 : 0.14);
      canvas.drawRRect(
        RRect.fromRectAndRadius(rect.shift(const Offset(0, 1.0)), radius),
        _fillPaint..color = lipColor,
      );
    }

    final (offThumb, onThumb) = resolveThumbFills();
    final thumbFill = BistreHsv.lerpColor(offThumb, onThumb, t);
    canvas.drawRRect(thumbRRect, _fillPaint..color = thumbFill);

    // Crisp 1 px thumb hairline perimeter.
    final offStroke = !enabled
        ? theme.borderHairline
        : hovered
        ? (theme.reducedEffects
              ? theme.borderControl
              : theme.accentBrass.withValues(alpha: theme.isDark ? 0.65 : 0.55))
        : theme.borderControl;
    final onStroke = enabled
        ? (theme.reducedEffects
              ? theme.borderControl
              : theme.onAccentWax.withValues(alpha: 0.22))
        : theme.borderControl.withValues(alpha: 0.55);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        rect.deflate(0.5),
        const Radius.circular(BistreSwitchMetrics.thumbRadius - 0.5),
      ),
      _strokePaint
        ..strokeWidth = 1.0
        ..color = BistreHsv.lerpColor(offStroke, onStroke, t),
    );

    // Centered dual vertical etched grip hairlines.
    final cx = rect.center.dx;
    final cy = rect.center.dy;
    final offGrip = theme.inkMuted.withValues(
      alpha: !enabled ? 0.28 : (theme.reducedEffects ? 0.78 : 0.46),
    );
    final onGrip = theme.accentWax.withValues(
      alpha: !enabled ? 0.36 : (theme.reducedEffects ? 0.85 : 0.52),
    );
    final gripPaint = _gripPaint
      ..color = BistreHsv.lerpColor(offGrip, onGrip, t);
    canvas
      ..drawLine(
        Offset(cx - 1.5, cy - 3.0),
        Offset(cx - 1.5, cy + 3.0),
        gripPaint,
      )
      ..drawLine(
        Offset(cx + 1.5, cy - 3.0),
        Offset(cx + 1.5, cy + 3.0),
        gripPaint,
      );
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
