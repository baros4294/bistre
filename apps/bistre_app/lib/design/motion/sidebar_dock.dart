import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../theme/bistre_theme.dart';
import 'sidebar_dock_motion.dart';

export 'sidebar_dock_motion.dart'
    show SidebarDockMotion, SidebarDockSlideFollower;

/// Zero-reflow docked panel beside the main area (leading sidebar or trailing Studio/Inspector).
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
  }) : assert(sidebar != null || sidebarBuilder != null);

  final bool open, trailing, reduceMotionOverride;
  final Widget? sidebar;
  final WidgetBuilder? sidebarBuilder;
  final Widget child;
  final double minDockedContentWidth;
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
  final DockMetrics _metrics = DockMetrics();
  late final DockChannel _ownChannel = DockChannel(
    progress: _progress,
    phase: _phase,
    metrics: _metrics,
  );
  late bool _sidebarDismissed = !widget.open;
  bool _inFlight = false;
  bool _overlayMode = false;
  int _runToken = 0;
  final DrawerOverlayTrap _overlayTrap = DrawerOverlayTrap(
    'sidebar_dock_overlay',
  );

  void _onOverlayModeChanged(bool value) {
    if (!mounted || _overlayMode == value) return;
    setState(() => _overlayMode = value);
    _overlayTrap.sync(
      active: value && widget.open,
      onDismiss: widget.onDismissOverlay,
    );
  }

  void _setInFlight(bool value) {
    _inFlight = value;
    _ownChannel.inFlight = value;
    _phase.value++;
  }

  bool get _reduced => BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: widget.reduceMotionOverride,
  );

  void _setSettled(bool dismissed) {
    setState(() {
      _sidebarDismissed = dismissed;
      _setInFlight(false);
    });
  }

  void _finishMove(int token, double target) {
    if (!mounted || token != _runToken) return;
    _progress.value = target;
    final nextDismissed = !widget.open && target == 0.0;
    if (nextDismissed != _sidebarDismissed || _inFlight) {
      _setSettled(nextDismissed);
    } else {
      _setInFlight(false);
    }
  }

  void _moveDock() {
    final target = widget.open ? 1.0 : 0.0;
    final token = ++_runToken;
    if (_reduced) {
      _progress.value = target;
      _setSettled(!widget.open);
      return;
    }
    final start = _progress.value;
    final remaining = (target - start).abs();
    if (remaining == 0.0) {
      if (_inFlight || _sidebarDismissed != !widget.open) {
        _setSettled(!widget.open);
      }
      return;
    }
    final wasInFlight = _inFlight;
    _setInFlight(true);
    if (widget.open) _sidebarDismissed = false;
    if (!wasInFlight || widget.open) setState(() {});
    final hz = View.maybeOf(context)?.display.refreshRate ?? 60.0;
    final sim = ClampedCurveSimulation(
      begin: start,
      end: target,
      durationSec: (BistreMotion.panelSlide.inMicroseconds / 1e6) * remaining,
      curve: BistreMotion.panelSlideCurve,
      firstStepSec: 1.0 / hz.clamp(60.0, 240.0),
    );
    unawaited(
      _progress.animateWith(sim).then((_) => _finishMove(token, target)),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_progress.isAnimating && _reduced) _moveDock();
  }

  @override
  void didUpdateWidget(SidebarDock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.open != widget.open) {
      _overlayTrap.sync(
        active: _overlayMode && widget.open,
        onDismiss: widget.onDismissOverlay,
      );
    }
    if (oldWidget.open != widget.open ||
        (oldWidget.reduceMotionOverride != widget.reduceMotionOverride &&
            _progress.isAnimating &&
            _reduced)) {
      _moveDock();
    }
  }

  @override
  void dispose() {
    _runToken++;
    _overlayTrap.dispose();
    _progress.dispose();
    _phase.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final rtl = Directionality.of(context) == TextDirection.rtl;
    final fromRight = rtl != widget.trailing;
    _metrics.fromRight = fromRight;
    final parent = SidebarDockMotion.maybeOf(context);
    final leading = widget.trailing
        ? (parent?.leadingChannels ?? const <DockChannel>[])
        : <DockChannel>[...?parent?.leadingChannels, _ownChannel];
    final trailing = widget.trailing
        ? <DockChannel>[...?parent?.trailingChannels, _ownChannel]
        : (parent?.trailingChannels ?? const <DockChannel>[]);
    final overlayOpen = _overlayMode && widget.open;

    final sidebarBody = _overlayTrap.wrapPanel(
      active: overlayOpen,
      onDismiss: widget.onDismissOverlay,
      child: RepaintBoundary(
        child: widget.sidebar ?? widget.sidebarBuilder!(context),
      ),
    );
    final sidebarChild = _sidebarDismissed && widget.sidebarBuilder != null
        ? const SizedBox.shrink()
        : Offstage(
            offstage: _sidebarDismissed,
            child: TickerMode(
              enabled: !_sidebarDismissed,
              child: ExcludeFocus(
                excluding: !widget.open,
                child: ExcludeSemantics(
                  excluding: !widget.open,
                  child: sidebarBody,
                ),
              ),
            ),
          );
    final scrimChild = overlayOpen && widget.onDismissOverlay != null
        ? DrawerOverlayTrap.buildScrim(
            context,
            onDismiss: widget.onDismissOverlay,
          )
        : const SizedBox.shrink();

    return SidebarDockMotion(
      leadingChannels: leading,
      trailingChannels: trailing,
      child: _ZeroReflowDockWidget(
        config: DockRenderConfig(
          progress: _progress,
          open: widget.open,
          inFlight: _inFlight,
          fromRight: fromRight,
          minDockedContentWidth: widget.minDockedContentWidth,
          metrics: _metrics,
          onDismissOverlay: widget.onDismissOverlay,
          scrimColor: BistreTheme.of(context).scrim,
          onOverlayModeChanged: _onOverlayModeChanged,
        ),
        main: ExcludeSemantics(
          excluding: overlayOpen,
          child: ExcludeFocus(
            excluding: overlayOpen,
            child: RepaintBoundary(child: widget.child),
          ),
        ),
        sidebar: sidebarChild,
        scrim: scrimChild,
      ),
    );
  }
}

class _ZeroReflowDockWidget extends MultiChildRenderObjectWidget {
  _ZeroReflowDockWidget({
    required this.config,
    required Widget main,
    required Widget sidebar,
    required Widget scrim,
  }) : super(children: <Widget>[sidebar, main, scrim]);

  final DockRenderConfig config;

  @override
  _RenderZeroReflowDock createRenderObject(BuildContext context) =>
      _RenderZeroReflowDock(config);

  @override
  void updateRenderObject(BuildContext context, _RenderZeroReflowDock ro) =>
      ro.updateConfig(config);
}

class _RenderZeroReflowDock extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, DockParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, DockParentData> {
  _RenderZeroReflowDock(this._cfg);

  DockRenderConfig _cfg;

  void updateConfig(DockRenderConfig next) {
    final prev = _cfg;
    if (!identical(prev.progress, next.progress)) {
      if (attached) prev.progress.removeListener(_onTick);
      if (attached) next.progress.addListener(_onTick);
      markNeedsPaint();
    }
    final layoutDirty =
        prev.open != next.open ||
        prev.inFlight != next.inFlight ||
        prev.fromRight != next.fromRight ||
        prev.minDockedContentWidth != next.minDockedContentWidth;
    final paintDirty = prev.scrimColor != next.scrimColor;
    _cfg = next;
    if (paintDirty) markNeedsPaint();
    if (layoutDirty) markNeedsLayout();
  }

  double _sidebarWidth = 0.0;
  bool _overlayMode = false;
  final LayerHandle<ClipRectLayer> _clip = LayerHandle<ClipRectLayer>();
  final LayerHandle<TransformLayer> _sbTx = LayerHandle<TransformLayer>();

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! DockParentData)
      child.parentData = DockParentData();
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _cfg.progress.addListener(_onTick);
  }

  @override
  void detach() {
    _cfg.progress.removeListener(_onTick);
    super.detach();
  }

  @override
  void dispose() {
    _clip.layer = null;
    _sbTx.layer = null;
    super.dispose();
  }

  @override
  bool get isRepaintBoundary => true;

  @override
  bool get alwaysNeedsCompositing => _cfg.inFlight || _cfg.progress.value > 0.0;

  void _onTick() => markNeedsPaint();

  RenderBox? get _sidebar => firstChild;
  RenderBox? get _main => firstChild != null ? childAfter(firstChild!) : null;
  RenderBox? get _scrim => _main != null ? childAfter(_main!) : null;
  bool get _settled => !_cfg.inFlight && _cfg.open && !_overlayMode;

  void _syncOverlayMode(double effW) {
    final prevOverlay = _overlayMode;
    _overlayMode =
        _cfg.minDockedContentWidth > 0 &&
        effW > 0.0 &&
        (size.width - effW) < _cfg.minDockedContentWidth;
    if (_overlayMode != prevOverlay && _cfg.onOverlayModeChanged != null) {
      final next = _overlayMode;
      final cb = _cfg.onOverlayModeChanged!;
      WidgetsBinding.instance.addPostFrameCallback((_) => cb(next));
    }
    if (_sidebarWidth > 0.0) _cfg.metrics.sidebarWidth = _sidebarWidth;
    _cfg.metrics
      ..overlayMode = _overlayMode
      ..fromRight = _cfg.fromRight;
  }

  void _layoutScrimAndOffsets(RenderBox main, RenderBox sidebar) {
    final scrim = _scrim;
    if (scrim != null) {
      final show = _overlayMode && _cfg.open;
      scrim.layout(
        BoxConstraints.tightFor(
          width: show ? math.max(0.0, size.width - _sidebarWidth) : 0.0,
          height: show ? size.height : 0.0,
        ),
      );
      (scrim.parentData! as DockParentData).offset = _cfg.fromRight
          ? Offset.zero
          : Offset(_sidebarWidth, 0);
    }
    final md = main.parentData! as DockParentData;
    final sd = sidebar.parentData! as DockParentData;
    md.offset = _settled && !_cfg.fromRight
        ? Offset(_sidebarWidth, 0)
        : Offset.zero;
    sd.offset = _settled && _cfg.fromRight
        ? Offset(size.width - _sidebarWidth, 0)
        : Offset.zero;
  }

  @override
  void performLayout() {
    size = constraints.biggest;
    final main = _main;
    final sidebar = _sidebar;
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
    _syncOverlayMode(
      _sidebarWidth > 0.0 ? _sidebarWidth : _cfg.metrics.sidebarWidth,
    );
    main.layout(
      BoxConstraints.tightFor(
        width: _settled
            ? math.max(0.0, size.width - _sidebarWidth)
            : size.width,
        height: size.height,
      ),
      parentUsesSize: true,
    );
    _layoutScrimAndOffsets(main, sidebar);
  }

  double _sbDx() {
    final shown = _sidebarWidth * _cfg.progress.value.clamp(0.0, 1.0);
    return _cfg.fromRight ? (size.width - shown) : (shown - _sidebarWidth);
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final main = _main;
    final sidebar = _sidebar;
    if (main == null || sidebar == null) return;
    final md = main.parentData! as DockParentData;
    final t = _cfg.progress.value.clamp(0.0, 1.0);
    _clip.layer = context.pushClipRect(
      needsCompositing,
      offset,
      Offset.zero & size,
      (inner, off) {
        inner.paintChild(main, off + md.offset);
        if (_overlayMode && t > 0.0) {
          inner.canvas.drawRect(
            off & size,
            Paint()
              ..color = _cfg.scrimColor.withValues(
                alpha: _cfg.scrimColor.a * 0.45 * t,
              ),
          );
          final scrim = _scrim;
          if (scrim != null && _cfg.open) {
            inner.paintChild(
              scrim,
              off + (scrim.parentData! as DockParentData).offset,
            );
          }
        }
        if (t <= 0.0 && !_cfg.open) {
          _sbTx.layer = null;
          return;
        }
        if (_settled) {
          _sbTx.layer = null;
          inner.paintChild(
            sidebar,
            off + (sidebar.parentData! as DockParentData).offset,
          );
        } else {
          _sbTx.layer = inner.pushTransform(
            needsCompositing,
            off,
            Matrix4.translationValues(_sbDx(), 0, 0),
            (tx, txOff) => tx.paintChild(sidebar, txOff),
            oldLayer: _sbTx.layer,
          );
        }
      },
      oldLayer: _clip.layer,
    );
  }

  @override
  void applyPaintTransform(RenderBox child, Matrix4 transform) {
    if (identical(child, _sidebar)) {
      final dx = _settled
          ? (child.parentData! as DockParentData).offset.dx
          : _sbDx();
      if (dx != 0.0) transform.translateByDouble(dx, 0.0, 0.0, 1.0);
      return;
    }
    super.applyPaintTransform(child, transform);
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    final main = _main;
    final sidebar = _sidebar;
    if (main == null || sidebar == null) return false;
    if (_cfg.progress.value > 0.0 || _cfg.open) {
      final dx = _settled
          ? (sidebar.parentData! as DockParentData).offset.dx
          : _sbDx();
      if (result.addWithPaintOffset(
        offset: Offset(dx, 0),
        position: position,
        hitTest: (r, p) => sidebar.hitTest(r, position: p),
      )) {
        return true;
      }
      if (_overlayMode && _cfg.open) return true;
    }
    return result.addWithPaintOffset(
      offset: (main.parentData! as DockParentData).offset,
      position: position,
      hitTest: (r, p) => main.hitTest(r, position: p),
    );
  }

  @override
  void handleEvent(PointerEvent event, BoxHitTestEntry entry) {
    if (_overlayMode && _cfg.open && event is PointerUpEvent) {
      _cfg.onDismissOverlay?.call();
    }
  }
}
