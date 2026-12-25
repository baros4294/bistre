import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../overlays/popover_placement.dart';
import '../theme/bistre_theme.dart';

/// Standard Flutter desktop sidebar dock (zero custom spring physics or layout animations).
class SidebarDock extends StatelessWidget {
  const SidebarDock({
    super.key,
    required this.open,
    required this.child,
    this.sidebar,
    this.sidebarBuilder,
    this.trailing = false,
    this.minDockedContentWidth = 420.0,
    this.onDismissOverlay,
    this.reduceMotionOverride = false,
  }) : assert(sidebar != null || sidebarBuilder != null);

  final bool open;
  final Widget child;
  final Widget? sidebar;
  final WidgetBuilder? sidebarBuilder;
  final bool trailing;
  final double minDockedContentWidth;
  final VoidCallback? onDismissOverlay;
  final bool reduceMotionOverride;

  @override
  Widget build(BuildContext context) {
    if (!open) return child;
    final panel = sidebar ?? sidebarBuilder!(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final theme = BistreTheme.of(context);
        final shouldOverlay =
            constraints.maxWidth < minDockedContentWidth + 240.0;
        if (shouldOverlay) {
          return Stack(
            fit: StackFit.expand,
            children: [
              child,
              if (onDismissOverlay case final dismiss?)
                overlayDismissBackdrop(
                  context,
                  onDismiss: dismiss,
                  color: theme.scrim,
                ),
              PositionedDirectional(
                top: 0,
                bottom: 0,
                start: trailing ? null : 0,
                end: trailing ? 0 : null,
                child: panel,
              ),
            ],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: trailing
              ? [Expanded(child: child), panel]
              : [panel, Expanded(child: child)],
        );
      },
    );
  }
}

/// Lightweight pass-through wrapper preserved for shell layout callers.
class SidebarDockSlideFollower extends StatelessWidget {
  const SidebarDockSlideFollower({
    super.key,
    required this.child,
    this.leadingFactor = 0.0,
    this.trailingFactor = 0.0,
  });

  final Widget child;
  final double leadingFactor;
  final double trailingFactor;

  @override
  Widget build(BuildContext context) => child;
}

class _DrawerFocusTrap {
  _DrawerFocusTrap(this._debugLabel);
  final String _debugLabel;
  final FocusScopeNode _scope = FocusScopeNode();
  FocusNode? _returnFocus;

  void captureReturnFocus() {
    final current = FocusManager.instance.primaryFocus;
    if (current != null && current.canRequestFocus) _returnFocus = current;
  }

  void sync({required bool active, required VoidCallback onDismiss}) {
    if (active) {
      _scope.requestFocus();
    } else {
      final ret = _returnFocus;
      _returnFocus = null;
      if (ret != null && ret.canRequestFocus && ret.context != null) {
        ret.requestFocus();
      }
    }
  }

  Widget wrapPanel({
    required bool active,
    required VoidCallback onDismiss,
    required Widget child,
  }) => FocusScope(
    node: _scope,
    debugLabel: _debugLabel,
    canRequestFocus: active,
    skipTraversal: !active,
    child: child,
  );

  void dispose() {
    _returnFocus = null;
    _scope.dispose();
  }
}

/// Controller for interactive mobile push-slide drawers.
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

/// Mobile push-slide drawer using standard `AnimationController` curves (no spring physics).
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
  final Widget sidebar, child;
  final bool gestureEnabled, reduceMotionOverride;
  final ValueChanged<bool>? onOpenChanged;

  static const double maxDrawerWidth = 308.0, drawerWidthFactor = 0.84;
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

  bool _isFullyClosed = true, _openState = false, _dragging = false;
  bool _dragAllowed = false;
  final _DrawerFocusTrap _drawerTrap = _DrawerFocusTrap(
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
    _animateTo(1.0);
  }

  void closeInteractive() => _animateTo(0.0);
  void toggleInteractive() =>
      _anim.value >= 0.5 ? closeInteractive() : openInteractive();

  void resetImmediate() {
    _dragging = false;
    _anim
      ..stop()
      ..value = 0.0;
  }

  void _animateTo(double target) {
    if (!mounted) return;
    if (_reduced) {
      _anim
        ..stop()
        ..value = target;
      return;
    }
    unawaited(
      _anim.animateTo(
        target,
        duration: BistreMotion.travelling,
        curve: Curves.easeOutCubic,
      ),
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
              ? (d) {
                  final fromStart = rtl
                      ? constraints.maxWidth - d.localPosition.dx
                      : d.localPosition.dx;
                  _dragAllowed = _anim.value > 0.0 || fromStart <= _kBezelPx;
                }
              : null,
          onHorizontalDragUpdate: enabled
              ? (d) {
                  if (!_dragAllowed || drawerW <= 0) return;
                  final signed = rtl
                      ? -(d.primaryDelta ?? 0.0)
                      : (d.primaryDelta ?? 0.0);
                  if (!_dragging) {
                    if (_anim.value <= 0.0 && signed <= 0.0) return;
                    _dragging = true;
                    _anim.stop();
                  }
                  _anim.value = (_anim.value + signed / drawerW).clamp(
                    0.0,
                    1.0,
                  );
                }
              : null,
          onHorizontalDragEnd: enabled
              ? (d) {
                  if (!_dragging) return;
                  _dragging = false;
                  final vx = (rtl ? -1.0 : 1.0) * d.velocity.pixelsPerSecond.dx;
                  final open = vx > InteractiveSidebarHost.flingVelocityPxPerSec
                      ? true
                      : vx < -InteractiveSidebarHost.flingVelocityPxPerSec
                      ? false
                      : _anim.value >=
                            InteractiveSidebarHost.settleOpenThreshold;
                  _animateTo(open ? 1.0 : 0.0);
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
                      child: excludeInertSubtree(
                        excluding: _isFullyClosed,
                        child: sidebarLayer,
                      ),
                    ),
                  ),
                ),
                AnimatedBuilder(
                  animation: _anim,
                  child: excludeInertSubtree(
                    excluding: _openState,
                    child: chatLayer,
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
                            overlayDismissBackdrop(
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
