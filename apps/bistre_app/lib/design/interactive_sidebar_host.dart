import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/physics.dart';
import 'package:flutter/widgets.dart';

import 'bistre_theme.dart';

/// Controller for [InteractiveSidebarHost], allowing the shell header, sidebar actions,
/// and Back navigation to open, close, or query the mobile push-slide sidebar cleanly.
class InteractiveSidebarController {
  _InteractiveSidebarHostState? _state;

  /// Leaf notifier indicating whether the mobile sidebar is open or opening (`progress > 0`).
  final ValueNotifier<bool> openNotifier = ValueNotifier<bool>(false);

  bool get isOpen => _state?.isOpen ?? false;
  bool get isOpenOrOpening => _state?.isOpenOrOpening ?? false;
  double get progress => _state?.progress ?? 0.0;

  void open() => _state?.open();
  void close() => _state?.close();
  void toggle() => _state?.toggle();
  void resetImmediate() => _state?.resetImmediate();

  void dispose() {
    _state = null;
    openNotifier.dispose();
  }
}

/// GPU-composited 1:1 finger-tracked mobile push-slide sidebar with live peek.
///
/// Dragging start-to-end across the chat canvas translates the chat pane 1:1 toward the end
/// edge while revealing the left sidebar with subtle parallax depth (`-22% -> 0%`) and a
/// proportional scrim over the peeked sliver. Releasing preserves drag velocity through a
/// critically-damped spring (or snaps immediately when Reduce motion is enabled).
class InteractiveSidebarHost extends StatefulWidget {
  const InteractiveSidebarHost({
    super.key,
    required this.controller,
    required this.sidebar,
    required this.child,
    this.gestureEnabled = true,
    this.reduceMotionOverride = false,
    this.onOpenChanged,
  });

  final InteractiveSidebarController controller;
  final Widget sidebar;
  final Widget child;
  final bool gestureEnabled;
  final bool reduceMotionOverride;
  final ValueChanged<bool>? onOpenChanged;

  /// Maximum mobile sidebar width in logical pixels.
  static const double maxDrawerWidth = 308.0;

  /// Fraction of viewport width used by the mobile sidebar on narrow phones.
  static const double drawerWidthFactor = 0.84;

  /// Directional fling velocity threshold in logical px/s to commit open or close.
  static const double flingVelocityPxPerSec = 320.0;

  /// Fractional open distance threshold when releasing without a strong fling.
  static const double settleOpenThreshold = 0.42;

  /// Critically-damped spring (`2 * sqrt(380) ~= 39.0`) for calm settle with zero bounce.
  static const SpringDescription settleSpring = SpringDescription(
    mass: 1.0,
    stiffness: 380.0,
    damping: 39.0,
  );

  @override
  State<InteractiveSidebarHost> createState() => _InteractiveSidebarHostState();
}

class _InteractiveSidebarHostState extends State<InteractiveSidebarHost>
    with SingleTickerProviderStateMixin {
  late final AnimationController _anim = AnimationController(
    vsync: this,
    value: 0.0,
    duration: BistreMotion.travelling,
  );

  bool _isFullyClosed = true;
  bool _openState = false;
  bool _dragging = false;
  bool _unfocusedForDrag = false;

  bool get isOpen => _anim.value >= 0.5;
  bool get isOpenOrOpening => _anim.value > 0.0;
  double get progress => _anim.value;

  @override
  void initState() {
    super.initState();
    widget.controller._state = this;
    _anim.addListener(_syncDiscreteState);
    if (widget.controller.openNotifier.value) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) widget.controller.openNotifier.value = _anim.value > 0.0;
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_anim.isAnimating &&
        BistreMotion.shouldReduceMotion(
          context,
          reduceMotionOverride: widget.reduceMotionOverride,
        )) {
      _anim.stop();
      _anim.value = _openState ? 1.0 : 0.0;
    }
  }

  @override
  void didUpdateWidget(covariant InteractiveSidebarHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      if (oldWidget.controller._state == this) {
        oldWidget.controller._state = null;
      }
      widget.controller._state = this;
      widget.controller.openNotifier.value = _openState;
    }
    if (oldWidget.reduceMotionOverride != widget.reduceMotionOverride &&
        _anim.isAnimating &&
        BistreMotion.shouldReduceMotion(
          context,
          reduceMotionOverride: widget.reduceMotionOverride,
        )) {
      _anim.stop();
      _anim.value = _openState ? 1.0 : 0.0;
    }
  }

  @override
  void dispose() {
    if (widget.controller._state == this) {
      widget.controller._state = null;
    }
    _anim.removeListener(_syncDiscreteState);
    _anim.dispose();
    super.dispose();
  }

  void _syncDiscreteState() {
    final closedNow = _anim.value <= 0.0;
    final openNow = _anim.value >= 0.5;
    if (widget.controller.openNotifier.value != !closedNow) {
      widget.controller.openNotifier.value = !closedNow;
    }
    if (closedNow != _isFullyClosed || openNow != _openState) {
      setState(() {
        _isFullyClosed = closedNow;
        _openState = openNow;
      });
      widget.onOpenChanged?.call(openNow);
    }
  }

  void open() {
    FocusManager.instance.primaryFocus?.unfocus();
    _settleTo(1.0);
  }

  void close() => _settleTo(0.0);

  void toggle() {
    if (_anim.value >= 0.5) {
      close();
    } else {
      open();
    }
  }

  void resetImmediate() {
    _dragging = false;
    if (_anim.value != 0.0 || _anim.isAnimating) {
      _anim.stop();
      _anim.value = 0.0;
    }
  }

  void _settleTo(double target, {double velocityPerUnit = 0.0}) {
    if (!mounted) return;
    if (BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    )) {
      _anim.stop();
      _anim.value = target;
      return;
    }
    final clampedVelocity = velocityPerUnit.clamp(-8.0, 8.0);
    final sim = SpringSimulation(
      BistreMotion.drawerSettleSpring,
      _anim.value,
      target,
      clampedVelocity,
      tolerance: BistreMotion.springTolerance,
    );
    unawaited(
      _anim.animateWith(sim).then((_) {
        // SpringSimulation stops within defaultTolerance (~1e-3) of target; snap to exact
        // 0.0/1.0 on uninterrupted completion so Offstage and openNotifier settle cleanly.
        if (!mounted || _dragging || _anim.isAnimating) return;
        if (_anim.value != target) {
          _anim.value = target;
        }
      }),
    );
  }

  static const double _openEdgeBezelPx = 36.0;
  bool _dragAllowed = false;

  void _onDragDown(DragDownDetails details, double hostWidth, bool rtl) {
    if (!widget.gestureEnabled) {
      _dragAllowed = false;
      return;
    }
    if (_anim.value > 0.0) {
      // Already open or partially open: allow closing swipe anywhere.
      _dragAllowed = true;
      return;
    }
    // Closed: require touch-down inside the start-edge bezel (checked before drag slop)
    // so horizontal scroll inside code blocks/tables is never stolen by the sidebar drawer.
    final fromStart = rtl
        ? hostWidth - details.localPosition.dx
        : details.localPosition.dx;
    _dragAllowed = fromStart <= _openEdgeBezelPx;
  }

  void _onDragStart(DragStartDetails details) {
    if (!widget.gestureEnabled) return;
    _dragging = false;
    _unfocusedForDrag = false;
  }

  void _onDragUpdate(DragUpdateDetails details, double drawerWidth, bool rtl) {
    if (!widget.gestureEnabled || !_dragAllowed || drawerWidth <= 0) return;
    final rawDelta = details.primaryDelta ?? 0.0;
    final signedDelta = rtl ? -rawDelta : rawDelta;
    if (!_dragging) {
      if (_anim.value <= 0.0 && signedDelta <= 0.0) return;
      _dragging = true;
      if (_anim.isAnimating) _anim.stop();
    }
    final next = (_anim.value + signedDelta / drawerWidth).clamp(0.0, 1.0);
    _anim.value = next;
    if (!_unfocusedForDrag && next > 0.08) {
      _unfocusedForDrag = true;
      FocusManager.instance.primaryFocus?.unfocus();
    }
  }

  void _onDragEnd(DragEndDetails details, double drawerWidth, bool rtl) {
    if (!_dragging) return;
    _dragging = false;
    final signedVx = (rtl ? -1.0 : 1.0) * details.velocity.pixelsPerSecond.dx;
    final bool shouldOpen;
    if (signedVx > InteractiveSidebarHost.flingVelocityPxPerSec) {
      shouldOpen = true;
    } else if (signedVx < -InteractiveSidebarHost.flingVelocityPxPerSec) {
      shouldOpen = false;
    } else {
      shouldOpen = _anim.value >= InteractiveSidebarHost.settleOpenThreshold;
    }
    if (shouldOpen) FocusManager.instance.primaryFocus?.unfocus();
    _settleTo(
      shouldOpen ? 1.0 : 0.0,
      velocityPerUnit: drawerWidth > 0 ? signedVx / drawerWidth : 0.0,
    );
  }

  void _onDragCancel() {
    if (!_dragging) return;
    _dragging = false;
    _settleTo(
      _anim.value >= InteractiveSidebarHost.settleOpenThreshold ? 1.0 : 0.0,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final rtl = Directionality.of(context) == TextDirection.rtl;
    final sidebarLayer = RepaintBoundary(child: widget.sidebar);
    final chatLayer = RepaintBoundary(child: widget.child);

    return LayoutBuilder(
      builder: (context, constraints) {
        final drawerWidth = math.min(
          InteractiveSidebarHost.maxDrawerWidth,
          constraints.maxWidth * InteractiveSidebarHost.drawerWidthFactor,
        );
        return GestureDetector(
          behavior: HitTestBehavior.translucent,
          onHorizontalDragDown: widget.gestureEnabled
              ? (d) => _onDragDown(d, constraints.maxWidth, rtl)
              : null,
          onHorizontalDragStart: widget.gestureEnabled ? _onDragStart : null,
          onHorizontalDragUpdate: widget.gestureEnabled
              ? (d) => _onDragUpdate(d, drawerWidth, rtl)
              : null,
          onHorizontalDragEnd: widget.gestureEnabled
              ? (d) => _onDragEnd(d, drawerWidth, rtl)
              : null,
          onHorizontalDragCancel: widget.gestureEnabled ? _onDragCancel : null,
          child: ClipRect(
            child: Stack(
              fit: StackFit.expand,
              children: [
                PositionedDirectional(
                  top: 0,
                  bottom: 0,
                  start: 0,
                  width: drawerWidth,
                  child: Offstage(
                    offstage: _isFullyClosed,
                    child: TickerMode(
                      enabled: !_isFullyClosed,
                      child: AnimatedBuilder(
                        animation: _anim,
                        child: sidebarLayer,
                        builder: (context, cachedSidebar) {
                          final sign = rtl ? -1.0 : 1.0;
                          final sidebarDx =
                              sign *
                              (-drawerWidth * 0.22 * (1.0 - _anim.value));
                          return Transform.translate(
                            offset: Offset(sidebarDx, 0),
                            child: cachedSidebar,
                          );
                        },
                      ),
                    ),
                  ),
                ),
                AnimatedBuilder(
                  animation: _anim,
                  child: ExcludeSemantics(
                    excluding: _openState,
                    child: ExcludeFocus(
                      excluding: _openState,
                      child: chatLayer,
                    ),
                  ),
                  builder: (context, cachedChat) {
                    final t = _anim.value;
                    final sign = rtl ? -1.0 : 1.0;
                    final chatDx = sign * (drawerWidth * t);
                    return Transform.translate(
                      offset: Offset(chatDx, 0),
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          cachedChat!,
                          if (t > 0.0)
                            PositionedDirectional(
                              top: 0,
                              bottom: 0,
                              start: 0,
                              width: 1,
                              child: ColoredBox(color: theme.borderHairline),
                            ),
                          if (t > 0.0)
                            GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTap: close,
                              child: ColoredBox(
                                color: theme.scrim.withValues(
                                  alpha: theme.scrim.a * t,
                                ),
                              ),
                            ),
                        ],
                      ),
                    );
                  },
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
