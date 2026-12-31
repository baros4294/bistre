import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../overlays/popover_placement.dart';
import '../theme/bistre_theme.dart';
import '../theme/lazy_font_gate.dart' show CodeHighlightGate;
import 'drawer_motion_core.dart';

export 'drawer_motion_core.dart'
    show
        InteractiveDrawerPhase,
        SidebarDockMode,
        SidebarDockPhase,
        resolveSidebarDockMode;

part 'interactive_sidebar_host.dart';

/// Adaptive desktop docked / narrow overlay sidebar host with spring physics.
class SidebarDock extends StatefulWidget {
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
    this.prewarmWhenClosed = false,
  }) : assert(sidebar != null || sidebarBuilder != null);

  final bool open, trailing, reduceMotionOverride, prewarmWhenClosed;
  final Widget child;
  final Widget? sidebar;
  final WidgetBuilder? sidebarBuilder;
  final double minDockedContentWidth;
  final VoidCallback? onDismissOverlay;

  @override
  State<SidebarDock> createState() => _SidebarDockState();
}

class _SidebarDockState extends State<SidebarDock>
    with SingleTickerProviderStateMixin {
  final _childKey = GlobalKey(debugLabel: 'sidebar_dock_child');
  final _panelKey = GlobalKey(debugLabel: 'sidebar_dock_panel');
  final _overlayTrap = DrawerFocusTrap('sidebar_dock_overlay');
  late final _spring = DrawerSpringDriver(
    vsync: this,
    initialValue: widget.open ? 1.0 : 0.0,
  );
  Animation<Offset> _slide(double dx) => Tween<Offset>(
    begin: Offset(dx, 0),
    end: Offset.zero,
  ).animate(_spring.unit);
  late final _slideRight = _slide(1), _slideLeft = _slide(-1);
  late SidebarDockPhase _phase = widget.open
      ? SidebarDockPhase.open
      : SidebarDockPhase.closed;
  late bool _panelMounted = widget.open;
  bool _waitingPrewarmGate = false;
  bool _prewarmFrameScheduled = false;
  SidebarDockMode _mode = SidebarDockMode.docked;
  bool _modeSyncScheduled = false;
  double? _lastWidth;
  double? _lastPanelW;
  bool get _reduce => _reduceDrawerMotion(context, widget.reduceMotionOverride);
  bool get _visible => _phase != SidebarDockPhase.closed;
  bool get _closing => _phase == SidebarDockPhase.closing;
  bool get _overlayActive => _mode == SidebarDockMode.overlay && _visible;
  void _syncMode(SidebarDockMode next) {
    final prev = _overlayActive;
    _mode = next;
    if (prev != _overlayActive)
      _overlayTrap.sync(
        active: _overlayActive,
        onDismiss: widget.onDismissOverlay,
      );
  }

  SidebarDockMode _resolveMode(double width) => resolveSidebarDockMode(
    viewportWidth: width,
    panelWidth: _lastPanelW ?? BistreSpacing.sidebarDefaultWidthFor(width),
    minDockedContentWidth: widget.minDockedContentWidth,
    visible: _visible,
  );

  void _onModeResolved(SidebarDockMode resolved, double w, double? panelW) {
    _lastWidth = w;
    if (panelW != null) _lastPanelW = panelW;
    if (resolved == _mode || _modeSyncScheduled) return;
    _modeSyncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _modeSyncScheduled = false;
      if (!mounted || _lastWidth == null) return;
      final next = _resolveMode(_lastWidth!);
      if (next != _mode) setState(() => _syncMode(next));
    });
  }

  void _snapIfReduced() {
    if (_spring.snapIfReduced(_reduce, widget.open ? 1.0 : 0.0)) {
      _phase = widget.open ? SidebarDockPhase.open : SidebarDockPhase.closed;
    }
  }

  @override
  void initState() {
    super.initState();
    _schedulePrewarmIfNeeded();
  }

  void _schedulePrewarmIfNeeded() {
    if (_panelMounted || !widget.prewarmWhenClosed) return;
    if (!CodeHighlightGate.isReady) {
      if (_waitingPrewarmGate) return;
      _waitingPrewarmGate = true;
      CodeHighlightGate.ready.addListener(_onPrewarmGateReady);
      return;
    }
    _schedulePrewarmFrame();
  }

  void _detachPrewarmGate() {
    if (!_waitingPrewarmGate) return;
    _waitingPrewarmGate = false;
    CodeHighlightGate.ready.removeListener(_onPrewarmGateReady);
  }

  void _onPrewarmGateReady() {
    if (!CodeHighlightGate.isReady) return;
    _detachPrewarmGate();
    _schedulePrewarmFrame();
  }

  void _schedulePrewarmFrame() {
    if (_panelMounted || _prewarmFrameScheduled) return;
    _prewarmFrameScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _prewarmFrameScheduled = false;
      if (!mounted ||
          _panelMounted ||
          !widget.prewarmWhenClosed ||
          !CodeHighlightGate.isReady) {
        return;
      }
      setState(() => _panelMounted = true);
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _snapIfReduced();
  }

  @override
  void didUpdateWidget(covariant SidebarDock old) {
    super.didUpdateWidget(old);
    if (old.reduceMotionOverride != widget.reduceMotionOverride)
      _snapIfReduced();
    if (!old.prewarmWhenClosed && widget.prewarmWhenClosed) {
      _schedulePrewarmIfNeeded();
    } else if (old.prewarmWhenClosed && !widget.prewarmWhenClosed) {
      _detachPrewarmGate();
    }
    final v = _spring.controller.velocity;
    if (!old.open && widget.open) {
      _panelMounted = true;
      _detachPrewarmGate();
      final wasClosing = _closing;
      _phase = _reduce ? SidebarDockPhase.open : SidebarDockPhase.opening;
      _spring.animateTo(
        1.0,
        reduceMotion: _reduce,
        from: wasClosing ? _spring.value : 0.0,
        velocity: wasClosing && v > 0.0 ? v : 0.0,
        onSettled: () {
          if (mounted && widget.open) _phase = SidebarDockPhase.open;
        },
      );
    } else if (old.open && !widget.open) {
      if (_reduce) {
        _phase = SidebarDockPhase.closed;
        _spring.snapTo(0.0);
      } else {
        _phase = SidebarDockPhase.closing;
        _spring.animateTo(
          0.0,
          reduceMotion: false,
          velocity: v < 0.0 ? v : 0.0,
          onSettled: () {
            if (mounted && !widget.open) {
              setState(() {
                _phase = SidebarDockPhase.closed;
                _syncMode(SidebarDockMode.docked);
              });
            }
          },
        );
      }
    }
    _syncMode(
      !_visible || _lastWidth == null
          ? SidebarDockMode.docked
          : _resolveMode(_lastWidth!),
    );
  }

  @override
  void dispose() {
    _detachPrewarmGate();
    _spring.dispose();
    _overlayTrap.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final initW =
        _lastWidth ??
        context.getInheritedWidgetOfExactType<MediaQuery>()?.data.size.width;
    if (initW != null) _syncMode(_resolveMode(initW));
    final theme = BistreTheme.of(context);
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    final panelOnRight = widget.trailing != isRtl;
    final edge = BorderSide(
      color: theme.reducedEffects ? theme.borderControl : theme.borderHairline,
    );
    final overlayInteractive = _overlayActive && widget.open;
    SidebarDockSlotWidget? panelSlot;
    if (_panelMounted) {
      final framed = RepaintBoundary(
        key: _panelKey,
        child: DecoratedBox(
          decoration: _overlayActive
              ? BoxDecoration(
                  border: BorderDirectional(
                    start: widget.trailing ? edge : BorderSide.none,
                    end: widget.trailing ? BorderSide.none : edge,
                  ),
                  boxShadow: theme.reducedEffects ? null : theme.floatingShadow,
                )
              : const BoxDecoration(),
          child: widget.sidebar ?? widget.sidebarBuilder!(context),
        ),
      );
      final slidePos = panelOnRight ? _slideRight : _slideLeft;
      final animated = _reduce
          ? framed
          : SlideTransition(position: slidePos, child: framed);
      panelSlot = SidebarDockSlotWidget(
        key: const ValueKey<SidebarDockSlot>(SidebarDockSlot.panel),
        slot: SidebarDockSlot.panel,
        child: Offstage(
          offstage: !_visible,
          child: TickerMode(
            enabled: _visible,
            child: excludeInertSubtree(
              excluding: !_visible,
              child: FocusTraversalGroup(
                child: _overlayTrap.wrapPanel(
                  active: overlayInteractive,
                  onDismiss: widget.onDismissOverlay,
                  child: animated,
                ),
              ),
            ),
          ),
        ),
      );
    }
    final contentSlot = SidebarDockSlotWidget(
      key: const ValueKey<SidebarDockSlot>(SidebarDockSlot.content),
      slot: SidebarDockSlot.content,
      child: FocusTraversalGroup(
        child: excludeInertSubtree(
          excluding: overlayInteractive,
          child: RepaintBoundary(key: _childKey, child: widget.child),
        ),
      ),
    );
    final dismiss = widget.onDismissOverlay;
    final scrimSlot = _overlayActive && dismiss != null
        ? SidebarDockSlotWidget(
            key: const ValueKey<SidebarDockSlot>(SidebarDockSlot.scrim),
            slot: SidebarDockSlot.scrim,
            child: buildDrawerScrim(
              context,
              scrimColor: theme.scrim,
              opacity: _spring.unit,
              reduced: _reduce,
              onDismiss: dismiss,
            ),
          )
        : null;

    return SidebarDockHost(
      config: (
        open: widget.open,
        closing: _closing,
        trailing: widget.trailing,
        isRtl: isRtl,
        minDockedContentWidth: widget.minDockedContentWidth,
      ),
      progress: _spring.unit,
      onModeResolved: _onModeResolved,
      children: [
        if (!widget.trailing && panelSlot != null) panelSlot,
        contentSlot,
        if (widget.trailing && panelSlot != null) panelSlot,
        ?scrimSlot,
      ],
    );
  }
}
