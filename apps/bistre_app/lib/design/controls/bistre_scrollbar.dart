import 'dart:async';

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../motion/disclosure_reveal.dart' show CriticallyDampedSpringSimulation;
import '../theme/bistre_theme.dart';

/// Hairline scrollbar meeting WCAG 2.2 AA non-text UI contrast (`>= 3.0:1`
/// across all four Sepia Book presets and `>= 3.5:1` in High Contrast).
///
/// Fades in smoothly at 60/120 Hz on scroll and pointer hover (`BistreMotion.arriving`),
/// snaps instantaneously under reduced motion (`Duration.zero`), hugs the viewport edge
/// (`crossAxisMargin: 2`) so right/start-edge action buttons are never obscured in LTR or
/// Arabic RTL, and disables nested ancestor scrollbars to prevent double thumbs.
class BistreScrollbar extends StatelessWidget {
  const BistreScrollbar({
    super.key,
    required this.child,
    this.controller,
    this.thumbVisibility,
    this.scrollbarOrientation,
    this.interactive = true,
    this.hovered = false,
  });

  final Widget child;
  final ScrollController? controller;
  final bool? thumbVisibility;
  final ScrollbarOrientation? scrollbarOrientation;
  final bool interactive;
  final bool hovered;

  static final Map<int, Color> _thumbCache = <int, Color>{};

  /// Resolves the scrollbar thumb color meeting WCAG 2.2 AA non-text contrast
  /// against both `bgCanvas` and `bgSurface`.
  static Color resolveThumbColor(
    BistreThemeData theme, {
    bool hovered = false,
  }) {
    final base = hovered ? theme.accentBrass : theme.borderControl;
    final key = Object.hash(
      theme.bgCanvas.toARGB32(),
      theme.bgSurface.toARGB32(),
      theme.inkPrimary.toARGB32(),
      base.toARGB32(),
      theme.reducedEffects,
    );
    return _thumbCache.putIfAbsent(
      key,
      () => BistreAccentOption.readableInk(
        base,
        <Color>[theme.bgCanvas, theme.bgSurface],
        theme.inkPrimary,
        minRatio: theme.reducedEffects ? 3.5 : 3.0,
      ),
    );
  }

  /// Resolves the VSYNC fade duration (`Duration.zero` under reduced motion).
  static Duration resolveFadeDuration(BuildContext context) =>
      BistreMotion.shouldReduceMotion(context)
      ? Duration.zero
      : BistreMotion.arriving;

  static const ScrollBehavior _noScrollbarBehavior = _NoScrollbarBehavior();

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final reduced = BistreMotion.shouldReduceMotion(context);
    final thumbColor = resolveThumbColor(theme, hovered: hovered);
    return RawScrollbar(
      controller: controller,
      thumbVisibility: thumbVisibility,
      scrollbarOrientation: scrollbarOrientation,
      interactive: interactive,
      thumbColor: thumbColor,
      radius: const Radius.circular(999),
      thickness: theme.reducedEffects ? 5.0 : 4.0,
      crossAxisMargin: 2.0,
      mainAxisMargin: 4.0,
      minThumbLength: 32.0,
      fadeDuration: reduced ? Duration.zero : BistreMotion.arriving,
      timeToFade: const Duration(milliseconds: 800),
      child: ScrollConfiguration(behavior: _noScrollbarBehavior, child: child),
    );
  }
}

final class _NoScrollbarBehavior extends BistreScrollBehavior {
  const _NoScrollbarBehavior();

  @override
  Widget buildScrollbar(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) => child;
}

/// Smooth, zero-bounce [ScrollPhysics] shared across desktop and mobile scroll views
/// (`docs/UI_DESIGN.md` Section 6). Uses clamping boundary conditions (zero overshoot)
/// with calibrated low-friction ballistic deceleration.
class BistreSmoothScrollPhysics extends ClampingScrollPhysics {
  const BistreSmoothScrollPhysics({super.parent});

  static const double _smoothFriction = 0.012;

  @override
  BistreSmoothScrollPhysics applyTo(ScrollPhysics? ancestor) =>
      BistreSmoothScrollPhysics(parent: buildParent(ancestor));

  @override
  Simulation? createBallisticSimulation(
    ScrollMetrics position,
    double velocity,
  ) {
    final tolerance = toleranceFor(position);
    if (position.outOfRange || velocity.abs() < tolerance.velocity) {
      return super.createBallisticSimulation(position, velocity);
    }
    return ClampingScrollSimulation(
      position: position.pixels,
      velocity: velocity,
      friction: _smoothFriction,
      tolerance: tolerance,
    );
  }
}

/// Application-wide [ScrollBehavior] applying smooth zero-bounce [BistreSmoothScrollPhysics],
/// critically damped desktop wheel smoothing, and [BistreScrollbar] on desktop viewports.
class BistreScrollBehavior extends ScrollBehavior {
  const BistreScrollBehavior();

  static bool _isDesktop(TargetPlatform platform) => switch (platform) {
    TargetPlatform.linux ||
    TargetPlatform.macOS ||
    TargetPlatform.windows => true,
    TargetPlatform.android ||
    TargetPlatform.fuchsia ||
    TargetPlatform.iOS => false,
  };

  @override
  ScrollPhysics getScrollPhysics(BuildContext context) =>
      const BistreSmoothScrollPhysics();

  @override
  Widget buildOverscrollIndicator(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) {
    final controller = details.controller;
    if (controller == null) {
      return child;
    }
    return _BistreSmoothWheelScroll(
      controller: controller,
      direction: details.direction,
      child: child,
    );
  }

  @override
  Widget buildScrollbar(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) {
    if (axisDirectionToAxis(details.direction) == Axis.horizontal ||
        !_isDesktop(defaultTargetPlatform) ||
        BistreTheme.maybeOf(context) == null) {
      return child;
    }
    return BistreScrollbar(controller: details.controller, child: child);
  }
}

/// Smoothly interpolates discrete desktop mouse-wheel notches using a critically
/// damped VSYNC spring (`zero overshoot`, `0 ms` snap under reduced motion) while
/// passing fine trackpad deltas through 1:1.
class _BistreSmoothWheelScroll extends StatefulWidget {
  const _BistreSmoothWheelScroll({
    required this.controller,
    required this.direction,
    required this.child,
  });

  final ScrollController controller;
  final AxisDirection direction;
  final Widget child;

  @override
  State<_BistreSmoothWheelScroll> createState() =>
      _BistreSmoothWheelScrollState();
}

class _BistreSmoothWheelScrollState extends State<_BistreSmoothWheelScroll>
    with SingleTickerProviderStateMixin {
  static const double _discreteWheelThreshold = 20.0;
  static const double _wheelSpringStiffness = 260.0;
  static const Tolerance _wheelTolerance = Tolerance(
    distance: 0.5,
    velocity: 2.0,
  );

  AnimationController? _anim;
  bool _animating = false;
  double _targetOffset = 0.0;
  double? _lastAppliedPixels;
  int _runToken = 0;

  AnimationController _ensureAnim() =>
      _anim ??= AnimationController.unbounded(vsync: this)
        ..addListener(_onTick);

  ScrollPosition? get _position {
    if (!widget.controller.hasClients ||
        widget.controller.positions.length != 1) {
      return null;
    }
    final pos = widget.controller.position;
    return pos.hasContentDimensions ? pos : null;
  }

  double _deltaForEvent(PointerScrollEvent event) {
    final axis = axisDirectionToAxis(widget.direction);
    final raw = axis == Axis.vertical
        ? event.scrollDelta.dy
        : event.scrollDelta.dx;
    return axisDirectionIsReversed(widget.direction) ? -raw : raw;
  }

  bool _canHandle(PointerScrollEvent event) {
    final pos = _position;
    if (pos == null || !pos.physics.shouldAcceptUserOffset(pos)) return false;
    final delta = _deltaForEvent(event);
    if (delta == 0.0) return false;
    final base = _animating ? _targetOffset : pos.pixels;
    final target = (base + delta).clamp(
      pos.minScrollExtent,
      pos.maxScrollExtent,
    );
    return (target - pos.pixels).abs() > 0.01;
  }

  void _cancelSpring() {
    final anim = _anim;
    if (!_animating && !(anim?.isAnimating ?? false)) return;
    _runToken++;
    _animating = false;
    _lastAppliedPixels = null;
    anim?.stop();
  }

  bool _handleScroll(PointerScrollEvent event) {
    final pos = _position;
    if (pos == null || !_canHandle(event)) return false;
    final delta = _deltaForEvent(event);
    final reduce = BistreMotion.shouldReduceMotion(context);
    if (reduce || delta.abs() < _discreteWheelThreshold) {
      _cancelSpring();
      pos.pointerScroll(delta);
      return true;
    }
    final base = _animating ? _targetOffset : pos.pixels;
    final target = (base + delta).clamp(
      pos.minScrollExtent,
      pos.maxScrollExtent,
    );
    if ((target - pos.pixels).abs() < 0.5) return false;

    final anim = _ensureAnim();
    final currentVel = _animating ? anim.velocity : 0.0;
    _targetOffset = target;
    _animating = true;
    _lastAppliedPixels = pos.pixels;
    final token = ++_runToken;
    final sim = CriticallyDampedSpringSimulation(
      stiffness: _wheelSpringStiffness,
      start: pos.pixels,
      end: target,
      velocity: currentVel,
      tolerance: _wheelTolerance,
    );
    unawaited(
      anim.animateWith(sim).then((_) {
        if (!mounted || token != _runToken) return;
        _animating = false;
        final livePos = _position;
        if (livePos != null) {
          final clamped = _targetOffset.clamp(
            livePos.minScrollExtent,
            livePos.maxScrollExtent,
          );
          if ((livePos.pixels - clamped).abs() > 0.01) {
            livePos.jumpTo(clamped);
          }
        }
        _lastAppliedPixels = null;
      }),
    );
    return true;
  }

  void _onTick() {
    if (!_animating) return;
    final pos = _position;
    if (pos == null) {
      _cancelSpring();
      return;
    }
    if (_lastAppliedPixels != null &&
        (pos.pixels - _lastAppliedPixels!).abs() > 1.0) {
      _cancelSpring();
      return;
    }
    final anim = _anim;
    if (anim == null) return;
    final next = anim.value.clamp(pos.minScrollExtent, pos.maxScrollExtent);
    _lastAppliedPixels = next;
    pos.jumpTo(next);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_animating && BistreMotion.shouldReduceMotion(context)) {
      final pos = _position;
      final target = _targetOffset;
      _cancelSpring();
      if (pos != null) {
        pos.jumpTo(target.clamp(pos.minScrollExtent, pos.maxScrollExtent));
      }
    }
  }

  @override
  void didUpdateWidget(covariant _BistreSmoothWheelScroll oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller ||
        oldWidget.direction != widget.direction) {
      _cancelSpring();
    }
  }

  @override
  void dispose() {
    _runToken++;
    _anim
      ?..removeListener(_onTick)
      ..dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _SmoothWheelTarget(
    canHandle: _canHandle,
    onHandle: _handleScroll,
    onCancel: _cancelSpring,
    child: widget.child,
  );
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
    if (event is PointerDownEvent || event is PointerScrollInertiaCancelEvent) {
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
