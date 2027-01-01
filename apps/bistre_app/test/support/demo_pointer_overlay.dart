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

/// Minimum-jerk quintic trajectory (`10t^3 - 15t^4 + 6t^5`, Flash & Hogan 1985)
/// modeling natural human reaching acceleration and deceleration without harsh
/// mechanical velocity changes.
class MinimumJerkCurve extends Curve {
  const MinimumJerkCurve();

  @override
  double transformInternal(double t) {
    final t2 = t * t;
    final t3 = t2 * t;
    return t3 * (10.0 + t * (-15.0 + 6.0 * t));
  }
}

/// Shared instance of [MinimumJerkCurve] for human-paced pointer choreography.
const Curve kMinimumJerkCurve = MinimumJerkCurve();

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
    this.frameStep = const Duration(microseconds: 16667),
  }) : _position = initialPosition,
       _visible = initiallyVisible,
       _variant = initialVariant;

  /// Default VSYNC step duration (`16667 us` = exact 60.000 fps capture).
  final Duration frameStep;

  static const double _kClickRingDurationSec = 0.28;
  static const double _kOuterClickRingDurationSec = 0.42;
  static const double _kTouchReleaseDurationSec = 0.24;
  static const double _kTrailMaxAgeSec = 0.12;
  static const int _kMaxTrailSamples = 11;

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

  /// True while any press spring, click ring, touch pulse, or swipe trail is animating.
  bool get hasActiveEffects {
    final targetScale = _pressed ? 0.90 : 1.0;
    return _rings.isNotEmpty ||
        _trail.isNotEmpty ||
        _touchDown ||
        _touchReleaseProgress < 1.0 ||
        (_pressScale - targetScale).abs() > 0.001 ||
        _pressScaleVelocity.abs() > 0.002 ||
        _velocity != Offset.zero;
  }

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
      _rings
        ..add(
          DemoPointerRing(
            center: _position,
            progress: 0.0,
            durationSeconds: _kClickRingDurationSec,
            colorOverride: ringColor,
          ),
        )
        ..add(
          DemoPointerRing(
            center: _position,
            progress: 0.0,
            durationSeconds: _kOuterClickRingDurationSec,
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
      _rings
        ..add(
          DemoPointerRing(
            center: _position,
            progress: 0.0,
            durationSeconds: _kClickRingDurationSec,
            colorOverride: ringColor,
          ),
        )
        ..add(
          DemoPointerRing(
            center: _position,
            progress: 0.0,
            durationSeconds: _kOuterClickRingDurationSec,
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

  /// Moves the pointer smoothly along a minimum-jerk eased trajectory with an
  /// optional subtle quadratic arc to [target]. Set [stepExternally] to `true`
  /// when [onFrame] already advances pointer physics via [advanceFrame].
  Future<void> moveTo(
    Offset target, {
    int frames = 24,
    Curve curve = kMinimumJerkCurve,
    double? arcHeight,
    DemoPointerVariant? variant,
    bool stepExternally = false,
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
      if (!stepExternally) step(frameStep);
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
/// Uses a crisp white (`#FFFFFF`) fill, high-contrast solid near-black (`#0D0D0D`)
/// ~1.5 px outline, and clean soft drop shadow underneath (zero `saveLayer`,
/// strictly guarded with `size.isFinite`).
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

  /// Crisp white cursor fill legible across both light and dark themes.
  static const Color kCursorFill = Color(0xFFFFFFFF);

  /// High-contrast solid near-black outline (`#0D0D0D`) for crisp edge separation on any background.
  static const Color kCursorBorder = Color(0xFF0D0D0D);

  /// Logical stroke width (`~1.5 px`) for the outer dark cursor outline.
  static const double kCursorBorderStrokeWidth = 1.5;

  /// Soft ambient drop shadow underneath the desktop cursor.
  static const Color kCursorShadowAmbient = Color(0x28000000);

  /// Tight contact shadow underneath the desktop cursor.
  static const Color kCursorShadowContact = Color(0x24000000);

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final dpr = devicePixelRatio.isFinite && devicePixelRatio > 0
        ? devicePixelRatio
        : 1.0;
    final borderStroke = _snapStroke(kCursorBorderStrokeWidth, dpr);
    final ringHairline = _snapStroke(1.25, dpr);

    // 1. Crisp dual concentric expanding brass click rings (zero blurred halo).
    for (final ring in controller.rings) {
      if (!ring.center.isFinite) continue;
      final eased = Curves.easeOutCubic.transform(ring.progress);
      final isOuter =
          ring.durationSeconds > DemoPointerController._kClickRingDurationSec;
      final alpha = (1.0 - eased) * (isOuter ? 0.56 : 0.86);
      if (alpha <= 0.01) continue;
      final radius =
          ui.lerpDouble(isOuter ? 6.0 : 4.5, isOuter ? 30.0 : 20.0, eased) ??
          24.0;
      final baseColor = ring.colorOverride ?? accentRingColor;
      final ringPaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = isOuter ? ringHairline * 0.85 : ringHairline * 1.25
        ..color = baseColor.withValues(alpha: alpha)
        ..isAntiAlias = true;
      canvas.drawCircle(ring.center, radius, ringPaint);
    }

    if (!controller.visible || !controller.position.isFinite) return;

    canvas.save();
    canvas.translate(controller.position.dx, controller.position.dy);
    final scale = controller.pressScale.clamp(0.82, 1.12);
    canvas.scale(scale, scale);

    switch (controller.variant) {
      case DemoPointerVariant.arrow:
        _paintArrow(canvas, borderStroke);
      case DemoPointerVariant.hand:
        _paintHand(canvas, borderStroke);
      case DemoPointerVariant.ibeam:
        _paintIBeam(canvas, borderStroke);
    }

    canvas.restore();
  }

  void _paintArrow(Canvas canvas, double borderStroke) {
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

    _paintSoftCursorShadow(canvas, path);

    // Crisp ~1.5 px solid near-black outer outline + pure white (#FFFFFF) fill.
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = borderStroke * 2.0
        ..strokeJoin = StrokeJoin.round
        ..strokeCap = StrokeCap.round
        ..color = kCursorBorder
        ..isAntiAlias = true,
    );
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.fill
        ..color = kCursorFill
        ..isAntiAlias = true,
    );
  }

  void _paintHand(Canvas canvas, double borderStroke) {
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

    _paintSoftCursorShadow(canvas, path);

    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = borderStroke * 2.0
        ..strokeJoin = StrokeJoin.round
        ..strokeCap = StrokeCap.round
        ..color = kCursorBorder
        ..isAntiAlias = true,
    );
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.fill
        ..color = kCursorFill
        ..isAntiAlias = true,
    );
  }

  void _paintIBeam(Canvas canvas, double borderStroke) {
    // Crisp editorial text-insertion I-beam centered on (0, 0).
    final path = Path()
      ..moveTo(-3.4, -8.5)
      ..lineTo(3.4, -8.5)
      ..moveTo(0.0, -8.5)
      ..lineTo(0.0, 8.5)
      ..moveTo(-3.4, 8.5)
      ..lineTo(3.4, 8.5);

    canvas.save();
    canvas.translate(0.0, 1.4);
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = borderStroke * 3.0
        ..strokeCap = StrokeCap.round
        ..color = kCursorShadowAmbient
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2.0)
        ..isAntiAlias = true,
    );
    canvas.restore();

    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = borderStroke * 3.0
        ..strokeCap = StrokeCap.round
        ..color = kCursorBorder
        ..isAntiAlias = true,
    );
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = borderStroke
        ..strokeCap = StrokeCap.round
        ..color = kCursorFill
        ..isAntiAlias = true,
    );
  }

  void _paintSoftCursorShadow(Canvas canvas, Path path) {
    // Ambient soft drop shadow + tight contact shadow (zero saveLayer, zero glow).
    canvas.save();
    canvas.translate(0.0, 2.2);
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.fill
        ..color = kCursorShadowAmbient
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3.2)
        ..isAntiAlias = true,
    );
    canvas.restore();

    canvas.save();
    canvas.translate(0.4, 1.0);
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.fill
        ..color = kCursorShadowContact
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 1.1)
        ..isAntiAlias = true,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant DemoDesktopPointerPainter oldDelegate) =>
      oldDelegate.controller != controller ||
      oldDelegate.isDark != isDark ||
      oldDelegate.accentRingColor != accentRingColor ||
      oldDelegate.devicePixelRatio != devicePixelRatio;
}

/// CustomPainter for the modernized iOS/Android-grade mobile touch tracker.
/// Renders a crisp white translucent (`#FFFFFF`) disc with a high-contrast
/// near-black (`#0D0D0D`) ~1.5 px outer ring, soft drop shadow underneath,
/// tactile press-down state, high-contrast expanding release ripple, and
/// crisp tapered swipe wake (zero `saveLayer` calls; strictly guarded with
/// `size.isFinite`).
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

  /// Crisp white base fill for the translucent touch disc and expanding ripple.
  static const Color kTouchFill = Color(0xFFFFFFFF);

  /// High-contrast near-black (`#0D0D0D`) outer ring and casing base for sharp readability on light and dark UI.
  static const Color kTouchBorder = Color(0xFF0D0D0D);

  /// Logical stroke width (`~1.5 px`) for the high-contrast touch ring.
  static const double kTouchBorderStrokeWidth = 1.5;

  /// High-opacity active outer ring alpha so the white disc reads sharply on white/Day canvases.
  static const double kTouchRingActiveOpacity = 0.92;

  /// Release-phase outer ring alpha before fading out cleanly.
  static const double kTouchRingReleaseOpacity = 0.80;

  /// High-contrast outer dark casing opacity for the expanding release ripple.
  static const double kRippleBorderOpacity = 0.85;

  /// High-contrast outer dark casing opacity for the tapered swipe wake.
  static const double kWakeBorderOpacity = 0.85;

  /// Soft drop shadow base underneath the touch disc.
  static const Color kTouchShadow = Color(0xFF000000);

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;

    final dpr = devicePixelRatio.isFinite && devicePixelRatio > 0
        ? devicePixelRatio
        : 3.0;
    final borderStroke = _snapStroke(kTouchBorderStrokeWidth, dpr);

    // 1. Velocity-aligned ultra-short tapered wake during swipe/scroll drag.
    _paintTaperedWake(canvas, borderStroke);

    // 2. White translucent touch disc + high-contrast ~1.5 px dark ring + soft drop shadow.
    final alpha = controller.touchAlpha.clamp(0.0, 1.0);
    if (alpha <= 0.01) return;

    final center = controller.touchDown
        ? controller.position
        : controller.touchReleaseOrigin;
    if (!center.isFinite) return;

    final fillOpacity = (controller.touchDown ? 0.78 : 0.56) * alpha;
    final ringOpacity =
        (controller.touchDown
            ? kTouchRingActiveOpacity
            : kTouchRingReleaseOpacity) *
        alpha;
    final pressDepth = controller.touchDown
        ? ((1.08 - controller.touchScale) / 0.16).clamp(0.0, 1.0)
        : 0.0;

    final radius = kRestRadius * controller.touchScale.clamp(0.75, 1.5);
    final speed = controller.velocity.distance;
    final stretchFactor = controller.touchDown
        ? (speed / 1200.0).clamp(0.0, 1.0)
        : 0.0;

    canvas.save();
    canvas.translate(center.dx, center.dy);
    if (stretchFactor > 0.02) {
      final angle = math.atan2(controller.velocity.dy, controller.velocity.dx);
      canvas.rotate(angle);
      final sx = 1.0 + 0.12 * stretchFactor;
      final sy = 1.0 - 0.06 * stretchFactor;
      canvas.scale(sx, sy);
    }

    // Soft ambient + tight contact drop shadow underneath the white touch disc.
    final ambientDy = ui.lerpDouble(2.6, 1.5, pressDepth) ?? 2.0;
    final ambientBlur = ui.lerpDouble(4.2, 2.6, pressDepth) ?? 3.4;
    final contactDy = ui.lerpDouble(1.1, 0.6, pressDepth) ?? 0.85;
    final contactBlur = ui.lerpDouble(1.5, 1.0, pressDepth) ?? 1.25;

    canvas.save();
    canvas.translate(0.0, ambientDy);
    canvas.drawCircle(
      Offset.zero,
      radius,
      Paint()
        ..style = PaintingStyle.fill
        ..color = kTouchShadow.withValues(alpha: 0.24 * alpha)
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, ambientBlur)
        ..isAntiAlias = true,
    );
    canvas.restore();

    canvas.save();
    canvas.translate(0.0, contactDy);
    canvas.drawCircle(
      Offset.zero,
      radius,
      Paint()
        ..style = PaintingStyle.fill
        ..color = kTouchShadow.withValues(alpha: 0.18 * alpha)
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, contactBlur)
        ..isAntiAlias = true,
    );
    canvas.restore();

    if (fillOpacity > 0.005) {
      canvas.drawCircle(
        Offset.zero,
        radius,
        Paint()
          ..style = PaintingStyle.fill
          ..color = kTouchFill.withValues(alpha: fillOpacity)
          ..isAntiAlias = true,
      );
    }

    if (ringOpacity > 0.005) {
      canvas.drawCircle(
        Offset.zero,
        radius,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = borderStroke
          ..color = kTouchBorder.withValues(alpha: ringOpacity)
          ..isAntiAlias = true,
      );
      canvas.drawCircle(
        Offset.zero,
        (radius - borderStroke * 1.15).clamp(2.0, radius),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = borderStroke * 0.75
          ..color = accentColor.withValues(alpha: 0.72 * alpha)
          ..isAntiAlias = true,
      );
    }

    canvas.restore();

    // 3. High-contrast dark-cased white expanding ripple on touch release.
    if (!controller.touchDown && controller.touchReleaseProgress < 1.0) {
      final rippleEased = Curves.easeOutCubic.transform(
        controller.touchReleaseProgress,
      );
      final rippleAlpha = (1.0 - rippleEased).clamp(0.0, 1.0);
      if (rippleAlpha > 0.01) {
        final rippleRadius =
            ui.lerpDouble(
              kRestRadius * 0.96,
              kRestRadius * 1.95,
              rippleEased,
            ) ??
            kRestRadius * 1.95;
        canvas.drawCircle(
          center,
          rippleRadius,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = borderStroke * 2.0
            ..color = kTouchBorder.withValues(
              alpha: kRippleBorderOpacity * rippleAlpha,
            )
            ..isAntiAlias = true,
        );
        canvas.drawCircle(
          center,
          rippleRadius,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = borderStroke * 0.85
            ..color = kTouchFill.withValues(alpha: 0.94 * rippleAlpha)
            ..isAntiAlias = true,
        );
      }
    }
  }

  void _paintTaperedWake(Canvas canvas, double borderStroke) {
    final samples = controller.trail;
    if (samples.length < 2) return;
    final discCenter = controller.touchDown
        ? controller.position
        : controller.touchReleaseOrigin;
    final discRadius =
        kRestRadius * controller.touchScale.clamp(0.75, 1.5) +
        borderStroke * 0.5;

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
      final segmentAlpha = ageFactor * seqFactor * 0.78;
      if (segmentAlpha <= 0.01) continue;

      final strokeWidth = borderStroke * (0.55 + 0.75 * seqFactor);
      canvas.drawLine(
        prev.position,
        endPt,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = strokeWidth + borderStroke * 1.25
          ..strokeCap = StrokeCap.round
          ..color = kTouchBorder.withValues(
            alpha: segmentAlpha * kWakeBorderOpacity,
          )
          ..isAntiAlias = true,
      );
      canvas.drawLine(
        prev.position,
        endPt,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = strokeWidth
          ..strokeCap = StrokeCap.round
          ..color = kTouchFill.withValues(alpha: segmentAlpha * 0.95)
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
