import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import 'bistre_theme.dart';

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

class _SmoothWheelPosition extends ScrollPositionWithSingleContext {
  _SmoothWheelPosition({
    required super.physics,
    required super.context,
    super.initialPixels,
    super.keepScrollOffset,
    super.oldPosition,
    super.debugLabel,
  });

  /// Wheel notches at or below this size come from smooth devices and stay 1:1.
  static const double _smoothDeviceDelta = 16;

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
    if (delta.abs() <= _smoothDeviceDelta ||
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
  }) : _target = initialTarget,
       _direction = (initialTarget - _position.pixels).sign,
       super(_position) {
    _ticker = vsync.createTicker(_onTick)..start();
  }

  /// Critically damped angular frequency (rad/s): reaches 98% of target in ~170 ms with
  /// zero overshoot at any display refresh rate (60/120/144/240 Hz).
  static const double _omega = 28.0;
  static const double _firstTickDtSec = 1.0 / 60.0;
  static const double _maxDtSec = 0.05;
  static const double _settlePosPx = 0.25;
  static const double _settleVelPxPerSec = 4.0;

  final _SmoothWheelPosition _position;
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
    // Step immediately on the first vsync tick (`elapsed == 0`) instead of dropping a frame.
    final dtSec = prev == null
        ? _firstTickDtSec
        : ((elapsed - prev).inMicroseconds / 1e6).clamp(0.0, _maxDtSec);
    if (dtSec <= 0) return;

    final minExtent = _position.minScrollExtent;
    final maxExtent = _position.maxScrollExtent;
    _target = _target.clamp(minExtent, maxExtent);
    final pos = _position.pixels;
    final x0 = pos - _target;
    final decay = math.exp(-_omega * dtSec);
    final c2 = _velocity + _omega * x0;
    final nextX = (x0 + c2 * dtSec) * decay;
    final nextV = (c2 - _omega * (x0 + c2 * dtSec)) * decay;

    final nextPos = (_target + nextX).clamp(minExtent, maxExtent);
    _velocity = nextV;

    final atBounds =
        (nextPos <= minExtent && _target <= minExtent) ||
        (nextPos >= maxExtent && _target >= maxExtent);
    if (atBounds ||
        (nextPos - _target).abs() <= _settlePosPx &&
            nextV.abs() <= _settleVelPxPerSec) {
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
