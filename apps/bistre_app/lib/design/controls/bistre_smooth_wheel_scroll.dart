import 'dart:math' as math;

import 'package:flutter/foundation.dart' show precisionErrorTolerance;
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart' show Ticker;
import 'package:flutter/services.dart' show HardwareKeyboard;
import 'package:flutter/widgets.dart';

import '../theme/bistre_theme.dart';

/// Smoothly interpolates discrete desktop mouse-wheel notches using a persistent
/// VSYNC [ScrollActivity] backed by a critically damped spring (zero overshoot,
/// `0 ms` snap under reduced motion), while passing trackpad events and fine
/// deltas through 1:1.
class BistreSmoothWheelScroll extends StatefulWidget {
  const BistreSmoothWheelScroll({
    super.key,
    required this.controller,
    required this.direction,
    required this.child,
  });

  final ScrollController controller;
  final AxisDirection direction;
  final Widget child;

  @override
  State<BistreSmoothWheelScroll> createState() =>
      _BistreSmoothWheelScrollState();
}

class _BistreSmoothWheelScrollState extends State<BistreSmoothWheelScroll> {
  static const double _discreteWheelThreshold = 20.0;

  _SmoothWheelScrollActivity? _activeActivity;

  ScrollPosition? get _position {
    if (!widget.controller.hasClients ||
        widget.controller.positions.length != 1) {
      return null;
    }
    final pos = widget.controller.position;
    return pos.hasContentDimensions ? pos : null;
  }

  _SmoothWheelScrollActivity? _liveActivityFor(ScrollPosition pos) {
    final activity = _activeActivity;
    if (activity == null ||
        activity.isDisposed ||
        !identical(activity.position, pos)) {
      return null;
    }
    return activity;
  }

  double _deltaForEvent(PointerScrollEvent event) {
    final baseAxis = axisDirectionToAxis(widget.direction);
    final flipAxes =
        HardwareKeyboard.instance.isShiftPressed &&
        event.kind == PointerDeviceKind.mouse;
    final axis = flipAxes ? flipAxis(baseAxis) : baseAxis;
    final raw = axis == Axis.vertical
        ? event.scrollDelta.dy
        : event.scrollDelta.dx;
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
    final reversing = remaining != 0.0 && remaining.sign != delta.sign;
    return reversing ? pos.pixels : live.targetOffset;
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
    final base = _baseOffsetFor(pos, event, delta);
    final target = (base + delta).clamp(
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
    if (activity == null || activity.isDisposed) return;
    activity.delegate.goIdle();
  }

  bool _handleScroll(PointerScrollEvent event) {
    final pos = _position;
    if (pos == null) return false;
    final delta = _acceptedDelta(pos, event);
    if (delta == null) return false;
    final reduce = BistreMotion.shouldReduceMotion(context);
    if (reduce ||
        event.kind == PointerDeviceKind.trackpad ||
        delta.abs() < _discreteWheelThreshold) {
      _cancelActivity();
      pos.pointerScroll(delta);
      return true;
    }

    final live = _liveActivityFor(pos);
    if (live != null) {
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

    final frameStepSec = _resolveFrameStepSec(context);
    late final _SmoothWheelScrollActivity activity;
    activity = _SmoothWheelScrollActivity(
      delegate: pos as ScrollActivityDelegate,
      position: pos,
      initialTarget: target,
      nominalFrameStepSec: frameStepSec,
      onDisposed: () {
        if (identical(_activeActivity, activity)) {
          _activeActivity = null;
        }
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
        if (!mounted || activity.isDisposed) return;
        activity.snapToTarget();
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

/// Persistent-ticker [ScrollActivity] that integrates discrete desktop wheel
/// targets with an analytical critically damped spring on every VSYNC frame.
///
/// Subsequent wheel notches update [_target] in place without restarting the
/// [Ticker] or calling `jumpTo`, keeping a single scroll lifecycle with zero
/// dropped VSYNC frames and zero overshoot.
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

  static const double _wheelSpringStiffness = 260.0;
  static final double _wheelSpringOmega = math.sqrt(_wheelSpringStiffness);
  static const double _maxStepSec = 0.05;
  static const Tolerance _wheelTolerance = Tolerance(
    distance: 0.5,
    velocity: 15.0,
  );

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

  void requestImmediateSnap() {
    _snapPending = true;
  }

  void addDelta(double delta) {
    if (_disposed) return;
    final current = position.pixels;
    final remaining = _target - current;
    final reversing = remaining != 0.0 && remaining.sign != delta.sign;
    final base = reversing ? current : _target;
    _target = (base + delta).clamp(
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
    if (!_disposed) {
      delegate.goIdle();
    }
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
    final double dt;
    final prev = _lastElapsed;
    if (prev == null) {
      dt = elapsed == Duration.zero
          ? _nominalFrameStepSec
          : math.min(elapsed.inMicroseconds / 1e6, _maxStepSec);
    } else {
      final deltaUs = (elapsed - prev).inMicroseconds;
      if (deltaUs <= 0) return;
      dt = math.min(deltaUs / 1e6, _maxStepSec);
    }
    _lastElapsed = elapsed;

    final minExt = position.minScrollExtent;
    final maxExt = position.maxScrollExtent;
    _target = _target.clamp(minExt, maxExt);
    final current = position.pixels;
    final remaining = _target - current;
    if (remaining.abs() <= _wheelTolerance.distance &&
        _velocity.abs() <= _wheelTolerance.velocity) {
      snapToTarget();
      return;
    }

    final y0 = current - _target;
    final b = _velocity + _wheelSpringOmega * y0;
    final yTerm = y0 + b * dt;
    final decay = math.exp(-_wheelSpringOmega * dt);
    var next = _target + yTerm * decay;
    var nextVel = (b - _wheelSpringOmega * yTerm) * decay;
    final dir = remaining.sign;
    if (dir != 0.0 && (next - _target).sign == dir) {
      next = _target;
      nextVel = 0.0;
    }

    if ((_target - next).abs() <= _wheelTolerance.distance &&
        nextVel.abs() <= _wheelTolerance.velocity) {
      snapToTarget();
      return;
    }

    _velocity = nextVel;
    final overscroll = delegate.setPixels(next.clamp(minExt, maxExt));
    if (_disposed) return;
    if (overscroll.abs() > precisionErrorTolerance) {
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
  void applyNewDimensions() {
    _target = _target.clamp(position.minScrollExtent, position.maxScrollExtent);
  }

  @override
  void dispose() {
    if (!_disposed) {
      _disposed = true;
      _ticker.dispose();
      _onDisposed();
    }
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
  void handleEvent(PointerEvent event, HitTestEntry<HitTestTarget> entry) {
    box._handleSignalEvent(event);
  }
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
    final count = _candidates.length;
    if (count == 0) {
      _activeEvent = null;
      return;
    }
    if (count == 1) {
      final box = _candidates[0];
      _candidates.clear();
      _activeEvent = null;
      if (event is PointerScrollEvent && box.attached && box.onHandle(event)) {
        event.respond(allowPlatformDefault: false);
      }
      return;
    }
    final candidates = List<_RenderSmoothWheelBox>.of(_candidates);
    _candidates.clear();
    _activeEvent = null;
    if (event is! PointerScrollEvent) return;
    for (var i = candidates.length - 1; i >= 0; i--) {
      final box = candidates[i];
      if (!box.attached) continue;
      if (box.onHandle(event)) {
        event.respond(allowPlatformDefault: false);
        return;
      }
    }
  }

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    if (!size.contains(position)) return false;
    // Register a non-RenderObject signal target before children so wheel smoothing
    // runs before Scrollable's inner Listener without altering RenderBox hitTest order.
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
