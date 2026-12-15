import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../theme/bistre_theme.dart';

/// Shared layout measurements read by [_DockChannel] and [_RenderSidebarSlideFollower] at
/// paint time without mutating widget state during `performLayout()`.
class _DockMetrics {
  double sidebarWidth = 0.0;
  bool overlayMode = false;
  bool fromRight = false;
}

/// Live animation channel for one [SidebarDock] instance.
///
/// Followers read [currentOffsetPx] during paint and `applyPaintTransform`, after
/// `_RenderZeroReflowDock.performLayout()` has already measured any newly un-offstaged or
/// lazily mounted sidebar, so Frame 1 of opening never overlaps or lags behind the panel.
class _DockChannel {
  _DockChannel({
    required this.progress,
    required this.phase,
    required this.metrics,
  });

  final Animation<double> progress;
  final ValueNotifier<int> phase;
  final _DockMetrics metrics;
  bool inFlight = false;

  double currentOffsetPx() {
    if (!inFlight || metrics.overlayMode || metrics.sidebarWidth <= 0.0) {
      return 0.0;
    }
    final shown = metrics.sidebarWidth * progress.value.clamp(0.0, 1.0);
    return metrics.fromRight ? -shown : shown;
  }
}

/// Curve-backed [Simulation] whose first tick clamps a heavy mount/rasterization stall
/// (`> 32 ms`) to one display frame step so opening a sidebar or Studio panel never skips
/// half of its 180 ms ease-out slide in a single jump.
class _ClampedCurveSimulation extends Simulation {
  _ClampedCurveSimulation({
    required this.begin,
    required this.end,
    required this.durationSec,
    required this.curve,
    required this.firstStepSec,
  });

  static const double _stallThresholdSec = 0.024;

  final double begin;
  final double end;
  final double durationSec;
  final Curve curve;
  final double firstStepSec;
  double? _timeOffset;

  double _adjust(double time) {
    if (time <= 0.0) return 0.0;
    final offset = _timeOffset;
    if (offset != null) return math.max(0.0, time - offset);
    if (time > _stallThresholdSec) {
      _timeOffset = time - firstStepSec;
      return firstStepSec;
    }
    _timeOffset = 0.0;
    return time;
  }

  @override
  double x(double time) {
    if (durationSec <= 0.0) return end;
    final t = (_adjust(time) / durationSec).clamp(0.0, 1.0);
    return begin + (end - begin) * curve.transform(t);
  }

  @override
  double dx(double time) {
    if (durationSec <= 0.0 || isDone(time)) return 0.0;
    final adj = _adjust(time);
    const eps = 1e-4;
    final t0 = (adj / durationSec).clamp(0.0, 1.0);
    final t1 = ((adj + eps) / durationSec).clamp(0.0, 1.0);
    return (end - begin) * (curve.transform(t1) - curve.transform(t0)) / eps;
  }

  @override
  bool isDone(double time) =>
      durationSec <= 0.0 || _adjust(time) >= durationSec;
}

double _dockFrameStepSec(BuildContext context) {
  final hz = View.maybeOf(context)?.display.refreshRate ?? 60.0;
  return 1.0 / hz.clamp(60.0, 240.0);
}

/// Broadcasts active GPU-composited slide channels for ancestor [SidebarDock]s while in flight
/// (`0 < progress < 1`) so header leading chrome and centered reading columns glide smoothly
/// via paint-time GPU `TransformLayer`s with zero per-frame widget rebuilds or layout passes.
class SidebarDockMotion extends InheritedWidget {
  const SidebarDockMotion._({
    required this.leadingChannels,
    required this.trailingChannels,
    required super.child,
  });

  final List<_DockChannel> leadingChannels;
  final List<_DockChannel> trailingChannels;

  static SidebarDockMotion? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<SidebarDockMotion>();

  @override
  bool updateShouldNotify(SidebarDockMotion oldWidget) =>
      !listEquals(oldWidget.leadingChannels, leadingChannels) ||
      !listEquals(oldWidget.trailingChannels, trailingChannels);
}

/// Translates [child] by a fraction of ancestor [SidebarDock]s' active slide offsets purely
/// on the GPU compositor at paint time (zero widget rebuilds or layout passes per frame).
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
    return _SidebarSlideFollowerRenderWidget(
      leadingChannels: leadingFactor == 0.0
          ? const <_DockChannel>[]
          : motion.leadingChannels,
      trailingChannels: trailingFactor == 0.0
          ? const <_DockChannel>[]
          : motion.trailingChannels,
      leadingFactor: leadingFactor,
      trailingFactor: trailingFactor,
      child: RepaintBoundary(child: child),
    );
  }
}

class _SidebarSlideFollowerRenderWidget extends SingleChildRenderObjectWidget {
  const _SidebarSlideFollowerRenderWidget({
    required this.leadingChannels,
    required this.trailingChannels,
    required this.leadingFactor,
    required this.trailingFactor,
    required super.child,
  });

  final List<_DockChannel> leadingChannels;
  final List<_DockChannel> trailingChannels;
  final double leadingFactor;
  final double trailingFactor;

  @override
  _RenderSidebarSlideFollower createRenderObject(BuildContext context) =>
      _RenderSidebarSlideFollower(
        leadingChannels: leadingChannels,
        trailingChannels: trailingChannels,
        leadingFactor: leadingFactor,
        trailingFactor: trailingFactor,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderSidebarSlideFollower renderObject,
  ) {
    renderObject.updateChannels(
      leadingChannels: leadingChannels,
      trailingChannels: trailingChannels,
      leadingFactor: leadingFactor,
      trailingFactor: trailingFactor,
    );
  }
}

class _RenderSidebarSlideFollower extends RenderProxyBox {
  _RenderSidebarSlideFollower({
    required List<_DockChannel> leadingChannels,
    required List<_DockChannel> trailingChannels,
    required double leadingFactor,
    required double trailingFactor,
  }) : _leadingChannels = leadingChannels,
       _trailingChannels = trailingChannels,
       _leadingFactor = leadingFactor,
       _trailingFactor = trailingFactor;

  List<_DockChannel> _leadingChannels;
  List<_DockChannel> _trailingChannels;
  double _leadingFactor;
  double _trailingFactor;
  final LayerHandle<TransformLayer> _transformHandle =
      LayerHandle<TransformLayer>();

  void _subscribeAll() {
    for (final c in _leadingChannels) {
      c.progress.addListener(_onTick);
      c.phase.addListener(_onPhase);
    }
    for (final c in _trailingChannels) {
      c.progress.addListener(_onTick);
      c.phase.addListener(_onPhase);
    }
  }

  void _unsubscribeAll() {
    for (final c in _leadingChannels) {
      c.progress.removeListener(_onTick);
      c.phase.removeListener(_onPhase);
    }
    for (final c in _trailingChannels) {
      c.progress.removeListener(_onTick);
      c.phase.removeListener(_onPhase);
    }
  }

  void updateChannels({
    required List<_DockChannel> leadingChannels,
    required List<_DockChannel> trailingChannels,
    required double leadingFactor,
    required double trailingFactor,
  }) {
    final sameLists =
        listEquals(_leadingChannels, leadingChannels) &&
        listEquals(_trailingChannels, trailingChannels);
    final sameFactors =
        _leadingFactor == leadingFactor && _trailingFactor == trailingFactor;
    if (sameLists && sameFactors) return;
    if (!sameLists && attached) _unsubscribeAll();
    _leadingChannels = leadingChannels;
    _trailingChannels = trailingChannels;
    _leadingFactor = leadingFactor;
    _trailingFactor = trailingFactor;
    if (!sameLists && attached) _subscribeAll();
    markNeedsCompositingBitsUpdate();
    markNeedsPaint();
  }

  void _onTick() {
    markNeedsPaint();
  }

  void _onPhase() {
    markNeedsCompositingBitsUpdate();
    markNeedsPaint();
  }

  bool get _hasInFlightChannel {
    for (final c in _leadingChannels) {
      if (c.inFlight) return true;
    }
    for (final c in _trailingChannels) {
      if (c.inFlight) return true;
    }
    return false;
  }

  double _currentDx() {
    var dx = 0.0;
    if (_leadingFactor != 0.0) {
      for (final c in _leadingChannels) {
        dx += c.currentOffsetPx() * _leadingFactor;
      }
    }
    if (_trailingFactor != 0.0) {
      for (final c in _trailingChannels) {
        dx += c.currentOffsetPx() * _trailingFactor;
      }
    }
    return dx;
  }

  @override
  bool get isRepaintBoundary => true;

  @override
  bool get alwaysNeedsCompositing => _hasInFlightChannel;

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _subscribeAll();
  }

  @override
  void detach() {
    _unsubscribeAll();
    super.detach();
  }

  @override
  void dispose() {
    _transformHandle.layer = null;
    super.dispose();
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final dx = _currentDx();
    if (dx == 0.0) {
      _transformHandle.layer = null;
      super.paint(context, offset);
      return;
    }
    _transformHandle.layer = context.pushTransform(
      needsCompositing,
      offset,
      Matrix4.translationValues(dx, 0.0, 0.0),
      super.paint,
      oldLayer: _transformHandle.layer,
    );
  }

  @override
  void applyPaintTransform(RenderBox child, Matrix4 transform) {
    final dx = _currentDx();
    if (dx != 0.0) {
      transform.translateByDouble(dx, 0.0, 0.0, 1.0);
    }
  }

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    return result.addWithPaintOffset(
      offset: Offset(_currentDx(), 0.0),
      position: position,
      hitTest: (BoxHitTestResult result, Offset transformed) =>
          super.hitTest(result, position: transformed),
    );
  }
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
  final ValueNotifier<int> _phase = ValueNotifier<int>(0);
  final _DockMetrics _metrics = _DockMetrics();
  late final _DockChannel _ownChannel = _DockChannel(
    progress: _progress,
    phase: _phase,
    metrics: _metrics,
  );
  bool _sidebarDismissed = false;
  bool _inFlight = false;
  int _runToken = 0;

  @override
  void initState() {
    super.initState();
    _sidebarDismissed = !widget.open;
  }

  void _setInFlight(bool value) {
    _inFlight = value;
    _ownChannel.inFlight = value;
    _phase.value++;
  }

  void _finishMove(int token, double target) {
    if (!mounted || token != _runToken) return;
    _progress.value = target;
    final nextDismissed = !widget.open && target == 0.0;
    if (nextDismissed != _sidebarDismissed || _inFlight) {
      setState(() {
        _sidebarDismissed = nextDismissed;
        _setInFlight(false);
      });
    } else {
      _setInFlight(false);
    }
  }

  void _moveDock() {
    final target = widget.open ? 1.0 : 0.0;
    final token = ++_runToken;
    if (BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    )) {
      _progress.value = target;
      final nextDismissed = !widget.open;
      setState(() {
        _sidebarDismissed = nextDismissed;
        _setInFlight(false);
      });
      return;
    }
    final start = _progress.value;
    final remaining = (target - start).abs();
    if (remaining == 0.0) {
      if (_inFlight || _sidebarDismissed != !widget.open) {
        setState(() {
          _sidebarDismissed = !widget.open;
          _setInFlight(false);
        });
      }
      return;
    }
    final wasInFlight = _inFlight;
    _setInFlight(true);
    if (widget.open) _sidebarDismissed = false;
    if (!wasInFlight || widget.open) {
      setState(() {});
    }
    final durationSec =
        (BistreMotion.panelSlide.inMicroseconds / 1e6) * remaining;
    final sim = _ClampedCurveSimulation(
      begin: start,
      end: target,
      durationSec: durationSec,
      curve: BistreMotion.panelSlideCurve,
      firstStepSec: _dockFrameStepSec(context),
    );
    unawaited(
      _progress.animateWith(sim).then((_) => _finishMove(token, target)),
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
    _runToken++;
    _progress.dispose();
    _phase.dispose();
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
    final leadingChannels = widget.trailing
        ? (parentMotion?.leadingChannels ?? const <_DockChannel>[])
        : <_DockChannel>[...?parentMotion?.leadingChannels, _ownChannel];
    final trailingChannels = widget.trailing
        ? <_DockChannel>[...?parentMotion?.trailingChannels, _ownChannel]
        : (parentMotion?.trailingChannels ?? const <_DockChannel>[]);

    final Widget sidebarChild =
        _sidebarDismissed && widget.sidebarBuilder != null
        ? const SizedBox.shrink()
        : _hiddenWhenClosed(
            RepaintBoundary(
              child: widget.sidebar ?? widget.sidebarBuilder!(context),
            ),
          );

    return SidebarDockMotion._(
      leadingChannels: leadingChannels,
      trailingChannels: trailingChannels,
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
  bool get isRepaintBoundary => true;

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
    final effectiveWidth = _sidebarWidth > 0.0
        ? _sidebarWidth
        : _metrics.sidebarWidth;
    _overlayMode =
        _minDockedContentWidth > 0 &&
        effectiveWidth > 0.0 &&
        (size.width - effectiveWidth) < _minDockedContentWidth;
    if (_sidebarWidth > 0.0) {
      _metrics.sidebarWidth = _sidebarWidth;
    }
    _metrics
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
  void applyPaintTransform(RenderBox child, Matrix4 transform) {
    if (identical(child, _sidebarChild)) {
      final settledOpenDocked = !_inFlight && _open && !_overlayMode;
      final dx = settledOpenDocked
          ? (child.parentData! as _DockParentData).offset.dx
          : _currentSidebarDx();
      if (dx != 0.0) transform.translateByDouble(dx, 0.0, 0.0, 1.0);
      return;
    }
    super.applyPaintTransform(child, transform);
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
