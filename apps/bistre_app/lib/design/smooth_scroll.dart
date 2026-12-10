import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import 'bistre_theme.dart';

/// Wheel notches at or below this size come from precision trackpads or free-spin wheels
/// and pass through 1:1 with zero smoothing.
const double _kSmoothDeviceDelta = 16.0;

/// Critically damped angular frequency (rad/s): reaches 98% of target in ~170 ms with
/// zero overshoot at any display refresh rate (60/120/144/240 Hz).
const double _kWheelSpringOmega = 28.0;
const double _kMaxDtSec = 0.05;
const double _kSettlePosPx = 0.25;
const double _kSettleVelPxPerSec = 4.0;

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
/// app-wide via [PointerSignalResolver] + display-vsync critically damped spring, while
/// leaving precision trackpad pan-zoom, high-res wheels, mobile touch flings, and Reduce
/// motion 100% native.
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
    // `_SmoothWheelPosition` directly.
    if (details.controller is SmoothScrollController) {
      return inner;
    }
    return _GlobalSmoothWheelScope(
      axis: axisDirectionToAxis(details.direction),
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
    required this.axis,
    required this.controller,
    required this.child,
  });

  final Axis axis;
  final ScrollController? controller;
  final Widget child;

  @override
  State<_GlobalSmoothWheelScope> createState() =>
      _GlobalSmoothWheelScopeState();
}

class _GlobalSmoothWheelScopeState extends State<_GlobalSmoothWheelScope>
    with SingleTickerProviderStateMixin {
  Ticker? _ticker;
  ScrollPosition? _activePos;
  double _target = 0.0;
  double _direction = 0.0;
  double _velocity = 0.0;
  Duration? _lastElapsed;
  double _firstTickDtSec = 1.0 / 60.0;
  double? _pendingWheelDelta;
  double? _pendingStartPixels;
  ScrollPosition? _pendingPos;
  bool _applyingSpringStep = false;

  @override
  void dispose() {
    _stop();
    super.dispose();
  }

  void _stop() {
    _ticker?.stop();
    _ticker?.dispose();
    _ticker = null;
    _activePos = null;
    _velocity = 0.0;
    _lastElapsed = null;
    _clearPending();
  }

  void _clearPending() {
    _pendingWheelDelta = null;
    _pendingStartPixels = null;
    _pendingPos = null;
  }

  ScrollPosition? _resolvePosition() {
    final ctrl = widget.controller;
    if (ctrl != null && ctrl.hasClients && ctrl.positions.length == 1) {
      return ctrl.position;
    }
    return Scrollable.maybeOf(context)?.position;
  }

  void _onPointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    if (event.kind != PointerDeviceKind.mouse) {
      _stop();
      return;
    }
    final delta = widget.axis == Axis.vertical
        ? event.scrollDelta.dy
        : event.scrollDelta.dx;
    if (delta == 0 ||
        delta.abs() <= _kSmoothDeviceDelta ||
        BistreMotion.shouldReduceMotion(context)) {
      _stop();
      return;
    }
    final pos = _resolvePosition();
    if (pos == null || !pos.hasPixels || !pos.hasContentDimensions) return;
    if (pos is _SmoothWheelPosition) return;
    // Record the pre-jump offset so when Scrollable applies its synchronous jump in
    // PointerSignalResolver.resolve(), we immediately rewind `pixels` before drawFrame()
    // and animate smoothly across display vsync ticks.
    _pendingWheelDelta = delta;
    _pendingStartPixels = pos.pixels;
    _pendingPos = pos;
  }

  bool _onScrollUpdate(ScrollUpdateNotification notification) {
    if (_applyingSpringStep || notification.depth != 0) return false;
    final delta = _pendingWheelDelta;
    final startPixels = _pendingStartPixels;
    final pos = _pendingPos;
    if (delta == null || startPixels == null || pos == null) return false;
    _clearPending();
    if (!pos.hasPixels || !pos.hasContentDimensions) return false;
    // Rewind the synchronous pointer-scroll jump before any frame paints and glide instead.
    pos.correctPixels(startPixels);
    _applyDelta(pos, delta);
    return false;
  }

  void _applyDelta(ScrollPosition pos, double delta) {
    final dir = delta.sign;
    if (_ticker != null && _ticker!.isActive && identical(_activePos, pos)) {
      if (_direction != 0 && dir != _direction) {
        _velocity = 0.0;
        _target = (pos.pixels + delta).clamp(
          pos.minScrollExtent,
          pos.maxScrollExtent,
        );
      } else {
        _target = (_target + delta).clamp(
          pos.minScrollExtent,
          pos.maxScrollExtent,
        );
      }
      _direction = dir;
      return;
    }
    _stop();
    _activePos = pos;
    _target = (pos.pixels + delta).clamp(
      pos.minScrollExtent,
      pos.maxScrollExtent,
    );
    if ((_target - pos.pixels).abs() < 0.5) return;
    _direction = dir;
    _velocity = 0.0;
    _lastElapsed = null;
    _firstTickDtSec = _firstTickDtFor(context);
    _ticker = createTicker(_onTick)..start();
  }

  void _onTick(Duration elapsed) {
    final pos = _activePos;
    if (!mounted ||
        pos == null ||
        !pos.hasPixels ||
        !pos.hasContentDimensions) {
      _stop();
      return;
    }
    final prev = _lastElapsed;
    _lastElapsed = elapsed;
    final dtSec = prev == null
        ? _firstTickDtSec
        : ((elapsed - prev).inMicroseconds / 1e6).clamp(0.0, _kMaxDtSec);
    if (dtSec <= 0) return;

    final minExtent = pos.minScrollExtent;
    final maxExtent = pos.maxScrollExtent;
    _target = _target.clamp(minExtent, maxExtent);
    final current = pos.pixels;
    final x0 = current - _target;
    final decay = math.exp(-_kWheelSpringOmega * dtSec);
    final c2 = _velocity + _kWheelSpringOmega * x0;
    final nextX = (x0 + c2 * dtSec) * decay;
    final nextV = (c2 - _kWheelSpringOmega * (x0 + c2 * dtSec)) * decay;

    final nextPos = (_target + nextX).clamp(minExtent, maxExtent);
    _velocity = nextV;

    final atBounds =
        (nextPos <= minExtent && _target <= minExtent) ||
        (nextPos >= maxExtent && _target >= maxExtent);
    _applyingSpringStep = true;
    try {
      if (atBounds ||
          ((nextPos - _target).abs() <= _kSettlePosPx &&
              nextV.abs() <= _kSettleVelPxPerSec)) {
        pos.jumpTo(_target);
        _stop();
        return;
      }
      pos.jumpTo(nextPos);
    } finally {
      _applyingSpringStep = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    return NotificationListener<ScrollUpdateNotification>(
      onNotification: _onScrollUpdate,
      child: Listener(
        behavior: HitTestBehavior.translucent,
        onPointerSignal: _onPointerSignal,
        onPointerDown: (_) => _stop(),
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
    required double firstTickDtSec,
  }) : _target = initialTarget,
       _direction = (initialTarget - _position.pixels).sign,
       _firstTickDtSec = firstTickDtSec,
       super(_position) {
    _ticker = vsync.createTicker(_onTick)..start();
  }

  final _SmoothWheelPosition _position;
  final double _firstTickDtSec;
  late final Ticker _ticker;
  double _target;
  double _direction;
  double _velocity = 0.0;
  Duration? _lastElapsed;

  void addDelta(double delta) {
    final dir = delta.sign;
    if (_direction != 0 && dir != _direction) {
      // Reversing wheel direction zeros carried velocity and retargets from live position.
      _velocity = 0.0;
      _target = (_position.pixels + delta).clamp(
        _position.minScrollExtent,
        _position.maxScrollExtent,
      );
    } else {
      _target = (_target + delta).clamp(
        _position.minScrollExtent,
        _position.maxScrollExtent,
      );
    }
    _direction = dir;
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
    final pos = _position.pixels;
    final x0 = pos - _target;
    final decay = math.exp(-_kWheelSpringOmega * dtSec);
    final c2 = _velocity + _kWheelSpringOmega * x0;
    final nextX = (x0 + c2 * dtSec) * decay;
    final nextV = (c2 - _kWheelSpringOmega * (x0 + c2 * dtSec)) * decay;

    final nextPos = (_target + nextX).clamp(minExtent, maxExtent);
    _velocity = nextV;

    final atBounds =
        (nextPos <= minExtent && _target <= minExtent) ||
        (nextPos >= maxExtent && _target >= maxExtent);
    if (atBounds ||
        ((nextPos - _target).abs() <= _kSettlePosPx &&
            nextV.abs() <= _kSettleVelPxPerSec)) {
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
    _ticker.dispose();
    super.dispose();
  }
}
