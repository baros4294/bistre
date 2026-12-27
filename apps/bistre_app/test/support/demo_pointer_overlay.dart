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

  static const Color _lightInk = Color(0xFF24160E);
  static const Color _lightIvory = Color(0xFFFFFDF8);
  static const Color _lightAccent = Color(0xFF8B281A);
  static const Color _darkInk = Color(0xFF19120D);
  static const Color _darkIvory = Color(0xFFF2E6D3);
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

    // 1. Restrained tactile hairline ring on click (no filled Material blob).
    if (ring > 0.001 && ring < 0.999) {
      final center = state.ringCenter ?? state.position;
      if (center.dx.isFinite && center.dy.isFinite) {
        final eased = 1.0 - math.pow(1.0 - ring, 2.2).toDouble();
        final ringAlpha = math.pow(1.0 - ring, 1.45).toDouble();
        final outerRadius = 4.5 + 12.5 * eased;
        final innerRadius = 2.5 + 6.5 * eased;
        canvas.drawCircle(
          center,
          outerRadius,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.2
            ..color = accent.withValues(alpha: 0.82 * ringAlpha),
        );
        canvas.drawCircle(
          center,
          innerRadius,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 0.75
            ..color = fill.withValues(alpha: 0.42 * ringAlpha),
        );
      }
    }

    if (alpha <= 0.001) return;

    // 2. Bespoke architectural drafting nib pointer anchored at tip (0, 0).
    final scale = 1.0 - 0.11 * state.press.clamp(0.0, 1.0);
    canvas.save();
    canvas.translate(state.position.dx, state.position.dy);
    canvas.scale(scale, scale);

    final body = Path()
      ..moveTo(0.0, 0.0)
      ..lineTo(0.0, 19.5)
      ..lineTo(4.8, 15.1)
      ..lineTo(8.3, 21.6)
      ..lineTo(10.6, 20.5)
      ..lineTo(7.2, 14.0)
      ..lineTo(13.6, 13.6)
      ..close();

    // Crisp offset shadow without blur or saveLayer.
    canvas.save();
    canvas.translate(0.9, 1.6);
    canvas.drawPath(
      body,
      Paint()
        ..style = PaintingStyle.fill
        ..color = _lightInk.withValues(
          alpha: (state.isDark ? 0.34 : 0.16) * alpha,
        ),
    );
    canvas.restore();

    canvas.drawPath(
      body,
      Paint()
        ..style = PaintingStyle.fill
        ..color = fill.withValues(alpha: alpha),
    );

    canvas.drawPath(
      body,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.35
        ..strokeJoin = StrokeJoin.miter
        ..color = stroke.withValues(alpha: alpha),
    );

    // Subtle terracotta/brass collar hairline along the inner bevel.
    canvas.drawLine(
      const Offset(2.3, 12.6),
      const Offset(8.0, 12.3),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.15
        ..strokeCap = StrokeCap.round
        ..color = accent.withValues(alpha: 0.92 * alpha),
    );

    canvas.restore();
  }

  void _paintMobileTouch(Canvas canvas, double alpha, double ring) {
    final ink = state.isDark ? _darkIvory : _lightInk;
    final halo = state.isDark ? _darkInk : _lightIvory;
    final accent = state.isDark ? _darkAccent : _lightAccent;

    // 1. Subtle eased motion trail behind swipes and scrolls.
    if (alpha > 0.001 && state.trail.length >= 2) {
      final count = state.trail.length;
      for (var i = 1; i < count; i++) {
        final a = state.trail[i - 1];
        final b = state.trail[i];
        if (!a.dx.isFinite || !a.dy.isFinite) continue;
        if (!b.dx.isFinite || !b.dy.isFinite) continue;
        final t = i / (count - 1);
        final segAlpha = (t * t) * 0.42 * alpha;
        canvas.drawLine(
          a,
          b,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.0 + 1.8 * t
            ..strokeCap = StrokeCap.round
            ..color = accent.withValues(alpha: segAlpha),
        );
      }
    }

    // 2. Fine expanding hairline echo after tap release.
    if (ring > 0.001 && ring < 0.999) {
      final center = state.ringCenter ?? state.position;
      if (center.dx.isFinite && center.dy.isFinite) {
        final eased = 1.0 - math.pow(1.0 - ring, 2.1).toDouble();
        final ringAlpha = math.pow(1.0 - ring, 1.4).toDouble();
        canvas.drawCircle(
          center,
          10.5 + 12.5 * eased,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.15
            ..color = accent.withValues(alpha: 0.78 * ringAlpha),
        );
      }
    }

    if (alpha <= 0.001) return;

    // 3. Minimal architectural touch contact reticle with press compression.
    final press = state.press.clamp(0.0, 1.0);
    final radius = 13.0 - 3.2 * press;
    final ringColor = Color.lerp(ink, accent, press) ?? accent;

    // Subtle warm tonal inner wash (never an opaque blob).
    canvas.drawCircle(
      state.position,
      radius,
      Paint()
        ..style = PaintingStyle.fill
        ..color = accent.withValues(
          alpha: ((state.isDark ? 0.14 : 0.10) + 0.06 * press) * alpha,
        ),
    );

    // Outer contrast halo so the 1.35 dp hairline reads on both light and dark UI.
    canvas.drawCircle(
      state.position,
      radius + 0.9,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.0
        ..color = halo.withValues(alpha: 0.65 * alpha),
    );

    // Primary crisp hairline contact ring.
    canvas.drawCircle(
      state.position,
      radius,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.35 + 0.35 * press
        ..color = ringColor.withValues(alpha: 0.92 * alpha),
    );

    // Crisp center contact dot with contrast halo.
    canvas.drawCircle(
      state.position,
      3.4,
      Paint()
        ..style = PaintingStyle.fill
        ..color = halo.withValues(alpha: 0.75 * alpha),
    );
    canvas.drawCircle(
      state.position,
      2.3 + 0.4 * press,
      Paint()
        ..style = PaintingStyle.fill
        ..color = accent.withValues(alpha: 0.96 * alpha),
    );
  }

  @override
  bool shouldRepaint(covariant _DemoPointerPainter oldDelegate) =>
      oldDelegate.state != state;
}
