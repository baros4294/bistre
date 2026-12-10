import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import 'bistre_theme.dart';

/// Broadcasts the active GPU-composited slide displacement for a [SidebarDock] while in flight
/// (`0 < progress < 1`) so header leading chrome and centered reading columns glide smoothly
/// via `Transform.translate` with zero per-frame layout passes.
class SidebarDockMotion extends InheritedWidget {
  const SidebarDockMotion({
    super.key,
    required this.leadingOffsetPx,
    required this.trailingOffsetPx,
    required super.child,
  });

  /// Horizontal displacement (signed px, positive = rightward) of the leading dock edge
  /// during an active slide; `0` when settled.
  final ValueNotifier<double> leadingOffsetPx;

  /// Horizontal displacement (signed px, negative = leftward in LTR) of a trailing dock
  /// during an active slide; `0` when settled.
  final ValueNotifier<double> trailingOffsetPx;

  static SidebarDockMotion? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<SidebarDockMotion>();

  @override
  bool updateShouldNotify(SidebarDockMotion oldWidget) =>
      oldWidget.leadingOffsetPx != leadingOffsetPx ||
      oldWidget.trailingOffsetPx != trailingOffsetPx;
}

/// Translates [child] by a fraction of the nearest ancestor [SidebarDock]'s active slide
/// offset purely on the GPU compositor (zero layout or widget rebuilds).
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
  Widget build(BuildContext context) {
    final motion = SidebarDockMotion.maybeOf(context);
    if (motion == null || (leadingFactor == 0.0 && trailingFactor == 0.0)) {
      return child;
    }
    if (trailingFactor == 0.0) {
      return AnimatedBuilder(
        animation: motion.leadingOffsetPx,
        child: child,
        builder: (_, cached) => Transform.translate(
          offset: Offset(motion.leadingOffsetPx.value * leadingFactor, 0),
          child: cached,
        ),
      );
    }
    if (leadingFactor == 0.0) {
      return AnimatedBuilder(
        animation: motion.trailingOffsetPx,
        child: child,
        builder: (_, cached) => Transform.translate(
          offset: Offset(motion.trailingOffsetPx.value * trailingFactor, 0),
          child: cached,
        ),
      );
    }
    return _DualDockSlideFollower(
      leading: motion.leadingOffsetPx,
      trailing: motion.trailingOffsetPx,
      leadingFactor: leadingFactor,
      trailingFactor: trailingFactor,
      child: child,
    );
  }
}

class _DualDockSlideFollower extends StatefulWidget {
  const _DualDockSlideFollower({
    required this.leading,
    required this.trailing,
    required this.leadingFactor,
    required this.trailingFactor,
    required this.child,
  });

  final ValueNotifier<double> leading;
  final ValueNotifier<double> trailing;
  final double leadingFactor;
  final double trailingFactor;
  final Widget child;

  @override
  State<_DualDockSlideFollower> createState() => _DualDockSlideFollowerState();
}

class _DualDockSlideFollowerState extends State<_DualDockSlideFollower> {
  late Listenable _merged = Listenable.merge(<Listenable>[
    widget.leading,
    widget.trailing,
  ]);

  @override
  void didUpdateWidget(covariant _DualDockSlideFollower oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.leading != widget.leading ||
        oldWidget.trailing != widget.trailing) {
      _merged = Listenable.merge(<Listenable>[widget.leading, widget.trailing]);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _merged,
      child: widget.child,
      builder: (_, cached) => Transform.translate(
        offset: Offset(
          widget.leading.value * widget.leadingFactor +
              widget.trailing.value * widget.trailingFactor,
          0,
        ),
        child: cached,
      ),
    );
  }
}

/// Shared layout measurements read by [_SidebarDockState] on animation ticks without mutating
/// widget state during `performLayout()`.
class _DockMetrics {
  double sidebarWidth = 0.0;
  bool overlayMode = false;
  bool fromRight = false;
}

/// Zero-reflow docked panel beside the main area (leading sidebar, or trailing Studio /
/// Inspector with [trailing]).
///
/// While open/close is in flight (`0 < progress < 1`), the main pane keeps its full width and
/// stays inside a `RepaintBoundary` (zero per-frame relayout or viewport texture reallocation).
/// Both the panel and any [SidebarDockSlideFollower] chrome glide purely via GPU transforms,
/// committing the settled docked constraints once when the animation completes. On narrower
/// desktop windows (`viewportWidth - panelWidth < minDockedContentWidth`), the panel slides as
/// a GPU-composited overlay sheet over the main area so message prose never reflows.
class SidebarDock extends StatefulWidget {
  const SidebarDock({
    super.key,
    required this.open,
    this.sidebar,
    this.sidebarBuilder,
    required this.child,
    this.trailing = false,
    this.reduceMotionOverride = false,
    this.minDockedContentWidth = 0,
    this.onDismissOverlay,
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

  /// Minimum main-pane width required to dock beside [child] when settled; below this width,
  /// the panel overlays [child] instead of squeezing it. `0` always docks when settled.
  final double minDockedContentWidth;

  /// Optional dismiss callback when the panel is open as an overlay sheet and the user taps
  /// outside it.
  final VoidCallback? onDismissOverlay;

  @override
  State<SidebarDock> createState() => _SidebarDockState();
}

class _SidebarDockState extends State<SidebarDock>
    with SingleTickerProviderStateMixin {
  late final AnimationController _progress = AnimationController(
    vsync: this,
    value: widget.open ? 1.0 : 0.0,
  );
  final ValueNotifier<double> _ownOffsetPx = ValueNotifier<double>(0.0);
  final ValueNotifier<double> _zeroOffsetPx = ValueNotifier<double>(0.0);
  final _DockMetrics _metrics = _DockMetrics();
  bool _sidebarDismissed = false;
  bool _inFlight = false;

  @override
  void initState() {
    super.initState();
    _sidebarDismissed = !widget.open;
    _progress.addListener(_onProgressTick);
    _progress.addStatusListener(_onProgressStatus);
  }

  void _syncFollowerOffset() {
    if (_metrics.overlayMode || !_inFlight) {
      if (_ownOffsetPx.value != 0.0) _ownOffsetPx.value = 0.0;
      return;
    }
    final shown = _metrics.sidebarWidth * _progress.value.clamp(0.0, 1.0);
    final signed = _metrics.fromRight ? -shown : shown;
    if (_ownOffsetPx.value != signed) {
      _ownOffsetPx.value = signed;
    }
  }

  void _onProgressTick() {
    _syncFollowerOffset();
  }

  void _onProgressStatus(AnimationStatus status) {
    final settled =
        status == AnimationStatus.dismissed ||
        status == AnimationStatus.completed;
    final nextDismissed = settled && !widget.open && _progress.value == 0.0;
    final nextInFlight = !settled;
    if (nextDismissed != _sidebarDismissed || nextInFlight != _inFlight) {
      setState(() {
        _sidebarDismissed = nextDismissed;
        _inFlight = nextInFlight;
      });
    }
    if (settled && _ownOffsetPx.value != 0.0) {
      _ownOffsetPx.value = 0.0;
    }
  }

  void _moveDock() {
    final target = widget.open ? 1.0 : 0.0;
    if (BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    )) {
      _progress.value = target;
      _inFlight = false;
      _ownOffsetPx.value = 0.0;
      final nextDismissed = !widget.open;
      if (nextDismissed != _sidebarDismissed) {
        setState(() => _sidebarDismissed = nextDismissed);
      } else {
        setState(() {});
      }
      return;
    }
    final remaining = (target - _progress.value).abs();
    if (remaining == 0) return;
    final wasInFlight = _inFlight;
    _inFlight = true;
    if (widget.open) _sidebarDismissed = false;
    // Set the initial displacement before starting so closing from settled-open keeps exact
    // pixel continuity on frame 0 without notifying inside performLayout.
    _syncFollowerOffset();
    if (!wasInFlight || widget.open) {
      setState(() {});
    }
    _progress.animateTo(
      target,
      duration: BistreMotion.travelling * remaining,
      curve: BistreMotion.easeOut,
    );
  }

  void _syncReduceMotionIfRunning() {
    if (!_progress.isAnimating) return;
    if (BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    )) {
      _moveDock();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncReduceMotionIfRunning();
  }

  @override
  void didUpdateWidget(SidebarDock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.open != widget.open) {
      _moveDock();
    } else if (oldWidget.reduceMotionOverride != widget.reduceMotionOverride) {
      _syncReduceMotionIfRunning();
    }
  }

  @override
  void dispose() {
    _progress.removeListener(_onProgressTick);
    _progress.removeStatusListener(_onProgressStatus);
    _progress.dispose();
    _ownOffsetPx.dispose();
    _zeroOffsetPx.dispose();
    super.dispose();
  }

  Widget _hiddenWhenClosed(Widget child) {
    return Offstage(
      offstage: _sidebarDismissed,
      child: TickerMode(
        enabled: !_sidebarDismissed,
        child: ExcludeFocus(
          excluding: !widget.open,
          child: ExcludeSemantics(excluding: !widget.open, child: child),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final rtl = Directionality.of(context) == TextDirection.rtl;
    final fromRight = rtl != widget.trailing;
    _metrics.fromRight = fromRight;
    final parentMotion = SidebarDockMotion.maybeOf(context);
    final leadingNotifier = widget.trailing
        ? (parentMotion?.leadingOffsetPx ?? _zeroOffsetPx)
        : _ownOffsetPx;
    final trailingNotifier = widget.trailing
        ? _ownOffsetPx
        : (parentMotion?.trailingOffsetPx ?? _zeroOffsetPx);

    final Widget sidebarChild =
        _sidebarDismissed && widget.sidebarBuilder != null
        ? const SizedBox.shrink()
        : _hiddenWhenClosed(
            RepaintBoundary(
              child: widget.sidebar ?? widget.sidebarBuilder!(context),
            ),
          );

    return SidebarDockMotion(
      leadingOffsetPx: leadingNotifier,
      trailingOffsetPx: trailingNotifier,
      child: _ZeroReflowDockRenderWidget(
        progress: _progress,
        open: widget.open,
        inFlight: _inFlight,
        fromRight: fromRight,
        minDockedContentWidth: widget.minDockedContentWidth,
        metrics: _metrics,
        onDismissOverlay: widget.onDismissOverlay,
        scrimColor: BistreTheme.of(context).scrim,
        main: RepaintBoundary(child: widget.child),
        sidebar: sidebarChild,
      ),
    );
  }
}

class _ZeroReflowDockRenderWidget extends MultiChildRenderObjectWidget {
  _ZeroReflowDockRenderWidget({
    required this.progress,
    required this.open,
    required this.inFlight,
    required this.fromRight,
    required this.minDockedContentWidth,
    required this.metrics,
    required this.onDismissOverlay,
    required this.scrimColor,
    required Widget main,
    required Widget sidebar,
  }) : super(children: <Widget>[sidebar, main]);

  final Animation<double> progress;
  final bool open;
  final bool inFlight;
  final bool fromRight;
  final double minDockedContentWidth;
  final _DockMetrics metrics;
  final VoidCallback? onDismissOverlay;
  final Color scrimColor;

  @override
  _RenderZeroReflowDock createRenderObject(BuildContext context) =>
      _RenderZeroReflowDock(
        progress: progress,
        open: open,
        inFlight: inFlight,
        fromRight: fromRight,
        minDockedContentWidth: minDockedContentWidth,
        metrics: metrics,
        onDismissOverlay: onDismissOverlay,
        scrimColor: scrimColor,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderZeroReflowDock renderObject,
  ) {
    renderObject
      ..progress = progress
      ..open = open
      ..inFlight = inFlight
      ..fromRight = fromRight
      ..minDockedContentWidth = minDockedContentWidth
      ..metrics = metrics
      ..onDismissOverlay = onDismissOverlay
      ..scrimColor = scrimColor;
  }
}

class _DockParentData extends ContainerBoxParentData<RenderBox> {}

/// Paints the sliding panel via a GPU `TransformLayer` with zero `markNeedsLayout` calls
/// during animation ticks. Main layout only switches once when settled open vs closed.
class _RenderZeroReflowDock extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _DockParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _DockParentData> {
  _RenderZeroReflowDock({
    required Animation<double> progress,
    required bool open,
    required bool inFlight,
    required bool fromRight,
    required double minDockedContentWidth,
    required _DockMetrics metrics,
    required VoidCallback? onDismissOverlay,
    required Color scrimColor,
  }) : _progress = progress,
       _open = open,
       _inFlight = inFlight,
       _fromRight = fromRight,
       _minDockedContentWidth = minDockedContentWidth,
       _metrics = metrics,
       _onDismissOverlay = onDismissOverlay,
       _scrimColor = scrimColor;

  Animation<double> _progress;
  set progress(Animation<double> value) {
    if (identical(_progress, value)) return;
    if (attached) _progress.removeListener(_onTick);
    _progress = value;
    if (attached) _progress.addListener(_onTick);
    markNeedsPaint();
  }

  bool _open;
  set open(bool value) {
    if (_open == value) return;
    _open = value;
    markNeedsLayout();
  }

  bool _inFlight;
  set inFlight(bool value) {
    if (_inFlight == value) return;
    _inFlight = value;
    markNeedsLayout();
  }

  bool _fromRight;
  set fromRight(bool value) {
    if (_fromRight == value) return;
    _fromRight = value;
    markNeedsLayout();
  }

  double _minDockedContentWidth;
  set minDockedContentWidth(double value) {
    if (_minDockedContentWidth == value) return;
    _minDockedContentWidth = value;
    markNeedsLayout();
  }

  _DockMetrics _metrics;
  set metrics(_DockMetrics value) {
    _metrics = value;
  }

  VoidCallback? _onDismissOverlay;
  set onDismissOverlay(VoidCallback? value) {
    _onDismissOverlay = value;
  }

  Color _scrimColor;
  set scrimColor(Color value) {
    if (_scrimColor == value) return;
    _scrimColor = value;
    markNeedsPaint();
  }

  double _sidebarWidth = 0.0;
  bool _overlayMode = false;
  final LayerHandle<ClipRectLayer> _clipHandle = LayerHandle<ClipRectLayer>();
  final LayerHandle<TransformLayer> _sidebarTransformHandle =
      LayerHandle<TransformLayer>();

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _DockParentData) {
      child.parentData = _DockParentData();
    }
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _progress.addListener(_onTick);
  }

  @override
  void detach() {
    _progress.removeListener(_onTick);
    super.detach();
  }

  @override
  void dispose() {
    _clipHandle.layer = null;
    _sidebarTransformHandle.layer = null;
    super.dispose();
  }

  @override
  bool get isRepaintBoundary => false;

  @override
  bool get alwaysNeedsCompositing => _inFlight || _progress.value > 0.0;

  void _onTick() {
    // Only repaint (GPU TransformLayer update): zero performLayout during animation.
    markNeedsPaint();
  }

  RenderBox? get _sidebarChild => firstChild;
  RenderBox? get _mainChild =>
      firstChild != null ? childAfter(firstChild!) : null;

  @override
  void performLayout() {
    size = constraints.biggest;
    final main = _mainChild;
    final sidebar = _sidebarChild;
    if (main == null || sidebar == null) return;

    sidebar.layout(
      BoxConstraints(
        maxWidth: size.width,
        minHeight: size.height,
        maxHeight: size.height,
      ),
      parentUsesSize: true,
    );
    _sidebarWidth = sidebar.size.width;
    _overlayMode =
        _minDockedContentWidth > 0 &&
        (size.width - _sidebarWidth) < _minDockedContentWidth;
    _metrics
      ..sidebarWidth = _sidebarWidth
      ..overlayMode = _overlayMode
      ..fromRight = _fromRight;

    final settledOpenDocked = !_inFlight && _open && !_overlayMode;
    final mainWidth = settledOpenDocked
        ? math.max(0.0, size.width - _sidebarWidth)
        : size.width;
    main.layout(
      BoxConstraints.tightFor(width: mainWidth, height: size.height),
      parentUsesSize: true,
    );

    final mainData = main.parentData! as _DockParentData;
    final sidebarData = sidebar.parentData! as _DockParentData;
    if (settledOpenDocked) {
      mainData.offset = _fromRight ? Offset.zero : Offset(_sidebarWidth, 0);
      sidebarData.offset = _fromRight
          ? Offset(size.width - _sidebarWidth, 0)
          : Offset.zero;
    } else {
      mainData.offset = Offset.zero;
      sidebarData.offset = Offset.zero;
    }
  }

  double _currentSidebarDx() {
    final t = _progress.value.clamp(0.0, 1.0);
    final shown = _sidebarWidth * t;
    return _fromRight ? (size.width - shown) : (shown - _sidebarWidth);
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final main = _mainChild;
    final sidebar = _sidebarChild;
    if (main == null || sidebar == null) return;

    final mainData = main.parentData! as _DockParentData;
    final t = _progress.value.clamp(0.0, 1.0);
    final settledOpenDocked = !_inFlight && _open && !_overlayMode;

    _clipHandle.layer = context.pushClipRect(
      needsCompositing,
      offset,
      Offset.zero & size,
      (innerContext, innerOffset) {
        innerContext.paintChild(main, innerOffset + mainData.offset);

        if (_overlayMode && t > 0.0) {
          innerContext.canvas.drawRect(
            innerOffset & size,
            Paint()
              ..color = _scrimColor.withValues(alpha: _scrimColor.a * 0.45 * t),
          );
        }

        if (t <= 0.0 && !_open) {
          _sidebarTransformHandle.layer = null;
          return;
        }

        if (settledOpenDocked) {
          _sidebarTransformHandle.layer = null;
          final sidebarData = sidebar.parentData! as _DockParentData;
          innerContext.paintChild(sidebar, innerOffset + sidebarData.offset);
        } else {
          final dx = _currentSidebarDx();
          _sidebarTransformHandle.layer = innerContext.pushTransform(
            needsCompositing,
            innerOffset,
            Matrix4.translationValues(dx, 0, 0),
            (txContext, txOffset) {
              txContext.paintChild(sidebar, txOffset);
            },
            oldLayer: _sidebarTransformHandle.layer,
          );
        }
      },
      oldLayer: _clipHandle.layer,
    );
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    final main = _mainChild;
    final sidebar = _sidebarChild;
    if (main == null || sidebar == null) return false;
    final t = _progress.value.clamp(0.0, 1.0);
    final settledOpenDocked = !_inFlight && _open && !_overlayMode;

    if (t > 0.0 || _open) {
      final sidebarDx = settledOpenDocked
          ? (sidebar.parentData! as _DockParentData).offset.dx
          : _currentSidebarDx();
      final hitSidebar = result.addWithPaintOffset(
        offset: Offset(sidebarDx, 0),
        position: position,
        hitTest: (BoxHitTestResult result, Offset transformed) =>
            sidebar.hitTest(result, position: transformed),
      );
      if (hitSidebar) return true;
      if (_overlayMode && _open) {
        return true;
      }
    }

    final mainData = main.parentData! as _DockParentData;
    return result.addWithPaintOffset(
      offset: mainData.offset,
      position: position,
      hitTest: (BoxHitTestResult result, Offset transformed) =>
          main.hitTest(result, position: transformed),
    );
  }

  @override
  void handleEvent(PointerEvent event, BoxHitTestEntry entry) {
    if (_overlayMode && _open && event is PointerUpEvent) {
      _onDismissOverlay?.call();
    }
  }
}
