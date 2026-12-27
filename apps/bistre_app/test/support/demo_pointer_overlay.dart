/// Reusable 60 fps desktop pointer cursor and mobile touch tracker overlays for
/// deterministic Flutter walkthrough captures (`1920x1080` desktop and `1080x2340`
/// Full HD portrait mobile at `3.0` DPR on a `360x780` logical viewport).
library;

import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:flutter/widgets.dart';

/// Callback invoked once per deterministic VSYNC frame during pointer choreography.
typedef DemoFrameCallback = Future<void> Function();

/// Desktop cursor visual variant for [DemoPointerOverlay].
enum DemoPointerVariant { arrow, hand, ibeam }

/// Active hairline ring emitted on desktop click or mobile touch release.
@immutable
class DemoPointerRing {
  const DemoPointerRing({
    required this.center,
    required this.progress,
    required this.durationSeconds,
    this.colorOverride,
  });

  final Offset center;

  /// Normalized lifecycle progress in `[0.0, 1.0]`.
  final double progress;
  final double durationSeconds;
  final Color? colorOverride;

  DemoPointerRing advance(double dtSeconds) {
    final next = (progress + dtSeconds / durationSeconds).clamp(0.0, 1.0);
    return DemoPointerRing(
      center: center,
      progress: next,
      durationSeconds: durationSeconds,
      colorOverride: colorOverride,
    );
  }
}

/// Velocity-aligned recent drag sample used for the mobile tapered hairline wake.
@immutable
class DemoTrailSample {
  const DemoTrailSample({required this.position, required this.ageSeconds});

  final Offset position;
  final double ageSeconds;

  DemoTrailSample advance(double dtSeconds) =>
      DemoTrailSample(position: position, ageSeconds: ageSeconds + dtSeconds);
}

/// Deterministic 60 fps state and physics controller for [DemoPointerOverlay] and
/// [DemoTouchOverlay]. Drives press springs, hairline rings, and swipe wakes
/// purely through [step] / [advanceFrame] with zero wall-clock timers.
class DemoPointerController extends ChangeNotifier {
  DemoPointerController({
    Offset initialPosition = Offset.zero,
    bool initiallyVisible = false,
    DemoPointerVariant initialVariant = DemoPointerVariant.arrow,
    this.frameStep = const Duration(milliseconds: 16),
  }) : _position = initialPosition,
       _visible = initiallyVisible,
       _variant = initialVariant;

  /// Default VSYNC step duration (`16 ms` for 60 fps capture).
  final Duration frameStep;

  static const double _kClickRingDurationSec = 0.22;
  static const double _kTouchReleaseDurationSec = 0.18;
  static const double _kTrailMaxAgeSec = 0.095;
  static const int _kMaxTrailSamples = 9;

  // Critically damped spring constants (omega = 28 rad/s, zeta = 1.0).
  static const double _kSpringOmega = 28.0;

  Offset _position;
  bool _visible;
  bool _pressed = false;
  DemoPointerVariant _variant;

  // Desktop press-down spring (1.0 -> 0.90 on press, critically damped recovery).
  double _pressScale = 1.0;
  double _pressScaleVelocity = 0.0;

  // Mobile touch lifecycle state.
  bool _touchDown = false;
  double _touchPhaseSec = 0.0;
  double _touchReleaseProgress = 1.0;
  Offset _touchReleaseOrigin = Offset.zero;
  double _touchAlpha = 0.0;
  double _touchScale = 1.0;

  // Instantaneous velocity in logical px/sec for directional stretch and wake.
  Offset _velocity = Offset.zero;

  final List<DemoPointerRing> _rings = <DemoPointerRing>[];
  final List<DemoTrailSample> _trail = <DemoTrailSample>[];

  Offset get position => _position;
  bool get visible => _visible;
  bool get pressed => _pressed;
  DemoPointerVariant get variant => _variant;
  double get pressScale => _pressScale;
  Offset get velocity => _velocity;
  bool get touchDown => _touchDown;
  double get touchAlpha => _touchAlpha;
  double get touchScale => _touchScale;
  double get touchReleaseProgress => _touchReleaseProgress;
  Offset get touchReleaseOrigin => _touchReleaseOrigin;
  List<DemoPointerRing> get rings => List<DemoPointerRing>.unmodifiable(_rings);
  List<DemoTrailSample> get trail => List<DemoTrailSample>.unmodifiable(_trail);

  /// Places the pointer/touch immediately at [pos] and marks it visible.
  void showAt(Offset pos, {DemoPointerVariant? variant}) {
    _position = pos;
    _visible = true;
    if (variant != null) {
      _variant = variant;
    }
    _velocity = Offset.zero;
    notifyListeners();
  }

  /// Hides the pointer/touch overlay and clears transient drag trails.
  void hide() {
    _visible = false;
    _pressed = false;
    _touchDown = false;
    _touchAlpha = 0.0;
    _velocity = Offset.zero;
    _trail.clear();
    notifyListeners();
  }

  /// Switches the desktop cursor variant (`arrow`, `hand`, or `ibeam`).
  void setVariant(DemoPointerVariant variant) {
    if (_variant == variant) return;
    _variant = variant;
    notifyListeners();
  }

  /// Moves the pointer to [pos] for the current frame and updates drag velocity.
  void setPosition(Offset pos, {Duration? dt}) {
    final stepSec = _dtSeconds(dt ?? frameStep);
    final delta = pos - _position;
    _position = pos;
    _visible = true;
    if (stepSec > 0) {
      final instantVel = delta / stepSec;
      _velocity = Offset.lerp(_velocity, instantVel, 0.45) ?? instantVel;
    }
    if (_touchDown) {
      _appendTrailSample(pos);
    }
    notifyListeners();
  }

  /// Triggers desktop mouse-down or mobile touch-down at [at] (or current pos).
  void pressDown({Offset? at, bool emitClickRing = false, Color? ringColor}) {
    if (at != null) {
      _position = at;
    }
    _visible = true;
    _pressed = true;
    _touchDown = true;
    _touchPhaseSec = 0.0;
    _touchReleaseProgress = 1.0;
    _touchAlpha = 1.0;
    _touchScale = 1.08;
    _trail.clear();
    _appendTrailSample(_position);
    if (emitClickRing) {
      _rings.add(
        DemoPointerRing(
          center: _position,
          progress: 0.0,
          durationSeconds: _kClickRingDurationSec,
          colorOverride: ringColor,
        ),
      );
    }
    notifyListeners();
  }

  /// Releases desktop mouse button or mobile touch contact.
  void release({bool emitClickRing = false, Color? ringColor}) {
    _pressed = false;
    if (_touchDown) {
      _touchDown = false;
      _touchReleaseProgress = 0.0;
      _touchReleaseOrigin = _position;
    }
    if (emitClickRing) {
      _rings.add(
        DemoPointerRing(
          center: _position,
          progress: 0.0,
          durationSeconds: _kClickRingDurationSec,
          colorOverride: ringColor,
        ),
      );
    }
    notifyListeners();
  }

  /// Advances physics by one deterministic [frameStep] (`16 ms`).
  void advanceFrame() => step(frameStep);

  /// Advances spring physics, expanding rings, touch release pulse, and trail decay.
  void step(Duration dt) {
    final dtSec = _dtSeconds(dt);
    if (dtSec <= 0) return;

    // 1. Desktop press-down critically damped spring.
    final targetScale = _pressed ? 0.90 : 1.0;
    final displacement = _pressScale - targetScale;
    final expTerm = math.exp(-_kSpringOmega * dtSec);
    final newDisp =
        (displacement +
            (_pressScaleVelocity + _kSpringOmega * displacement) * dtSec) *
        expTerm;
    final newVel =
        (_pressScaleVelocity -
            _kSpringOmega *
                (_pressScaleVelocity + _kSpringOmega * displacement) *
                dtSec) *
        expTerm;
    if (newDisp.abs() < 0.0005 && newVel.abs() < 0.001) {
      _pressScale = targetScale;
      _pressScaleVelocity = 0.0;
    } else {
      _pressScale = targetScale + newDisp;
      _pressScaleVelocity = newVel;
    }

    // 2. Mobile touch lifecycle: tap-down compression (1.08 -> 0.92) and release micro-pulse (0.92 -> 1.35 over 180 ms).
    if (_touchDown) {
      _touchPhaseSec += dtSec;
      final t = (_touchPhaseSec / 0.08).clamp(0.0, 1.0);
      final eased = Curves.easeOutCubic.transform(t);
      _touchScale = ui.lerpDouble(1.08, 0.92, eased) ?? 0.92;
      _touchAlpha = 1.0;
    } else if (_touchReleaseProgress < 1.0) {
      _touchReleaseProgress =
          (_touchReleaseProgress + dtSec / _kTouchReleaseDurationSec).clamp(
            0.0,
            1.0,
          );
      final eased = Curves.easeOutCubic.transform(_touchReleaseProgress);
      _touchScale = ui.lerpDouble(0.92, 1.35, eased) ?? 1.35;
      _touchAlpha = (1.0 - eased).clamp(0.0, 1.0);
      if (_touchReleaseProgress >= 1.0) {
        _touchAlpha = 0.0;
      }
    }

    // 3. Click rings lifecycle.
    for (var i = _rings.length - 1; i >= 0; i--) {
      final advanced = _rings[i].advance(dtSec);
      if (advanced.progress >= 1.0) {
        _rings.removeAt(i);
      } else {
        _rings[i] = advanced;
      }
    }

    // 4. Velocity damping and swipe trail decay.
    final decay = math.exp(-18.0 * dtSec);
    _velocity = _velocity * decay;
    if (_velocity.distanceSquared < 4.0) {
      _velocity = Offset.zero;
    }
    for (var i = _trail.length - 1; i >= 0; i--) {
      final advanced = _trail[i].advance(dtSec);
      if (advanced.ageSeconds >= _kTrailMaxAgeSec) {
        _trail.removeAt(i);
      } else {
        _trail[i] = advanced;
      }
    }

    notifyListeners();
  }

  /// Moves the pointer smoothly along a cubic-Bezier eased trajectory with an
  /// optional subtle quadratic arc to [target].
  Future<void> moveTo(
    Offset target, {
    int frames = 24,
    Curve curve = Curves.easeInOutCubic,
    double? arcHeight,
    DemoPointerVariant? variant,
    DemoFrameCallback? onFrame,
  }) async {
    final start = _visible ? _position : target;
    _visible = true;
    if (variant != null) {
      _variant = variant;
    }
    final count = math.max(1, frames);
    final delta = target - start;
    final distance = delta.distance;
    final resolvedArc =
        arcHeight ?? (distance > 40 ? math.min(26.0, distance * 0.06) : 0.0);
    final control = _arcControlPoint(start, target, resolvedArc);

    for (var i = 1; i <= count; i++) {
      final t = curve.transform(i / count);
      final pos = _quadBezier(start, control, target, t);
      setPosition(pos);
      step(frameStep);
      if (onFrame != null) await onFrame();
    }
    _velocity = Offset.zero;
  }

  /// Performs a desktop click (press-down compression + crisp hairline ring + spring recovery).
  Future<void> click({
    int downFrames = 5,
    int settleFrames = 14,
    Color? ringColor,
    DemoFrameCallback? onFrame,
  }) async {
    pressDown(emitClickRing: true, ringColor: ringColor);
    for (var i = 0; i < math.max(1, downFrames); i++) {
      step(frameStep);
      if (onFrame != null) await onFrame();
    }
    release();
    for (var i = 0; i < math.max(1, settleFrames); i++) {
      step(frameStep);
      if (onFrame != null) await onFrame();
    }
  }

  /// Moves to [target], transitions to [hoverVariant], clicks, and optionally restores [DemoPointerVariant.arrow].
  Future<void> moveAndClick(
    Offset target, {
    int moveFrames = 24,
    int downFrames = 5,
    int settleFrames = 14,
    DemoPointerVariant hoverVariant = DemoPointerVariant.hand,
    bool restoreArrow = true,
    Color? ringColor,
    DemoFrameCallback? onFrame,
  }) async {
    await moveTo(target, frames: moveFrames, onFrame: onFrame);
    setVariant(hoverVariant);
    await click(
      downFrames: downFrames,
      settleFrames: settleFrames,
      ringColor: ringColor,
      onFrame: onFrame,
    );
    if (restoreArrow) {
      setVariant(DemoPointerVariant.arrow);
    }
  }

  /// Performs a mobile tap (touch-down compression + hold + crisp micro-pulse release).
  Future<void> tap(
    Offset at, {
    int holdFrames = 6,
    int releaseFrames = 12,
    DemoFrameCallback? onFrame,
  }) async {
    pressDown(at: at);
    for (var i = 0; i < math.max(1, holdFrames); i++) {
      step(frameStep);
      if (onFrame != null) await onFrame();
    }
    release();
    for (var i = 0; i < math.max(1, releaseFrames); i++) {
      step(frameStep);
      if (onFrame != null) await onFrame();
    }
  }

  /// Performs a mobile swipe/scroll drag with velocity-aligned hairline wake and clean release.
  Future<void> swipe(
    Offset from,
    Offset to, {
    int dragFrames = 28,
    int holdStartFrames = 4,
    int releaseFrames = 12,
    Curve curve = Curves.easeInOutCubic,
    DemoFrameCallback? onFrame,
  }) async {
    pressDown(at: from);
    for (var i = 0; i < math.max(1, holdStartFrames); i++) {
      step(frameStep);
      if (onFrame != null) await onFrame();
    }
    final count = math.max(1, dragFrames);
    for (var i = 1; i <= count; i++) {
      final t = curve.transform(i / count);
      final pos = Offset.lerp(from, to, t) ?? to;
      setPosition(pos);
      step(frameStep);
      if (onFrame != null) await onFrame();
    }
    release();
    for (var i = 0; i < math.max(1, releaseFrames); i++) {
      step(frameStep);
      if (onFrame != null) await onFrame();
    }
  }

  /// Advances [frames] idle frames so rings, springs, and trails settle cleanly.
  Future<void> settle(int frames, {DemoFrameCallback? onFrame}) async {
    for (var i = 0; i < frames; i++) {
      step(frameStep);
      if (onFrame != null) await onFrame();
    }
  }

  void _appendTrailSample(Offset pos) {
    if (_trail.isNotEmpty && (_trail.last.position - pos).distance < 1.5) {
      return;
    }
    _trail.add(DemoTrailSample(position: pos, ageSeconds: 0.0));
    if (_trail.length > _kMaxTrailSamples) {
      _trail.removeAt(0);
    }
  }

  static double _dtSeconds(Duration dt) => dt.inMicroseconds / 1000000.0;

  static Offset _arcControlPoint(Offset start, Offset end, double arcHeight) {
    final mid = Offset((start.dx + end.dx) * 0.5, (start.dy + end.dy) * 0.5);
    if (arcHeight == 0.0) return mid;
    final dir = end - start;
    final len = dir.distance;
    if (len < 1e-3) return mid;
    // Slight upward perpendicular bend for natural hand motion.
    final perp = Offset(-dir.dy / len, dir.dx / len);
    final sign = perp.dy <= 0 ? 1.0 : -1.0;
    return mid + perp * (arcHeight * sign);
  }

  static Offset _quadBezier(Offset p0, Offset p1, Offset p2, double t) {
    final inv = 1.0 - t;
    return Offset(
      inv * inv * p0.dx + 2.0 * inv * t * p1.dx + t * t * p2.dx,
      inv * inv * p0.dy + 2.0 * inv * t * p1.dy + t * t * p2.dy,
    );
  }
}

/// Modern desktop vector pointer cursor and hairline click-ring overlay.
class DemoPointerOverlay extends StatelessWidget {
  const DemoPointerOverlay({
    required this.controller,
    required this.child,
    this.theme,
    this.ringColor,
    this.devicePixelRatio,
    super.key,
  });

  final DemoPointerController controller;
  final Widget child;
  final BistreThemeData? theme;
  final Color? ringColor;
  final double? devicePixelRatio;

  @override
  Widget build(BuildContext context) {
    final resolvedTheme = theme ?? _maybeBistreTheme(context);
    final dpr =
        devicePixelRatio ?? MediaQuery.maybeDevicePixelRatioOf(context) ?? 1.0;
    final dir = Directionality.maybeOf(context) ?? TextDirection.ltr;
    return Stack(
      fit: StackFit.passthrough,
      textDirection: dir,
      children: <Widget>[
        child,
        Positioned.fill(
          child: IgnorePointer(
            child: CustomPaint(
              painter: DemoDesktopPointerPainter(
                controller: controller,
                isDark: resolvedTheme.isDark,
                accentRingColor: ringColor ?? resolvedTheme.accentBrass,
                devicePixelRatio: dpr,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Modern iOS/Android-grade mobile tap/touch motion tracker overlay designed for
/// `1080x2340` physical pixels (`devicePixelRatio: 3.0` on `360x780` logical).
class DemoTouchOverlay extends StatelessWidget {
  const DemoTouchOverlay({
    required this.controller,
    required this.child,
    this.theme,
    this.devicePixelRatio,
    super.key,
  });

  final DemoPointerController controller;
  final Widget child;
  final BistreThemeData? theme;
  final double? devicePixelRatio;

  @override
  Widget build(BuildContext context) {
    final resolvedTheme = theme ?? _maybeBistreTheme(context);
    final dpr =
        devicePixelRatio ?? MediaQuery.maybeDevicePixelRatioOf(context) ?? 3.0;
    final dir = Directionality.maybeOf(context) ?? TextDirection.ltr;
    return Stack(
      fit: StackFit.passthrough,
      textDirection: dir,
      children: <Widget>[
        child,
        Positioned.fill(
          child: IgnorePointer(
            child: CustomPaint(
              painter: DemoMobileTouchPainter(
                controller: controller,
                isDark: resolvedTheme.isDark,
                inkColor: resolvedTheme.inkPrimary,
                accentColor: resolvedTheme.accentBrass,
                devicePixelRatio: dpr,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

BistreThemeData _maybeBistreTheme(BuildContext context) {
  final inherited = context.dependOnInheritedWidgetOfExactType<BistreTheme>();
  return inherited?.data ?? BistreThemeData.warmSepia;
}

/// CustomPainter for the modernized desktop vector cursor and hairline click rings.
/// Uses a white theme with soft drop shadows and subtle dark hairline edges so it
/// remains crisp and legible on both light and dark surfaces.
/// Zero `saveLayer` calls; strictly guarded with `size.isFinite`.
class DemoDesktopPointerPainter extends CustomPainter {
  DemoDesktopPointerPainter({
    required this.controller,
    required this.isDark,
    required this.accentRingColor,
    required this.devicePixelRatio,
  }) : super(repaint: controller);

  final DemoPointerController controller;
  final bool isDark;
  final Color accentRingColor;
  final double devicePixelRatio;

  static const Color _kCursorFill = Color(0xFFFFFFFF);
  static const Color _kCursorHairline = Color(0x4A14110E);
  static const Color _kAmbientShadowColor = Color(0x2E14110E);
  static const Color _kContactShadowColor = Color(0x2414110E);
  static const Color _kRingHighlight = Color(0xFFFFFFFF);
  static const Color _kRingHairline = Color(0x4D14110E);

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final dpr = devicePixelRatio.isFinite && devicePixelRatio > 0
        ? devicePixelRatio
        : 1.0;
    final edgeHairline = _snapStroke(1.0, dpr);
    final ringHairline = _snapStroke(1.25, dpr);

    // 1. Crisp hairline expanding click rings with subtle shadow backing.
    for (final ring in controller.rings) {
      if (!ring.center.isFinite) continue;
      final eased = Curves.easeOutCubic.transform(ring.progress);
      final alpha = (1.0 - eased) * 0.85;
      if (alpha <= 0.01) continue;
      final radius = ui.lerpDouble(5.0, 23.0, eased) ?? 23.0;
      if (ring.colorOverride != null) {
        canvas.drawCircle(
          ring.center,
          radius,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = ringHairline
            ..color = ring.colorOverride!.withValues(alpha: alpha)
            ..isAntiAlias = true,
        );
      } else {
        // Subtle soft shadow underneath the ring for legibility on light/white surfaces.
        canvas.drawCircle(
          ring.center + const Offset(0.0, 0.8),
          radius,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = ringHairline * 1.6
            ..color = _kAmbientShadowColor.withValues(alpha: alpha * 0.65)
            ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 1.4)
            ..isAntiAlias = true,
        );
        // Subtle dark hairline outer edge + crisp #FFFFFF hairline core.
        canvas.drawCircle(
          ring.center,
          radius,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = ringHairline * 1.85
            ..color = _kRingHairline.withValues(alpha: alpha * 0.80)
            ..isAntiAlias = true,
        );
        canvas.drawCircle(
          ring.center,
          radius,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = ringHairline
            ..color = _kRingHighlight.withValues(alpha: alpha)
            ..isAntiAlias = true,
        );
      }
    }

    if (!controller.visible || !controller.position.isFinite) return;

    canvas.save();
    canvas.translate(controller.position.dx, controller.position.dy);
    final scale = controller.pressScale.clamp(0.82, 1.12);
    canvas.scale(scale, scale);

    switch (controller.variant) {
      case DemoPointerVariant.arrow:
        _paintArrow(canvas, edgeHairline);
      case DemoPointerVariant.hand:
        _paintHand(canvas, edgeHairline);
      case DemoPointerVariant.ibeam:
        _paintIBeam(canvas, edgeHairline);
    }

    canvas.restore();
  }

  void _paintSoftDropShadow(Canvas canvas, Path path) {
    // Clean soft ambient shadow + tight contact shadow underneath (zero saveLayer).
    canvas.save();
    canvas.translate(0.0, 1.9);
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.fill
        ..color = _kAmbientShadowColor
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2.6)
        ..isAntiAlias = true,
    );
    canvas.restore();

    canvas.save();
    canvas.translate(0.0, 0.8);
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.fill
        ..color = _kContactShadowColor
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 0.9)
        ..isAntiAlias = true,
    );
    canvas.restore();
  }

  void _paintArrow(Canvas canvas, double hairline) {
    // Sharp macOS/Linear-grade asymmetric vector arrow with clean notch and geometric tail.
    final path = Path()
      ..moveTo(0.0, 0.0)
      ..lineTo(0.0, 17.8)
      ..lineTo(4.3, 13.7)
      ..lineTo(7.4, 20.4)
      ..lineTo(9.9, 19.3)
      ..lineTo(6.8, 12.6)
      ..lineTo(12.8, 12.6)
      ..close();

    _paintSoftDropShadow(canvas, path);

    // Subtle ~1 px low-opacity dark hairline edge (2x strokeWidth centered, inner half covered by #FFFFFF fill).
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = hairline * 2.0
        ..strokeJoin = StrokeJoin.round
        ..strokeCap = StrokeCap.round
        ..color = _kCursorHairline
        ..isAntiAlias = true,
    );
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.fill
        ..color = _kCursorFill
        ..isAntiAlias = true,
    );
  }

  void _paintHand(Canvas canvas, double hairline) {
    // Minimal geometric pointer hand anchored at fingertip (0, 0).
    final path = Path()
      ..moveTo(0.0, 0.0)
      ..lineTo(2.4, 0.0)
      ..lineTo(2.4, 8.2)
      ..lineTo(5.0, 7.2)
      ..lineTo(5.0, 9.2)
      ..lineTo(7.6, 8.2)
      ..lineTo(7.6, 10.2)
      ..lineTo(10.0, 9.5)
      ..lineTo(10.0, 15.2)
      ..lineTo(7.6, 19.2)
      ..lineTo(0.4, 19.2)
      ..lineTo(-2.6, 14.0)
      ..lineTo(-4.4, 10.6)
      ..lineTo(-2.4, 9.4)
      ..lineTo(0.0, 12.0)
      ..close();

    _paintSoftDropShadow(canvas, path);

    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = hairline * 2.0
        ..strokeJoin = StrokeJoin.round
        ..strokeCap = StrokeCap.round
        ..color = _kCursorHairline
        ..isAntiAlias = true,
    );
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.fill
        ..color = _kCursorFill
        ..isAntiAlias = true,
    );
  }

  void _paintIBeam(Canvas canvas, double hairline) {
    // Crisp editorial text-insertion I-beam centered on (0, 0).
    final path = Path()
      ..moveTo(-3.4, -8.5)
      ..lineTo(3.4, -8.5)
      ..moveTo(0.0, -8.5)
      ..lineTo(0.0, 8.5)
      ..moveTo(-3.4, 8.5)
      ..lineTo(3.4, 8.5);

    canvas.save();
    canvas.translate(0.0, 1.2);
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = hairline * 2.6
        ..strokeCap = StrokeCap.round
        ..color = _kAmbientShadowColor
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 1.8)
        ..isAntiAlias = true,
    );
    canvas.restore();

    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = hairline * 3.0
        ..strokeCap = StrokeCap.round
        ..color = _kCursorHairline
        ..isAntiAlias = true,
    );
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = hairline * 1.4
        ..strokeCap = StrokeCap.round
        ..color = _kCursorFill
        ..isAntiAlias = true,
    );
  }

  @override
  bool shouldRepaint(covariant DemoDesktopPointerPainter oldDelegate) =>
      oldDelegate.controller != controller ||
      oldDelegate.isDark != isDark ||
      oldDelegate.accentRingColor != accentRingColor ||
      oldDelegate.devicePixelRatio != devicePixelRatio;
}

/// CustomPainter for the modernized iOS/Android-grade mobile touch tracker.
/// Uses a crisp #FFFFFF translucent white theme with soft outer drop shadows,
/// subtle dark hairline ring, tactile tap-down press state, and expanding ripple.
/// Zero `saveLayer` calls; strictly guarded with `size.isFinite`.
class DemoMobileTouchPainter extends CustomPainter {
  DemoMobileTouchPainter({
    required this.controller,
    required this.isDark,
    required this.inkColor,
    required this.accentColor,
    required this.devicePixelRatio,
  }) : super(repaint: controller);

  final DemoPointerController controller;
  final bool isDark;
  final Color inkColor;
  final Color accentColor;
  final double devicePixelRatio;

  /// Resting touch disc logical radius (`22 dp` logical diameter).
  static const double kRestRadius = 11.0;
  static const Color _kWhiteFill = Color(0xFFFFFFFF);
  static const Color _kDarkHairline = Color(0xFF14110E);
  static const Color _kShadowBase = Color(0xFF14110E);

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;

    final dpr = devicePixelRatio.isFinite && devicePixelRatio > 0
        ? devicePixelRatio
        : 3.0;
    final hairline = _snapStroke(1.0, dpr);

    // 1. Velocity-aligned ultra-short tapered hairline wake during swipe/scroll drag.
    _paintTaperedWake(canvas, hairline);

    // 2. Any explicit expanding ripple rings registered on the controller.
    for (final ring in controller.rings) {
      if (!ring.center.isFinite) continue;
      final eased = Curves.easeOutCubic.transform(ring.progress);
      final ringAlpha = (1.0 - eased) * 0.80;
      if (ringAlpha <= 0.01) continue;
      final rippleRadius =
          ui.lerpDouble(kRestRadius, kRestRadius * 2.25, eased) ??
          (kRestRadius * 2.25);
      _paintExpandingRipple(
        canvas,
        ring.center,
        rippleRadius,
        ringAlpha,
        hairline,
      );
    }

    // 3. Touch disc + crisp white/shadowed tap-down press state + release expanding ripple.
    final alpha = controller.touchAlpha.clamp(0.0, 1.0);
    if (alpha <= 0.01) return;

    final center = controller.touchDown
        ? controller.position
        : controller.touchReleaseOrigin;
    if (!center.isFinite) return;

    // On release, emit a clean white/shadowed expanding ripple ring around the touch origin.
    if (!controller.touchDown && controller.touchReleaseProgress < 1.0) {
      final eased = Curves.easeOutCubic.transform(
        controller.touchReleaseProgress,
      );
      final rippleRadius =
          ui.lerpDouble(kRestRadius * 0.96, kRestRadius * 2.15, eased) ??
          (kRestRadius * 2.15);
      final rippleAlpha = (1.0 - eased) * 0.85;
      if (rippleAlpha > 0.01) {
        _paintExpandingRipple(
          canvas,
          center,
          rippleRadius,
          rippleAlpha,
          hairline,
        );
      }
    }

    final radius = kRestRadius * controller.touchScale.clamp(0.75, 1.5);
    final speed = controller.velocity.distance;
    final stretchFactor = controller.touchDown
        ? (speed / 1200.0).clamp(0.0, 1.0)
        : 0.0;

    final fillOpacity = (controller.touchDown ? 0.72 : 0.56) * alpha;
    final borderOpacity = (controller.touchDown ? 0.34 : 0.26) * alpha;
    final ambientShadowOpacity = (controller.touchDown ? 0.30 : 0.22) * alpha;
    final contactShadowOpacity = (controller.touchDown ? 0.22 : 0.14) * alpha;

    canvas.save();
    canvas.translate(center.dx, center.dy);
    if (stretchFactor > 0.02) {
      final angle = math.atan2(controller.velocity.dy, controller.velocity.dx);
      canvas.rotate(angle);
      final sx = 1.0 + 0.12 * stretchFactor;
      final sy = 1.0 - 0.06 * stretchFactor;
      canvas.scale(sx, sy);
    }

    // Soft outer drop shadows (BlurStyle.outer keeps the translucent #FFFFFF interior pure and unmuddied).
    if (ambientShadowOpacity > 0.005) {
      canvas.drawCircle(
        const Offset(0.0, 1.4),
        radius,
        Paint()
          ..style = PaintingStyle.fill
          ..color = _kShadowBase.withValues(alpha: ambientShadowOpacity)
          ..maskFilter = const MaskFilter.blur(BlurStyle.outer, 3.6)
          ..isAntiAlias = true,
      );
    }
    if (contactShadowOpacity > 0.005) {
      canvas.drawCircle(
        const Offset(0.0, 0.7),
        radius,
        Paint()
          ..style = PaintingStyle.fill
          ..color = _kShadowBase.withValues(alpha: contactShadowOpacity)
          ..maskFilter = const MaskFilter.blur(BlurStyle.outer, 1.4)
          ..isAntiAlias = true,
      );
    }

    // Crisp #FFFFFF translucent white fill.
    if (fillOpacity > 0.005) {
      canvas.drawCircle(
        Offset.zero,
        radius,
        Paint()
          ..style = PaintingStyle.fill
          ..color = _kWhiteFill.withValues(alpha: fillOpacity)
          ..isAntiAlias = true,
      );
    }

    // Clean white tap-down press highlight core so active touch contact reads unmistakably.
    if (controller.touchDown) {
      canvas.drawCircle(
        Offset.zero,
        radius * 0.56,
        Paint()
          ..style = PaintingStyle.fill
          ..color = _kWhiteFill.withValues(alpha: 0.48 * alpha)
          ..isAntiAlias = true,
      );
    }

    // Subtle crisp dark hairline border/ring (legible on light, white, and dark themes).
    if (borderOpacity > 0.005) {
      canvas.drawCircle(
        Offset.zero,
        radius,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = hairline
          ..color = _kDarkHairline.withValues(alpha: borderOpacity)
          ..isAntiAlias = true,
      );
    }

    // Crisp inner white specular hairline for luminous separation on dark scrims.
    final innerRimAlpha = (controller.touchDown ? 0.78 : 0.55) * alpha;
    if (innerRimAlpha > 0.005 && radius > hairline * 1.5) {
      canvas.drawCircle(
        Offset.zero,
        radius - hairline * 0.85,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = hairline * 0.85
          ..color = _kWhiteFill.withValues(alpha: innerRimAlpha)
          ..isAntiAlias = true,
      );
    }

    canvas.restore();
  }

  void _paintExpandingRipple(
    Canvas canvas,
    Offset center,
    double radius,
    double alpha,
    double hairline,
  ) {
    // Soft shadow behind the expanding ripple.
    canvas.drawCircle(
      center + const Offset(0.0, 0.9),
      radius,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = hairline * 1.8
        ..color = _kShadowBase.withValues(alpha: alpha * 0.24)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 1.8)
        ..isAntiAlias = true,
    );
    // Subtle dark hairline outer edge + crisp white expanding ripple ring.
    canvas.drawCircle(
      center,
      radius,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = hairline * 1.85
        ..color = _kDarkHairline.withValues(alpha: alpha * 0.28)
        ..isAntiAlias = true,
    );
    canvas.drawCircle(
      center,
      radius,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = hairline * 1.05
        ..color = _kWhiteFill.withValues(alpha: alpha * 0.92)
        ..isAntiAlias = true,
    );
  }

  void _paintTaperedWake(Canvas canvas, double hairline) {
    final samples = controller.trail;
    if (samples.length < 2) return;
    final discCenter = controller.touchDown
        ? controller.position
        : controller.touchReleaseOrigin;
    final discRadius =
        kRestRadius * controller.touchScale.clamp(0.75, 1.5) + hairline * 0.5;

    for (var i = 1; i < samples.length; i++) {
      final prev = samples[i - 1];
      final curr = samples[i];
      if (!prev.position.isFinite || !curr.position.isFinite) continue;
      if (controller.touchAlpha > 0.01 &&
          (curr.position - discCenter).distance < discRadius &&
          (prev.position - discCenter).distance < discRadius) {
        continue;
      }
      var endPt = curr.position;
      if (controller.touchAlpha > 0.01 &&
          (endPt - discCenter).distance < discRadius) {
        final fromPrev = prev.position - discCenter;
        final dist = fromPrev.distance;
        if (dist <= discRadius) continue;
        endPt = discCenter + fromPrev * (discRadius / dist);
      }
      final ageFactor =
          (1.0 - curr.ageSeconds / DemoPointerController._kTrailMaxAgeSec)
              .clamp(0.0, 1.0);
      final seqFactor = i / (samples.length - 1);
      final segmentAlpha = ageFactor * seqFactor * 0.55;
      if (segmentAlpha <= 0.01) continue;

      final strokeWidth = hairline * (0.55 + 0.75 * seqFactor);
      // Subtle dark hairline/shadow edge underneath the white swipe wake.
      canvas.drawLine(
        prev.position + const Offset(0.0, 0.7),
        endPt + const Offset(0.0, 0.7),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = strokeWidth * 1.8
          ..strokeCap = StrokeCap.round
          ..color = _kShadowBase.withValues(alpha: segmentAlpha * 0.30)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 1.2)
          ..isAntiAlias = true,
      );
      canvas.drawLine(
        prev.position,
        endPt,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = strokeWidth
          ..strokeCap = StrokeCap.round
          ..color = _kWhiteFill.withValues(alpha: segmentAlpha)
          ..isAntiAlias = true,
      );
    }
  }

  @override
  bool shouldRepaint(covariant DemoMobileTouchPainter oldDelegate) =>
      oldDelegate.controller != controller ||
      oldDelegate.isDark != isDark ||
      oldDelegate.inkColor != inkColor ||
      oldDelegate.accentColor != accentColor ||
      oldDelegate.devicePixelRatio != devicePixelRatio;
}

double _snapStroke(double logicalWidth, double dpr) {
  final physical = (logicalWidth * dpr).roundToDouble().clamp(1.0, 24.0);
  return physical / dpr;
}
