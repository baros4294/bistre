/// Bespoke editorial pointer cursor (desktop) and tactile thumb/touch tracker
/// (mobile) overlay used by `apps/bistre_app/test/demo_capture.dart`.
library;

import 'dart:math' as math;

import 'package:flutter/widgets.dart';

/// Visual mode rendered by [DemoPointerOverlay].
enum DemoPointerMode { desktopCursor, mobileTouch }

/// Immutable frame snapshot for the demo pointer or touch tracker.
@immutable
class DemoPointerState {
  const DemoPointerState({
    required this.mode,
    required this.position,
    this.opacity = 0.0,
    this.press = 0.0,
    this.ringProgress = 0.0,
    this.ringCenter,
    this.isDark = false,
    this.trail = const <Offset>[],
  });

  final DemoPointerMode mode;
  final Offset position;

  /// Overall visibility in `0.0..1.0`.
  final double opacity;

  /// Active press compression in `0.0..1.0`.
  final double press;

  /// Expanding hairline click/tap ring progress in `0.0..1.0` (`0.0` = inactive).
  final double ringProgress;

  /// Anchor for the expanding hairline ring (defaults to [position]).
  final Offset? ringCenter;

  /// Whether the active Bistre theme is dark (switches ink/ivory contrast).
  final bool isDark;

  /// Recent positions (oldest to newest) rendered as a subtle motion trail on mobile swipes.
  final List<Offset> trail;

  DemoPointerState copyWith({
    Offset? position,
    double? opacity,
    double? press,
    double? ringProgress,
    Offset? ringCenter,
    bool clearRingCenter = false,
    bool? isDark,
    List<Offset>? trail,
  }) => DemoPointerState(
    mode: mode,
    position: position ?? this.position,
    opacity: opacity ?? this.opacity,
    press: press ?? this.press,
    ringProgress: ringProgress ?? this.ringProgress,
    ringCenter: clearRingCenter ? null : (ringCenter ?? this.ringCenter),
    isDark: isDark ?? this.isDark,
    trail: trail ?? this.trail,
  );
}

/// Controller driving [DemoPointerOverlay] frame by frame at 60 fps.
class DemoPointerController extends ValueNotifier<DemoPointerState> {
  DemoPointerController({
    required DemoPointerMode mode,
    required Offset initialPosition,
  }) : super(DemoPointerState(mode: mode, position: initialPosition));

  void setDark(bool isDark) {
    if (value.isDark == isDark) return;
    value = value.copyWith(isDark: isDark);
  }

  void update({
    Offset? position,
    double? opacity,
    double? press,
    double? ringProgress,
    Offset? ringCenter,
    bool clearRingCenter = false,
    List<Offset>? trail,
  }) {
    value = value.copyWith(
      position: position,
      opacity: opacity,
      press: press,
      ringProgress: ringProgress,
      ringCenter: ringCenter,
      clearRingCenter: clearRingCenter,
      trail: trail,
    );
  }
}

/// Non-interactive overlay painted inside the capture `RepaintBoundary`.
class DemoPointerOverlay extends StatelessWidget {
  const DemoPointerOverlay({super.key, required this.controller});

  final DemoPointerController controller;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: ValueListenableBuilder<DemoPointerState>(
        valueListenable: controller,
        builder: (context, state, _) => CustomPaint(
          painter: _DemoPointerPainter(state),
          size: Size.infinite,
        ),
      ),
    );
  }
}

class _DemoPointerPainter extends CustomPainter {
  const _DemoPointerPainter(this.state);

  final DemoPointerState state;

  static const Color _lightInk = Color(0xFF1A1410);
  static const Color _lightIvory = Color(0xFFFFFFFF);
  static const Color _lightAccent = Color(0xFF8B281A);
  static const Color _darkInk = Color(0xFF140F0B);
  static const Color _darkIvory = Color(0xFFF7F2EA);
  static const Color _darkAccent = Color(0xFFE5A44D);

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty || !size.width.isFinite || !size.height.isFinite) return;
    if (!state.position.dx.isFinite || !state.position.dy.isFinite) return;
    final alpha = state.opacity.clamp(0.0, 1.0);
    final ring = state.ringProgress.clamp(0.0, 1.0);
    if (alpha <= 0.001 && ring <= 0.001) return;

    switch (state.mode) {
      case DemoPointerMode.desktopCursor:
        _paintDesktopCursor(canvas, alpha, ring);
      case DemoPointerMode.mobileTouch:
        _paintMobileTouch(canvas, alpha, ring);
    }
  }

  void _paintDesktopCursor(Canvas canvas, double alpha, double ring) {
    final fill = state.isDark ? _darkIvory : _lightInk;
    final stroke = state.isDark ? _darkInk : _lightIvory;
    final accent = state.isDark ? _darkAccent : _lightAccent;

    // 1. Crisp hairline click ripple (zero filled or glowing blobs).
    if (ring > 0.001 && ring < 0.999) {
      final center = state.ringCenter ?? state.position;
      if (center.dx.isFinite && center.dy.isFinite) {
        final eased = 1.0 - math.pow(1.0 - ring, 2.4).toDouble();
        final ringAlpha = math.pow(1.0 - ring, 1.55).toDouble();
        final radius = 3.5 + 14.0 * eased;
        canvas.drawCircle(
          center,
          radius,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.15 - 0.35 * eased
            ..color = accent.withValues(alpha: 0.78 * ringAlpha),
        );
      }
    }

    if (alpha <= 0.001) return;

    // 2. Sharp modern macOS/Linear-grade vector pointer anchored at tip (0, 0).
    final scale = 1.0 - 0.10 * state.press.clamp(0.0, 1.0);
    canvas.save();
    canvas.translate(state.position.dx, state.position.dy);
    canvas.scale(scale, scale);

    final body = Path()
      ..moveTo(0.0, 0.0)
      ..lineTo(0.0, 18.2)
      ..lineTo(4.3, 14.3)
      ..lineTo(7.4, 20.6)
      ..lineTo(9.8, 19.4)
      ..lineTo(6.7, 13.1)
      ..lineTo(12.8, 12.6)
      ..close();

    // Subtle multi-pass soft contact shadow without blur or saveLayer.
    final shadowBase = state.isDark ? 0.22 : 0.11;
    for (final pass in const <(double, double, double, double)>[
      (0.6, 2.2, 2.2, 0.45),
      (0.4, 1.4, 1.1, 0.65),
      (0.2, 0.8, 0.0, 1.00),
    ]) {
      canvas.save();
      canvas.translate(pass.$1, pass.$2);
      final paint = Paint()
        ..color = _lightInk.withValues(alpha: shadowBase * pass.$4 * alpha);
      if (pass.$3 > 0.0) {
        paint
          ..style = PaintingStyle.stroke
          ..strokeWidth = pass.$3
          ..strokeJoin = StrokeJoin.round;
      } else {
        paint.style = PaintingStyle.fill;
      }
      canvas.drawPath(body, paint);
      canvas.restore();
    }

    // Crisp hairline outline painted beneath fill edge so inner silhouette stays sharp.
    canvas.drawPath(
      body,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.5
        ..strokeJoin = StrokeJoin.round
        ..color = stroke.withValues(alpha: alpha),
    );

    canvas.drawPath(
      body,
      Paint()
        ..style = PaintingStyle.fill
        ..color = fill.withValues(alpha: alpha),
    );

    canvas.restore();
  }

  void _paintMobileTouch(Canvas canvas, double alpha, double ring) {
    final ink = state.isDark ? _darkIvory : _lightInk;
    final halo = state.isDark ? _darkInk : _lightIvory;
    final accent = state.isDark ? _darkAccent : _lightAccent;

    // 1. Smooth velocity-aware drag/scroll trail behind swipes.
    if (alpha > 0.001 && state.trail.length >= 2) {
      final count = state.trail.length;
      for (var i = 1; i < count; i++) {
        final a = state.trail[i - 1];
        final b = state.trail[i];
        if (!a.dx.isFinite || !a.dy.isFinite) continue;
        if (!b.dx.isFinite || !b.dy.isFinite) continue;
        final t = i / (count - 1);
        final speed = (b - a).distance;
        final velocityFactor = (speed / 28.0).clamp(0.25, 1.0);
        final ribbonAlpha = (t * t) * 0.18 * velocityFactor * alpha;
        canvas.drawLine(
          a,
          b,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2.0 + 5.2 * t * velocityFactor
            ..strokeCap = StrokeCap.round
            ..color = accent.withValues(alpha: ribbonAlpha),
        );
        canvas.drawLine(
          a,
          b,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 0.8 + 1.0 * t
            ..strokeCap = StrokeCap.round
            ..color = ink.withValues(alpha: (t * t) * 0.28 * alpha),
        );
      }
    }

    // 2. Clean expanding hairline release ripple (expands and fades on lift).
    if (ring > 0.001 && ring < 0.999) {
      final center = state.ringCenter ?? state.position;
      if (center.dx.isFinite && center.dy.isFinite) {
        final eased = 1.0 - math.pow(1.0 - ring, 2.3).toDouble();
        final ringAlpha = math.pow(1.0 - ring, 1.5).toDouble();
        final releaseRadius = 12.2 + 13.8 * eased;
        canvas.drawCircle(
          center,
          releaseRadius,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.15 * (1.0 - 0.35 * eased)
            ..color = accent.withValues(alpha: 0.76 * ringAlpha),
        );
      }
    }

    if (alpha <= 0.001) return;

    // 3. Modern iOS/Android-grade translucent touch disc with crisp hairline border.
    final press = state.press.clamp(0.0, 1.0);
    final radius = 15.5 - 3.6 * press;
    final borderColor = Color.lerp(ink, accent, press * 0.75) ?? accent;

    // Subtle translucent touch disc fill.
    canvas.drawCircle(
      state.position,
      radius,
      Paint()
        ..style = PaintingStyle.fill
        ..color = borderColor.withValues(
          alpha: ((state.isDark ? 0.15 : 0.10) + 0.08 * press) * alpha,
        ),
    );

    // Subtle inner specular hairline for clean Retina legibility.
    canvas.drawCircle(
      state.position,
      math.max(1.0, radius - 1.1),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.7
        ..color = halo.withValues(alpha: 0.28 * alpha),
    );

    // Outer contrast hairline so the touch disc reads on both light and dark surfaces.
    canvas.drawCircle(
      state.position,
      radius + 0.75,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.85
        ..color = halo.withValues(alpha: 0.52 * alpha),
    );

    // Primary crisp hairline border.
    canvas.drawCircle(
      state.position,
      radius,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.2 + 0.25 * press
        ..color = borderColor.withValues(alpha: 0.88 * alpha),
    );
  }

  @override
  bool shouldRepaint(covariant _DemoPointerPainter oldDelegate) =>
      oldDelegate.state != state;
}
