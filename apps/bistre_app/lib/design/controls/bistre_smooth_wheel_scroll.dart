import 'dart:math' as math;

import 'package:flutter/foundation.dart' show precisionErrorTolerance;
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart' show Ticker;
import 'package:flutter/services.dart' show HardwareKeyboard;
import 'package:flutter/widgets.dart';

import '../motion/disclosure_reveal.dart' show CriticallyDampedSpringSimulation;
import '../theme/bistre_theme.dart';

/// Pure-core critically damped spring integrator for discrete desktop wheel scroll.
abstract final class SmoothWheelSpring {
  static const double stiffness = 260.0;
  static const double maxStepSec = 0.05;
  static const double distanceTolerance = 0.5;
  static const double velocityTolerance = 15.0;

  /// Advances `(position, velocity)` toward [target] over [dtSec] with zero overshoot.
  static ({double position, double velocity, bool settled}) step({
    required double position,
    required double velocity,
    required double target,
    required double dtSec,
  }) {
    final remaining = target - position;
    if (remaining.abs() <= distanceTolerance &&
        velocity.abs() <= velocityTolerance) {
      return (position: target, velocity: 0.0, settled: true);
    }
    final dt = dtSec.clamp(0.0, maxStepSec);
    final sim = CriticallyDampedSpringSimulation(
      stiffness: stiffness,
      start: position,
      end: target,
      velocity: velocity,
      tolerance: const Tolerance(
        distance: distanceTolerance,
        velocity: velocityTolerance,
      ),
    );
    var next = sim.x(dt);
    var nextVel = sim.dx(dt);
    final dir = remaining.sign;
    if (dir != 0.0 && (next - target).sign == dir) {
      next = target;
      nextVel = 0.0;
    }
    final settled =
        (target - next).abs() <= distanceTolerance &&
        nextVel.abs() <= velocityTolerance;
    return settled
        ? (position: target, velocity: 0.0, settled: true)
        : (position: next, velocity: nextVel, settled: false);
  }
}

/// Smoothly interpolates discrete desktop mouse-wheel notches using a persistent
/// VSYNC [ScrollActivity] backed by a critically damped spring (`0 ms` under reduced motion).
class BistreSmoothWheelScroll extends StatefulWidget {
  const BistreSmoothWheelScroll({
    super.key,
    this.controller,
    required this.direction,
    required this.child,
  });

  final ScrollController? controller;
  final AxisDirection direction;
  final Widget child;

  @override
  State<BistreSmoothWheelScroll> createState() =>
      _BistreSmoothWheelScrollState();
}

class _BistreSmoothWheelScrollState extends State<BistreSmoothWheelScroll> {
  static const double _discreteWheelThreshold = 12.0;

  _SmoothWheelScrollActivity? _activeActivity;

  ScrollPosition? get _position {
    final ctrl = widget.controller;
    if (ctrl != null && ctrl.hasClients && ctrl.positions.length == 1) {
      final pos = ctrl.position;
      return pos.hasContentDimensions ? pos : null;
    }
    final scrollable = mounted ? Scrollable.maybeOf(context) : null;
    final pos = scrollable?.position;
    return pos != null && pos.hasContentDimensions ? pos : null;
  }

  _SmoothWheelScrollActivity? _liveActivityFor(ScrollPosition pos) {
    final activity = _activeActivity;
    return activity != null &&
            !activity.isDisposed &&
            identical(activity.position, pos)
        ? activity
        : null;
  }

  double _deltaForEvent(PointerScrollEvent event) {
    final baseAxis = axisDirectionToAxis(widget.direction);
    final shiftMouse =
        HardwareKeyboard.instance.isShiftPressed &&
        event.kind == PointerDeviceKind.mouse;
    final double raw;
    if (baseAxis == Axis.horizontal) {
      raw = event.scrollDelta.dx != 0.0
          ? event.scrollDelta.dx
          : (shiftMouse ? event.scrollDelta.dy : 0.0);
    } else {
      raw = shiftMouse ? 0.0 : event.scrollDelta.dy;
    }
    return axisDirectionIsReversed(widget.direction) ? -raw : raw;
  }

  double _baseOffsetFor(
    ScrollPosition pos,
    PointerScrollEvent event,
    double delta,
  ) {
    final live = _liveActivityFor(pos);
    if (live == null ||
        event.kind == PointerDeviceKind.trackpad ||
        delta.abs() < _discreteWheelThreshold) {
      return pos.pixels;
    }
    final remaining = live.targetOffset - pos.pixels;
    return (remaining != 0.0 && remaining.sign != delta.sign)
        ? pos.pixels
        : live.targetOffset;
  }

  static double _resolveFrameStepSec(BuildContext context) {
    final rawHz = View.maybeOf(context)?.display.refreshRate;
    final hz = (rawHz != null && rawHz.isFinite && rawHz > 0.0)
        ? rawHz.clamp(30.0, 240.0)
        : 60.0;
    return 1.0 / hz;
  }

  double? _acceptedDelta(ScrollPosition pos, PointerScrollEvent event) {
    if (!pos.physics.shouldAcceptUserOffset(pos)) return null;
    final delta = _deltaForEvent(event);
    if (delta == 0.0) return null;
    final target = (_baseOffsetFor(pos, event, delta) + delta).clamp(
      pos.minScrollExtent,
      pos.maxScrollExtent,
    );
    return (target - pos.pixels).abs() > 0.01 ? delta : null;
  }

  bool _canHandle(PointerScrollEvent event) {
    final pos = _position;
    return pos != null && _acceptedDelta(pos, event) != null;
  }

  void _cancelActivity() {
    final activity = _activeActivity;
    _activeActivity = null;
    if (activity != null && !activity.isDisposed) activity.delegate.goIdle();
  }

  bool _handleScroll(PointerScrollEvent event) {
    final pos = _position;
    if (pos == null) return false;
    final delta = _acceptedDelta(pos, event);
    if (delta == null) return false;
    if (BistreMotion.shouldReduceMotion(context) ||
        event.kind == PointerDeviceKind.trackpad ||
        delta.abs() < _discreteWheelThreshold) {
      _cancelActivity();
      pos.pointerScroll(delta);
      return true;
    }
    if (_liveActivityFor(pos) case final live?) {
      live.addDelta(delta);
      return true;
    }
    if (pos is! ScrollActivityDelegate) {
      pos.pointerScroll(delta);
      return true;
    }
    final target = (pos.pixels + delta).clamp(
      pos.minScrollExtent,
      pos.maxScrollExtent,
    );
    if ((target - pos.pixels).abs() < 0.5) return false;

    late final _SmoothWheelScrollActivity activity;
    activity = _SmoothWheelScrollActivity(
      delegate: pos as ScrollActivityDelegate,
      position: pos,
      initialTarget: target,
      nominalFrameStepSec: _resolveFrameStepSec(context),
      onDisposed: () {
        if (identical(_activeActivity, activity)) _activeActivity = null;
      },
    );
    _activeActivity = activity;
    pos.beginActivity(activity);
    return true;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final activity = _activeActivity;
    if (activity != null &&
        !activity.isDisposed &&
        BistreMotion.shouldReduceMotion(context)) {
      activity.requestImmediateSnap();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !activity.isDisposed) activity.snapToTarget();
      });
    }
  }

  @override
  void didUpdateWidget(covariant BistreSmoothWheelScroll oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller ||
        oldWidget.direction != widget.direction) {
      _cancelActivity();
    }
  }

  @override
  void dispose() {
    final activity = _activeActivity;
    _activeActivity = null;
    activity?.cancelSilently();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _SmoothWheelTarget(
    canHandle: _canHandle,
    onHandle: _handleScroll,
    onCancel: _cancelActivity,
    child: widget.child,
  );
}

class _SmoothWheelScrollActivity extends ScrollActivity {
  _SmoothWheelScrollActivity({
    required ScrollActivityDelegate delegate,
    required this.position,
    required double initialTarget,
    required double nominalFrameStepSec,
    required VoidCallback onDisposed,
  }) : _target = initialTarget,
       _nominalFrameStepSec = nominalFrameStepSec,
       _onDisposed = onDisposed,
       super(delegate) {
    _ticker = position.context.vsync.createTicker(_onTick)..start();
  }

  final ScrollPosition position;
  final double _nominalFrameStepSec;
  final VoidCallback _onDisposed;
  late final Ticker _ticker;

  double _target;
  double _velocity = 0.0;
  Duration? _lastElapsed;
  bool _disposed = false;
  bool _snapPending = false;

  double get targetOffset => _target;
  bool get isDisposed => _disposed;

  void requestImmediateSnap() => _snapPending = true;

  void addDelta(double delta) {
    if (_disposed) return;
    final current = position.pixels;
    final remaining = _target - current;
    final reversing = remaining != 0.0 && remaining.sign != delta.sign;
    _target = ((reversing ? current : _target) + delta).clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    if (reversing) _velocity = 0.0;
  }

  void snapToTarget() {
    if (_disposed) return;
    final clamped = _target.clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    _velocity = 0.0;
    if ((position.pixels - clamped).abs() > precisionErrorTolerance) {
      delegate.setPixels(clamped);
    }
    if (!_disposed) delegate.goIdle();
  }

  void cancelSilently() {
    if (_disposed) return;
    _disposed = true;
    _ticker.dispose();
    _onDisposed();
  }

  void _onTick(Duration elapsed) {
    if (_disposed) return;
    if (_snapPending) {
      snapToTarget();
      return;
    }
    final prev = _lastElapsed;
    final double dt;
    if (prev == null) {
      dt = elapsed == Duration.zero
          ? _nominalFrameStepSec
          : math.min(
              elapsed.inMicroseconds / 1e6,
              SmoothWheelSpring.maxStepSec,
            );
    } else {
      final deltaUs = (elapsed - prev).inMicroseconds;
      if (deltaUs <= 0) return;
      dt = math.min(deltaUs / 1e6, SmoothWheelSpring.maxStepSec);
    }
    _lastElapsed = elapsed;

    final minExt = position.minScrollExtent;
    final maxExt = position.maxScrollExtent;
    _target = _target.clamp(minExt, maxExt);
    final res = SmoothWheelSpring.step(
      position: position.pixels,
      velocity: _velocity,
      target: _target,
      dtSec: dt,
    );
    if (res.settled) {
      snapToTarget();
      return;
    }
    _velocity = res.velocity;
    final overscroll = delegate.setPixels(res.position.clamp(minExt, maxExt));
    if (!_disposed && overscroll.abs() > precisionErrorTolerance) {
      _velocity = 0.0;
      delegate.goIdle();
    }
  }

  @override
  bool get isScrolling => true;

  @override
  bool get shouldIgnorePointer => false;

  @override
  double get velocity => _velocity;

  @override
  void applyNewDimensions() => _target = _target.clamp(
    position.minScrollExtent,
    position.maxScrollExtent,
  );

  @override
  void dispose() {
    cancelSilently();
    super.dispose();
  }
}

class _SmoothWheelTarget extends SingleChildRenderObjectWidget {
  const _SmoothWheelTarget({
    required this.canHandle,
    required this.onHandle,
    required this.onCancel,
    required super.child,
  });

  final bool Function(PointerScrollEvent event) canHandle;
  final bool Function(PointerScrollEvent event) onHandle;
  final VoidCallback onCancel;

  @override
  _RenderSmoothWheelBox createRenderObject(BuildContext context) =>
      _RenderSmoothWheelBox(
        canHandle: canHandle,
        onHandle: onHandle,
        onCancel: onCancel,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderSmoothWheelBox renderObject,
  ) {
    renderObject
      ..canHandle = canHandle
      ..onHandle = onHandle
      ..onCancel = onCancel;
  }
}

class _SmoothWheelSignalTarget implements HitTestTarget {
  _SmoothWheelSignalTarget(this.box);

  final _RenderSmoothWheelBox box;

  @override
  void handleEvent(PointerEvent event, HitTestEntry<HitTestTarget> entry) =>
      box._handleSignalEvent(event);
}

class _RenderSmoothWheelBox extends RenderProxyBox {
  _RenderSmoothWheelBox({
    required this.canHandle,
    required this.onHandle,
    required this.onCancel,
  });

  bool Function(PointerScrollEvent event) canHandle;
  bool Function(PointerScrollEvent event) onHandle;
  VoidCallback onCancel;
  late final _SmoothWheelSignalTarget _signalTarget = _SmoothWheelSignalTarget(
    this,
  );

  static PointerScrollEvent? _activeEvent;
  static final List<_RenderSmoothWheelBox> _candidates =
      <_RenderSmoothWheelBox>[];

  static void _resolve(PointerEvent event) {
    final candidates = List<_RenderSmoothWheelBox>.of(_candidates);
    _candidates.clear();
    _activeEvent = null;
    if (event is! PointerScrollEvent) return;
    for (var i = candidates.length - 1; i >= 0; i--) {
      final box = candidates[i];
      if (box.attached && box.onHandle(event)) {
        event.respond(allowPlatformDefault: false);
        return;
      }
    }
  }

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    if (!size.contains(position)) return false;
    result.add(HitTestEntry<HitTestTarget>(_signalTarget));
    return super.hitTest(result, position: position);
  }

  void _handleSignalEvent(PointerEvent event) {
    if (event is PointerDownEvent ||
        event is PointerPanZoomStartEvent ||
        event is PointerPanZoomUpdateEvent ||
        event is PointerScrollInertiaCancelEvent) {
      onCancel();
      return;
    }
    if (event is! PointerScrollEvent || !canHandle(event)) return;
    if (!identical(_activeEvent, event)) {
      _activeEvent = event;
      _candidates.clear();
      GestureBinding.instance.pointerSignalResolver.register(event, _resolve);
    }
    _candidates.add(this);
  }
}
