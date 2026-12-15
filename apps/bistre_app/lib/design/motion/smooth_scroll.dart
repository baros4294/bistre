import 'dart:async' show scheduleMicrotask;

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../theme/bistre_theme.dart';

/// Wheel notches at or below this size come from precision trackpads or free-spin wheels
/// and pass through 1:1 with zero smoothing.
const double _kSmoothDeviceDelta = 16.0;

/// Smooth mouse-wheel scroll curve constants: C1 velocity-continuous cubic Hermite
/// segments matching Chromium's desktop wheel pacing (instant ~20 px Frame 1 motion from
/// rest, zero sawtooth velocity spikes across rapid notches, zero overshoot at 60-240 Hz).
const double _kMinScrollDurationSec = 0.17;
const double _kMaxScrollDurationSec = 0.24;
const double _kDurationPerPxSec = 0.00025;
const double _kInitialTangentFactor = 1.5;
const double _kMaxTangentFactor = 2.6;
const double _kMaxDtSec = 0.05;
const double _kSettlePosPx = 0.35;

/// Derives the first-frame step from the active display refresh rate (clamped to 60..240 Hz)
/// so 120/144/240 Hz displays never overshoot their first vsync tick.
double _firstTickDtFor(BuildContext? context) {
  final view = context == null ? null : View.maybeOf(context);
  final hz = view?.display.refreshRate ?? 60.0;
  final clampedHz = hz.clamp(60.0, 240.0);
  return 1.0 / clampedHz;
}

/// Global platform-adaptive [ScrollBehavior] installed on `WidgetsApp` (`main.dart`).
///
/// Smooths discrete desktop mouse-wheel ticks (`PointerDeviceKind.mouse`, delta > 16 px)
/// app-wide via a single continuous [_SmoothWheelActivity] on the scrollable's
/// [ScrollPositionWithSingleContext] (zero per-frame `jumpTo` / `IdleScrollActivity`
/// thrashing, preserving momentum across rapid notches), while leaving precision trackpad
/// pan-zoom, high-res wheels, mobile touch flings, and Reduce motion 100% native.
class BistreScrollBehavior extends ScrollBehavior {
  const BistreScrollBehavior();

  @override
  Widget buildOverscrollIndicator(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) {
    final inner = super.buildOverscrollIndicator(context, child, details);
    // ScrollViews already backed by SmoothScrollController smooth wheel events inside
    // `_SmoothWheelPosition` directly with zero jump-rewind.
    if (details.controller is SmoothScrollController) {
      return inner;
    }
    return _GlobalSmoothWheelScope(
      direction: details.direction,
      controller: details.controller,
      child: inner,
    );
  }
}

/// Smooth mouse-wheel scrolling (DESIGN §6): wheel notches update a continuous target driven
/// directly by Flutter's display vsync clock (`Ticker`) with an analytical critically damped
/// spring (~170 ms settle), preserving momentum across rapid notches with zero activity restarts
/// and zero idle frames once settled. Trackpads stay 1:1 (small deltas or pan-zoom), and Reduce
/// motion snaps immediately.
class SmoothScrollController extends ScrollController {
  SmoothScrollController({super.initialScrollOffset});

  @override
  ScrollPosition createScrollPosition(
    ScrollPhysics physics,
    ScrollContext context,
    ScrollPosition? oldPosition,
  ) {
    return _SmoothWheelPosition(
      physics: physics,
      context: context,
      initialPixels: initialScrollOffset,
      keepScrollOffset: keepScrollOffset,
      oldPosition: oldPosition,
      debugLabel: debugLabel,
    );
  }
}

/// Owns a [SmoothScrollController] for a scroll view that has no state of its own.
class SmoothScrollable extends StatefulWidget {
  const SmoothScrollable({super.key, required this.builder});

  final Widget Function(BuildContext context, ScrollController controller)
  builder;

  @override
  State<SmoothScrollable> createState() => _SmoothScrollableState();
}

class _SmoothScrollableState extends State<SmoothScrollable> {
  final SmoothScrollController _controller = SmoothScrollController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _controller);
}

class _GlobalSmoothWheelScope extends StatefulWidget {
  const _GlobalSmoothWheelScope({
    required this.direction,
    required this.controller,
    required this.child,
  });

  final AxisDirection direction;
  final ScrollController? controller;
  final Widget child;

  @override
  State<_GlobalSmoothWheelScope> createState() =>
      _GlobalSmoothWheelScopeState();
}

class _GlobalSmoothWheelScopeState extends State<_GlobalSmoothWheelScope> {
  double? _pendingWheelDelta;
  double? _pendingStartPixels;
  ScrollPositionWithSingleContext? _pendingPos;
  _SmoothWheelActivity? _activeWheel;
  double? _carriedTarget;
  double _carriedVelocity = 0.0;
  double _carriedDirection = 0.0;
  int _pendingToken = 0;

  @override
  void dispose() {
    _pendingToken++;
    _activeWheel = null;
    super.dispose();
  }

  void _clearPending() {
    _pendingWheelDelta = null;
    _pendingStartPixels = null;
    _pendingPos = null;
    _carriedTarget = null;
    _carriedVelocity = 0.0;
    _carriedDirection = 0.0;
  }

  ScrollPositionWithSingleContext? _resolvePosition() {
    final ctrl = widget.controller;
    if (ctrl != null && ctrl.hasClients && ctrl.positions.length == 1) {
      final pos = ctrl.position;
      return pos is ScrollPositionWithSingleContext ? pos : null;
    }
    return null;
  }

  double _scrollDeltaFor(PointerScrollEvent event) {
    final axis = axisDirectionToAxis(widget.direction);
    final raw = axis == Axis.vertical
        ? event.scrollDelta.dy
        : (event.scrollDelta.dx != 0.0
              ? event.scrollDelta.dx
              : (HardwareKeyboard.instance.isShiftPressed
                    ? event.scrollDelta.dy
                    : 0.0));
    return axisDirectionIsReversed(widget.direction) ? -raw : raw;
  }

  void _onPointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    if (event.kind != PointerDeviceKind.mouse) {
      _clearPending();
      return;
    }
    if (HardwareKeyboard.instance.isControlPressed ||
        HardwareKeyboard.instance.isMetaPressed) {
      _clearPending();
      return;
    }
    final delta = _scrollDeltaFor(event);
    if (delta == 0.0 ||
        delta.abs() <= _kSmoothDeviceDelta ||
        BistreMotion.shouldReduceMotion(context)) {
      _clearPending();
      return;
    }
    final pos = _resolvePosition();
    if (pos == null ||
        pos is _SmoothWheelPosition ||
        !pos.hasPixels ||
        !pos.hasContentDimensions ||
        !pos.physics.shouldAcceptUserOffset(pos)) {
      _clearPending();
      return;
    }
    // Snapshot live state BEFORE Scrollable's PointerSignalResolver runs its synchronous
    // jump so _onScrollUpdate can rewind before drawFrame() and resume one smooth activity
    // with carried velocity and accumulated target.
    _pendingWheelDelta = delta;
    _pendingStartPixels = pos.pixels;
    _pendingPos = pos;
    final active = _activeWheel;
    if (active != null && active.isActive && identical(active.position, pos)) {
      _carriedTarget = active.target;
      _carriedVelocity = active.velocity;
      _carriedDirection = active.direction;
    } else {
      _carriedTarget = null;
      _carriedVelocity = 0.0;
      _carriedDirection = 0.0;
    }
  }

  bool _onScrollUpdate(ScrollUpdateNotification notification) {
    if (notification.depth != 0) return false;
    final delta = _pendingWheelDelta;
    final startPixels = _pendingStartPixels;
    final pos = _pendingPos;
    if (delta == null || startPixels == null || pos == null) return false;
    final carriedTarget = _carriedTarget;
    final carriedVelocity = _carriedVelocity;
    final carriedDirection = _carriedDirection;
    _clearPending();
    if (!pos.hasPixels || !pos.hasContentDimensions) return false;

    // Rewind the synchronous pointer-scroll jump before any frame paints and hand off to
    // one continuous _SmoothWheelActivity (zero per-frame jumpTo / IdleScrollActivity).
    pos.correctPixels(startPixels);
    final dir = delta.sign;
    final bool sameDirection =
        carriedTarget != null &&
        carriedDirection != 0.0 &&
        dir == carriedDirection;
    final double target = sameDirection
        ? (carriedTarget + delta).clamp(
            pos.minScrollExtent,
            pos.maxScrollExtent,
          )
        : (startPixels + delta).clamp(pos.minScrollExtent, pos.maxScrollExtent);
    if ((target - startPixels).abs() < 0.5) return false;

    // Start _SmoothWheelActivity in a microtask so ScrollPosition.jumpTo's trailing
    // goBallistic(0.0) / goIdle() finishes first without cancelling our activity.
    final token = ++_pendingToken;
    final initialVelocity = sameDirection ? carriedVelocity : 0.0;
    final firstTickDt = _firstTickDtFor(context);
    scheduleMicrotask(() {
      if (!mounted ||
          token != _pendingToken ||
          !pos.hasPixels ||
          !pos.hasContentDimensions) {
        return;
      }
      late final _SmoothWheelActivity next;
      next = _SmoothWheelActivity(
        pos,
        vsync: pos.context.vsync,
        initialTarget: target,
        initialVelocity: initialVelocity,
        firstTickDtSec: firstTickDt,
        onDisposed: () {
          if (identical(_activeWheel, next)) _activeWheel = null;
        },
      );
      _activeWheel = next;
      pos.beginActivity(next);
    });
    return false;
  }

  @override
  Widget build(BuildContext context) {
    return NotificationListener<ScrollUpdateNotification>(
      onNotification: _onScrollUpdate,
      child: Listener(
        behavior: HitTestBehavior.translucent,
        onPointerSignal: _onPointerSignal,
        onPointerDown: (_) {
          _pendingToken++;
          _activeWheel = null;
          _clearPending();
        },
        child: widget.child,
      ),
    );
  }
}

class _SmoothWheelPosition extends ScrollPositionWithSingleContext {
  _SmoothWheelPosition({
    required super.physics,
    required super.context,
    super.initialPixels,
    super.keepScrollOffset,
    super.oldPosition,
    super.debugLabel,
  });

  _SmoothWheelActivity? _wheelActivity;

  @override
  void beginActivity(ScrollActivity? newActivity) {
    if (!identical(newActivity, _wheelActivity)) {
      _wheelActivity = null;
    }
    super.beginActivity(newActivity);
  }

  @override
  void pointerScroll(double delta) {
    if (delta == 0) return;
    if (delta.abs() <= _kSmoothDeviceDelta ||
        BistreMotion.shouldReduceMotion(context.storageContext)) {
      _wheelActivity = null;
      super.pointerScroll(delta);
      return;
    }

    final active = _wheelActivity;
    if (active != null && identical(activity, active)) {
      updateUserScrollDirection(
        delta < 0 ? ScrollDirection.forward : ScrollDirection.reverse,
      );
      active.addDelta(delta);
      return;
    }

    final target = (pixels + delta).clamp(minScrollExtent, maxScrollExtent);
    if ((target - pixels).abs() < 0.5) {
      return;
    }

    updateUserScrollDirection(
      delta < 0 ? ScrollDirection.forward : ScrollDirection.reverse,
    );
    final nextActivity = _SmoothWheelActivity(
      this,
      vsync: context.vsync,
      initialTarget: target,
      firstTickDtSec: _firstTickDtFor(context.storageContext),
    );
    _wheelActivity = nextActivity;
    beginActivity(nextActivity);
  }
}

class _SmoothWheelActivity extends ScrollActivity {
  _SmoothWheelActivity(
    this._position, {
    required TickerProvider vsync,
    required double initialTarget,
    double initialVelocity = 0.0,
    required double firstTickDtSec,
    VoidCallback? onDisposed,
  }) : _target = initialTarget,
       _direction = (initialTarget - _position.pixels).sign,
       _velocity = initialVelocity,
       _firstTickDtSec = firstTickDtSec,
       _onDisposed = onDisposed,
       super(_position) {
    _startSegment(
      fromPixels: _position.pixels,
      toTarget: initialTarget,
      carryVelocity: initialVelocity,
    );
    _ticker = vsync.createTicker(_onTick)..start();
  }

  final ScrollPositionWithSingleContext _position;
  final double _firstTickDtSec;
  final VoidCallback? _onDisposed;
  late final Ticker _ticker;
  double _segmentStart = 0.0;
  double _segmentElapsedSec = 0.0;
  double _segmentDurationSec = _kMinScrollDurationSec;
  double _segmentStartVelocity = 0.0;
  double _target;
  double _direction;
  double _velocity;
  Duration? _lastElapsed;
  bool _disposed = false;

  ScrollPositionWithSingleContext get position => _position;
  bool get isActive => !_disposed && _ticker.isActive;
  double get target => _target;
  double get direction => _direction;

  void _startSegment({
    required double fromPixels,
    required double toTarget,
    required double carryVelocity,
  }) {
    final dist = toTarget - fromPixels;
    final dur = (0.145 + dist.abs() * _kDurationPerPxSec).clamp(
      _kMinScrollDurationSec,
      _kMaxScrollDurationSec,
    );
    _segmentStart = fromPixels;
    _segmentElapsedSec = 0.0;
    _segmentDurationSec = dur;
    if (dist.abs() < _kSettlePosPx) {
      _segmentStartVelocity = 0.0;
      return;
    }
    final avgVel = dist / dur;
    // Clamp carried velocity to [0, 2.6 * avgVel] in the travel direction so the cubic
    // Hermite curve stays strictly monotonic (zero overshoot) and C1 velocity-continuous.
    final sameSign = carryVelocity != 0.0 && carryVelocity.sign == dist.sign;
    if (sameSign) {
      final maxAbs = avgVel.abs() * _kMaxTangentFactor;
      final clampedAbs = carryVelocity.abs().clamp(0.0, maxAbs);
      _segmentStartVelocity = dist.sign * clampedAbs;
    } else {
      // From rest or on direction reversal, apply a crisp ease-out initial tangent so
      // Frame 1 moves ~20% immediately (zero acceleration lag, no harsh jolt).
      _segmentStartVelocity = avgVel * _kInitialTangentFactor;
    }
  }

  void addDelta(double delta) {
    final dir = delta.sign;
    final currentPos = _position.pixels;
    final double nextTarget;
    final double carryVel;
    if (_direction != 0 && dir != _direction) {
      // Reversing wheel direction zeros carried velocity and retargets from live position.
      carryVel = 0.0;
      nextTarget = (currentPos + delta).clamp(
        _position.minScrollExtent,
        _position.maxScrollExtent,
      );
    } else {
      carryVel = _velocity;
      nextTarget = (_target + delta).clamp(
        _position.minScrollExtent,
        _position.maxScrollExtent,
      );
    }
    _target = nextTarget;
    _direction = dir;
    _startSegment(
      fromPixels: currentPos,
      toTarget: nextTarget,
      carryVelocity: carryVel,
    );
  }

  void _onTick(Duration elapsed) {
    final prev = _lastElapsed;
    _lastElapsed = elapsed;
    // Step immediately on the first vsync tick using the display's actual frame period.
    final dtSec = prev == null
        ? _firstTickDtSec
        : ((elapsed - prev).inMicroseconds / 1e6).clamp(0.0, _kMaxDtSec);
    if (dtSec <= 0) return;

    final minExtent = _position.minScrollExtent;
    final maxExtent = _position.maxScrollExtent;
    _target = _target.clamp(minExtent, maxExtent);
    _segmentElapsedSec += dtSec;
    final u = (_segmentElapsedSec / _segmentDurationSec).clamp(0.0, 1.0);
    final u2 = u * u;
    final u3 = u2 * u;

    // Cubic Hermite evaluation with end tangent v1 = 0:
    // p(u) = (2u^3 - 3u^2 + 1)*p0 + (u^3 - 2u^2 + u)*(v0*T) + (-2u^3 + 3u^2)*p1
    final h00 = 2.0 * u3 - 3.0 * u2 + 1.0;
    final h10 = u3 - 2.0 * u2 + u;
    final h01 = -2.0 * u3 + 3.0 * u2;
    final m0 = _segmentStartVelocity * _segmentDurationSec;
    final nextPos = (h00 * _segmentStart + h10 * m0 + h01 * _target).clamp(
      minExtent,
      maxExtent,
    );
    final dpDu =
        6.0 * (u2 - u) * (_segmentStart - _target) +
        (3.0 * u2 - 4.0 * u + 1.0) * m0;
    _velocity = dpDu / _segmentDurationSec;

    final atBounds =
        (nextPos <= minExtent && _target <= minExtent) ||
        (nextPos >= maxExtent && _target >= maxExtent);
    if (atBounds || u >= 1.0 || (_target - nextPos).abs() <= _kSettlePosPx) {
      _position.setPixels(_target);
      _velocity = 0.0;
      _ticker.stop();
      delegate.goIdle();
      return;
    }

    final overscroll = _position.setPixels(nextPos);
    if (overscroll != 0) {
      _velocity = 0.0;
      _ticker.stop();
      delegate.goIdle();
    }
  }

  @override
  bool get shouldIgnorePointer => false;

  @override
  bool get isScrolling => true;

  @override
  double get velocity => _velocity;

  @override
  void dispose() {
    _disposed = true;
    _ticker.dispose();
    _onDisposed?.call();
    super.dispose();
  }
}
