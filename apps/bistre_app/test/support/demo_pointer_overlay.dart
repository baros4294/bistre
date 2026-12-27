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

  static const Color _whiteFill = Color(0xFFFFFFFF);
  static const Color _darkHairline = Color(0xFF1A1410);
  static const Color _shadowInk = Color(0xFF0E0906);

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
    // 1. Crisp hairline click ring (no generic glowing blob).
    if (ring > 0.001 && ring < 0.999) {
      final center = state.ringCenter ?? state.position;
      if (center.dx.isFinite && center.dy.isFinite) {
        final eased = 1.0 - math.pow(1.0 - ring, 2.2).toDouble();
        final ringAlpha = math.pow(1.0 - ring, 1.45).toDouble();
        final outerRadius = 4.5 + 12.0 * eased;
        canvas.drawCircle(
          center,
          outerRadius + 0.8,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.0
            ..color = _whiteFill.withValues(alpha: 0.70 * ringAlpha),
        );
        canvas.drawCircle(
          center,
          outerRadius,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.1
            ..color = _darkHairline.withValues(alpha: 0.55 * ringAlpha),
        );
      }
    }

    if (alpha <= 0.001) return;

    // 2. Modern white-theme-with-shadows vector pointer anchored at tip (0, 0).
    final scale = 1.0 - 0.10 * state.press.clamp(0.0, 1.0);
    canvas.save();
    canvas.translate(state.position.dx, state.position.dy);
    canvas.scale(scale, scale);

    final body = Path()
      ..moveTo(0.0, 0.0)
      ..lineTo(0.0, 18.8)
      ..lineTo(4.6, 14.5)
      ..lineTo(7.9, 20.8)
      ..lineTo(10.1, 19.7)
      ..lineTo(6.9, 13.5)
      ..lineTo(13.2, 13.1)
      ..close();

    // Clean soft drop shadow (layered translucent offsets, zero saveLayer).
    for (final (dx, dy, a) in const <(double, double, double)>[
      (1.4, 2.6, 0.11),
      (0.8, 1.5, 0.18),
    ]) {
      canvas.save();
      canvas.translate(dx, dy);
      canvas.drawPath(
        body,
        Paint()
          ..style = PaintingStyle.fill
          ..color = _shadowInk.withValues(alpha: a * alpha),
      );
      canvas.restore();
    }

    // Crisp #FFFFFF white body fill.
    canvas.drawPath(
      body,
      Paint()
        ..style = PaintingStyle.fill
        ..color = _whiteFill.withValues(alpha: alpha),
    );

    // Subtle dark hairline edge for universal contrast on Day and Dark themes.
    canvas.drawPath(
      body,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.15
        ..strokeJoin = StrokeJoin.round
        ..color = _darkHairline.withValues(alpha: 0.86 * alpha),
    );

    canvas.restore();
  }

  void _paintMobileTouch(Canvas canvas, double alpha, double ring) {
    // 1. Subtle eased motion trail behind swipes and scrolls.
    if (alpha > 0.001 && state.trail.length >= 2) {
      final count = state.trail.length;
      for (var i = 1; i < count; i++) {
        final a = state.trail[i - 1];
        final b = state.trail[i];
        if (!a.dx.isFinite || !a.dy.isFinite) continue;
        if (!b.dx.isFinite || !b.dy.isFinite) continue;
        final t = i / (count - 1);
        final segAlpha = (t * t) * 0.34 * alpha;
        canvas.drawLine(
          a,
          b,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.0 + 1.4 * t
            ..strokeCap = StrokeCap.round
            ..color = _whiteFill.withValues(alpha: segAlpha),
        );
      }
    }

    // 2. Crisp expanding hairline echo after tap release.
    if (ring > 0.001 && ring < 0.999) {
      final center = state.ringCenter ?? state.position;
      if (center.dx.isFinite && center.dy.isFinite) {
        final eased = 1.0 - math.pow(1.0 - ring, 2.1).toDouble();
        final ringAlpha = math.pow(1.0 - ring, 1.4).toDouble();
        final r = 10.5 + 11.5 * eased;
        canvas.drawCircle(
          center,
          r + 0.8,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.0
            ..color = _darkHairline.withValues(alpha: 0.34 * ringAlpha),
        );
        canvas.drawCircle(
          center,
          r,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.15
            ..color = _whiteFill.withValues(alpha: 0.82 * ringAlpha),
        );
      }
    }

    if (alpha <= 0.001) return;

    // 3. Modern white translucent touch disc with dark hairline border & soft drop shadow.
    final press = state.press.clamp(0.0, 1.0);
    final radius = 12.5 - 2.6 * press;

    // Soft drop shadow (zero saveLayer).
    for (final (dy, expand, a) in const <(double, double, double)>[
      (2.0, 1.4, 0.10),
      (1.0, 0.5, 0.16),
    ]) {
      canvas.drawCircle(
        state.position + Offset(0, dy),
        radius + expand,
        Paint()
          ..style = PaintingStyle.fill
          ..color = _shadowInk.withValues(alpha: a * alpha),
      );
    }

    // Translucent #FFFFFF fill.
    canvas.drawCircle(
      state.position,
      radius,
      Paint()
        ..style = PaintingStyle.fill
        ..color = _whiteFill.withValues(alpha: (0.42 + 0.20 * press) * alpha),
    );

    // Subtle dark hairline outer border.
    canvas.drawCircle(
      state.position,
      radius + 0.5,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.1
        ..color = _darkHairline.withValues(alpha: 0.52 * alpha),
    );

    // Crisp inner white highlight ring.
    canvas.drawCircle(
      state.position,
      radius - 0.5,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.0
        ..color = _whiteFill.withValues(alpha: 0.90 * alpha),
    );
  }

  @override
  bool shouldRepaint(covariant _DemoPointerPainter oldDelegate) =>
      oldDelegate.state != state;
}
