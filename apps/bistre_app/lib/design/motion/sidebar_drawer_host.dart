import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/physics.dart';
import 'package:flutter/widgets.dart';

import '../theme/bistre_theme.dart';
import 'sidebar_dock_motion.dart';

export 'sidebar_dock.dart'
    show SidebarDock, SidebarDockMotion, SidebarDockSlideFollower;

/// Controller for interactive mobile push-slide drawers (1:1 drag + fling settle).
class InteractiveSidebarController {
  _InteractiveSidebarHostState? _state;
  final ValueNotifier<bool> openNotifier = ValueNotifier<bool>(false);

  bool get isOpen => _state?.isOpen ?? false;
  bool get isOpenOrOpening => _state?.isOpenOrOpening ?? false;
  double get progress => _state?.progress ?? 0.0;

  void open() => _state?.openInteractive();
  void close() => _state?.closeInteractive();
  void toggle() => _state?.toggleInteractive();
  void resetImmediate() => _state?.resetImmediate();

  void dispose() {
    _state = null;
    openNotifier.dispose();
  }
}

/// Mobile interactive push-slide drawer with 1:1 edge-drag tracking and spring fling settle.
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

  static const double maxDrawerWidth = 308.0;
  static const double drawerWidthFactor = 0.84;
  static const double flingVelocityPxPerSec = 320.0;
  static const double settleOpenThreshold = 0.42;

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
  bool _dragAllowed = false;
  bool _unfocusedForDrag = false;
  final DrawerOverlayTrap _drawerTrap = DrawerOverlayTrap(
    'mobile_sidebar_drawer',
  );
  static const double _kBezelPx = 36.0;

  bool get isOpen => _anim.value >= 0.5;
  bool get isOpenOrOpening => _anim.value > 0.0;
  double get progress => _anim.value;

  @override
  void initState() {
    super.initState();
    widget.controller._state = this;
    _anim.addListener(_syncState);
    if (widget.controller.openNotifier.value) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) widget.controller.openNotifier.value = _anim.value > 0.0;
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _snapIfReduced();
  }

  @override
  void didUpdateWidget(covariant InteractiveSidebarHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      if (oldWidget.controller._state == this)
        oldWidget.controller._state = null;
      widget.controller._state = this;
      widget.controller.openNotifier.value = _openState;
    }
    if (oldWidget.reduceMotionOverride != widget.reduceMotionOverride) {
      _snapIfReduced();
    }
  }

  @override
  void dispose() {
    _drawerTrap.dispose();
    if (widget.controller._state == this) widget.controller._state = null;
    _anim.removeListener(_syncState);
    _anim.dispose();
    super.dispose();
  }

  bool get _reduced => BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: widget.reduceMotionOverride,
  );

  void _snapIfReduced() {
    if (!_anim.isAnimating || !_reduced) return;
    _anim
      ..stop()
      ..value = _openState ? 1.0 : 0.0;
  }

  void _syncState() {
    final closedNow = _anim.value <= 0.0;
    final openNow = _anim.value >= 0.5;
    if (widget.controller.openNotifier.value != !closedNow) {
      widget.controller.openNotifier.value = !closedNow;
    }
    if (closedNow != _isFullyClosed || openNow != _openState) {
      final prevOpen = _openState;
      setState(() {
        _isFullyClosed = closedNow;
        _openState = openNow;
      });
      if (openNow != prevOpen) {
        _drawerTrap.sync(active: openNow, onDismiss: closeInteractive);
      }
      widget.onOpenChanged?.call(openNow);
    }
  }

  void openInteractive() {
    _drawerTrap.captureReturnFocus();
    FocusManager.instance.primaryFocus?.unfocus();
    _settleSpring(1.0);
  }

  void closeInteractive() => _settleSpring(0.0);
  void toggleInteractive() =>
      _anim.value >= 0.5 ? closeInteractive() : openInteractive();

  void resetImmediate() {
    _dragging = false;
    if (_anim.value != 0.0 || _anim.isAnimating) {
      _anim
        ..stop()
        ..value = 0.0;
    }
  }

  void _settleSpring(double target, {double velocityPerUnit = 0.0}) {
    if (!mounted) return;
    if (_reduced) {
      _anim
        ..stop()
        ..value = target;
      return;
    }
    final sim = SpringSimulation(
      BistreMotion.drawerSettleSpring,
      _anim.value,
      target,
      velocityPerUnit.clamp(-8.0, 8.0),
      tolerance: BistreMotion.springTolerance,
    );
    unawaited(
      _anim.animateWith(sim).then((_) {
        if (mounted &&
            !_dragging &&
            !_anim.isAnimating &&
            _anim.value != target) {
          _anim.value = target;
        }
      }),
    );
  }

  void _onDragDown(DragDownDetails d, double hostW, bool rtl) {
    final fromStart = rtl ? hostW - d.localPosition.dx : d.localPosition.dx;
    _dragAllowed =
        widget.gestureEnabled && (_anim.value > 0.0 || fromStart <= _kBezelPx);
  }

  void _onDragUpdate(DragUpdateDetails d, double drawerW, bool rtl) {
    if (!widget.gestureEnabled || !_dragAllowed || drawerW <= 0) return;
    final signed = rtl ? -(d.primaryDelta ?? 0.0) : (d.primaryDelta ?? 0.0);
    if (!_dragging) {
      if (_anim.value <= 0.0 && signed <= 0.0) return;
      _dragging = true;
      if (_anim.isAnimating) _anim.stop();
    }
    final next = (_anim.value + signed / drawerW).clamp(0.0, 1.0);
    _anim.value = next;
    if (!_unfocusedForDrag && next > 0.08) {
      _unfocusedForDrag = true;
      _drawerTrap.captureReturnFocus();
      FocusManager.instance.primaryFocus?.unfocus();
    }
  }

  void _onDragEnd(DragEndDetails d, double drawerW, bool rtl) {
    if (!_dragging) return;
    _dragging = false;
    final vx = (rtl ? -1.0 : 1.0) * d.velocity.pixelsPerSecond.dx;
    final open = vx > InteractiveSidebarHost.flingVelocityPxPerSec
        ? true
        : vx < -InteractiveSidebarHost.flingVelocityPxPerSec
        ? false
        : _anim.value >= InteractiveSidebarHost.settleOpenThreshold;
    if (open) FocusManager.instance.primaryFocus?.unfocus();
    _settleSpring(
      open ? 1.0 : 0.0,
      velocityPerUnit: drawerW > 0 ? vx / drawerW : 0.0,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final rtl = Directionality.of(context) == TextDirection.rtl;
    final sidebarLayer = _drawerTrap.wrapPanel(
      active: _openState,
      onDismiss: closeInteractive,
      child: RepaintBoundary(child: widget.sidebar),
    );
    final chatLayer = RepaintBoundary(child: widget.child);
    return LayoutBuilder(
      builder: (context, constraints) {
        final drawerW = math.min(
          InteractiveSidebarHost.maxDrawerWidth,
          constraints.maxWidth * InteractiveSidebarHost.drawerWidthFactor,
        );
        final enabled = widget.gestureEnabled;
        return GestureDetector(
          behavior: HitTestBehavior.translucent,
          onHorizontalDragDown: enabled
              ? (d) => _onDragDown(d, constraints.maxWidth, rtl)
              : null,
          onHorizontalDragStart: enabled
              ? (_) => _dragging = _unfocusedForDrag = false
              : null,
          onHorizontalDragUpdate: enabled
              ? (d) => _onDragUpdate(d, drawerW, rtl)
              : null,
          onHorizontalDragEnd: enabled
              ? (d) => _onDragEnd(d, drawerW, rtl)
              : null,
          onHorizontalDragCancel: enabled
              ? () {
                  if (!_dragging) return;
                  _dragging = false;
                  _settleSpring(
                    _anim.value >= InteractiveSidebarHost.settleOpenThreshold
                        ? 1.0
                        : 0.0,
                  );
                }
              : null,
          child: ClipRect(
            child: Stack(
              fit: StackFit.expand,
              children: [
                PositionedDirectional(
                  top: 0,
                  bottom: 0,
                  start: 0,
                  width: drawerW,
                  child: Offstage(
                    offstage: _isFullyClosed,
                    child: TickerMode(
                      enabled: !_isFullyClosed,
                      child: ExcludeFocus(
                        excluding: _isFullyClosed,
                        child: ExcludeSemantics(
                          excluding: _isFullyClosed,
                          child: AnimatedBuilder(
                            animation: _anim,
                            child: sidebarLayer,
                            builder: (_, cached) => Transform.translate(
                              offset: Offset(
                                (rtl ? -1.0 : 1.0) *
                                    (-drawerW * 0.22 * (1.0 - _anim.value)),
                                0,
                              ),
                              child: cached,
                            ),
                          ),
                        ),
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
                  builder: (_, cachedChat) {
                    final t = _anim.value;
                    return Transform.translate(
                      offset: Offset((rtl ? -1.0 : 1.0) * drawerW * t, 0),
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
                            DrawerOverlayTrap.buildScrim(
                              context,
                              onDismiss: closeInteractive,
                              color: theme.scrim.withValues(
                                alpha: theme.scrim.a * t,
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
