import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import 'bistre_theme.dart';

/// Shared open/close motion for docked panels (DESIGN §6): `travelling` (180 ms) with
/// `Curves.easeOutCubic`, reversing from wherever it is on a rapid toggle, instant under Reduce
/// motion (including a change mid-flight).
mixin _DockMotion<T extends StatefulWidget>
    on State<T>, SingleTickerProviderStateMixin<T> {
  bool get dockOpen;
  bool get dockReduceMotionOverride;

  late final AnimationController progress = AnimationController(
    vsync: this,
    value: dockOpen ? 1.0 : 0.0,
  );

  bool _sidebarDismissed = false;

  @override
  void initState() {
    super.initState();
    _sidebarDismissed = !dockOpen;
    progress.addStatusListener(_onProgressStatus);
  }

  void _onProgressStatus(AnimationStatus status) {
    final settled =
        status == AnimationStatus.dismissed ||
        status == AnimationStatus.completed;
    final nextDismissed = settled && !dockOpen && progress.value == 0.0;
    if (nextDismissed != _sidebarDismissed) {
      setState(() => _sidebarDismissed = nextDismissed);
    }
  }

  void moveDock() {
    final target = dockOpen ? 1.0 : 0.0;
    if (BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: dockReduceMotionOverride,
    )) {
      progress.value = target;
      final nextDismissed = !dockOpen;
      if (nextDismissed != _sidebarDismissed) {
        setState(() => _sidebarDismissed = nextDismissed);
      }
      return;
    }
    if (dockOpen && _sidebarDismissed) {
      setState(() => _sidebarDismissed = false);
    }
    final remaining = (target - progress.value).abs();
    if (remaining == 0) return;
    // A fresh `animateTo` starts at the current value, so a reversal never jumps.
    progress.animateTo(
      target,
      duration: BistreMotion.travelling * remaining,
      curve: Curves.easeOutCubic,
    );
  }

  void syncReduceMotionIfRunning() {
    if (!progress.isAnimating) return;
    if (BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: dockReduceMotionOverride,
    )) {
      moveDock();
    }
  }

  /// Hidden panels stay mounted (their state, scroll offsets, and caches survive) but are not
  /// painted, not ticking, not focusable, and not read by screen readers.
  Widget hiddenWhenClosed(Widget child) {
    return Offstage(
      offstage: _sidebarDismissed,
      child: TickerMode(
        enabled: !_sidebarDismissed,
        child: ExcludeFocus(
          excluding: !dockOpen,
          child: ExcludeSemantics(excluding: !dockOpen, child: child),
        ),
      ),
    );
  }

  @override
  void dispose() {
    progress.removeStatusListener(_onProgressStatus);
    progress.dispose();
    super.dispose();
  }
}

/// A docked panel beside the main area: the sidebar at the leading edge, or a trailing dock
/// (inspector, Studio) with [trailing]. Smoothly interpolates `mainWidth = size.width - shown`
/// so the opposite edge stays pinned and centered content glides monotonically with zero
/// backward jump. The panel keeps its own width and stays mounted while closed. RTL mirrors
/// both edges.
class SidebarDock extends StatefulWidget {
  const SidebarDock({
    super.key,
    required this.open,
    this.sidebar,
    this.sidebarBuilder,
    required this.child,
    this.trailing = false,
    this.reduceMotionOverride = false,
  }) : assert(
         sidebar != null || sidebarBuilder != null,
         'SidebarDock requires sidebar or sidebarBuilder',
       );

  final bool open;
  final Widget? sidebar;

  /// Lazy builder skipped completely while the dock is settled closed, avoiding widget
  /// rebuilds for hidden trailing panels (Studio, Inspector).
  final WidgetBuilder? sidebarBuilder;
  final Widget child;

  /// The panel sits at the trailing edge (the end in reading order).
  final bool trailing;
  final bool reduceMotionOverride;

  @override
  State<SidebarDock> createState() => _SidebarDockState();
}

class _SidebarDockState extends State<SidebarDock>
    with SingleTickerProviderStateMixin, _DockMotion {
  @override
  bool get dockOpen => widget.open;
  @override
  bool get dockReduceMotionOverride => widget.reduceMotionOverride;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    syncReduceMotionIfRunning();
  }

  @override
  void didUpdateWidget(SidebarDock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.open != widget.open) {
      moveDock();
    } else if (oldWidget.reduceMotionOverride != widget.reduceMotionOverride) {
      syncReduceMotionIfRunning();
    }
  }

  @override
  Widget build(BuildContext context) {
    final rtl = Directionality.of(context) == TextDirection.rtl;
    return ClipRect(
      child: CustomMultiChildLayout(
        delegate: _SidebarDockDelegate(
          progress: progress,
          fromRight: rtl != widget.trailing,
        ),
        children: [
          LayoutId(
            id: _DockSlot.sidebar,
            child: _sidebarDismissed && widget.sidebarBuilder != null
                ? const SizedBox.shrink()
                : hiddenWhenClosed(
                    RepaintBoundary(
                      child: widget.sidebar ?? widget.sidebarBuilder!(context),
                    ),
                  ),
          ),
          // Omit RepaintBoundary around the main slot: its width animates per frame, so a
          // boundary here would reallocate a full-viewport GPU surface every frame. Individual
          // fixed-width message cards and the fixed-width sidebar already carry boundaries.
          LayoutId(id: _DockSlot.main, child: widget.child),
        ],
      ),
    );
  }
}

enum _DockSlot { sidebar, main }

class _SidebarDockDelegate extends MultiChildLayoutDelegate {
  _SidebarDockDelegate({required this.progress, required this.fromRight})
    : super(relayout: progress);

  final Animation<double> progress;

  /// The panel enters from the right edge (a leading panel in RTL, a trailing one in LTR).
  final bool fromRight;

  @override
  void performLayout(Size size) {
    final sidebar = layoutChild(
      _DockSlot.sidebar,
      BoxConstraints(
        maxWidth: size.width,
        minHeight: size.height,
        maxHeight: size.height,
      ),
    );
    final width = sidebar.width;
    final shown = width * progress.value;
    final mainWidth = math.max(0.0, size.width - shown);
    layoutChild(
      _DockSlot.main,
      BoxConstraints.tightFor(width: mainWidth, height: size.height),
    );
    if (fromRight) {
      positionChild(_DockSlot.sidebar, Offset(size.width - shown, 0));
      positionChild(_DockSlot.main, Offset.zero);
    } else {
      positionChild(_DockSlot.sidebar, Offset(shown - width, 0));
      positionChild(_DockSlot.main, Offset(shown, 0));
    }
  }

  @override
  bool shouldRelayout(_SidebarDockDelegate oldDelegate) =>
      oldDelegate.fromRight != fromRight || oldDelegate.progress != progress;
}
