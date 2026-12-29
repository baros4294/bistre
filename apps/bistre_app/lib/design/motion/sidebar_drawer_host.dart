import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../overlays/popover_placement.dart';
import '../theme/bistre_theme.dart';
import 'disclosure_reveal.dart' show CriticallyDampedSpringSimulation;

/// Adaptive desktop docked / narrow overlay sidebar host driven by critically damped spring physics.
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
  State<SidebarDock> createState() => _SidebarDockState();
}

enum _SidebarDockSlot { content, scrim, panel }

class _SidebarDockParentData extends ContainerBoxParentData<RenderBox> {
  _SidebarDockSlot? slot;
}

class _SidebarDockSlotWidget extends ParentDataWidget<_SidebarDockParentData> {
  const _SidebarDockSlotWidget({required this.slot, required super.child});

  final _SidebarDockSlot slot;

  @override
  void applyParentData(RenderObject renderObject) {
    final data = renderObject.parentData! as _SidebarDockParentData;
    if (data.slot != slot) {
      data.slot = slot;
      renderObject.parent?.markNeedsLayout();
    }
  }

  @override
  Type get debugTypicalAncestorWidgetClass => _SidebarDockHost;
}

class _SidebarDockHost extends MultiChildRenderObjectWidget {
  const _SidebarDockHost({
    required this.open,
    required this.closing,
    required this.trailing,
    required this.isRtl,
    required this.minDockedContentWidth,
    required this.progress,
    required this.onLayoutMetrics,
    required super.children,
  });

  final bool open;
  final bool closing;
  final bool trailing;
  final bool isRtl;
  final double minDockedContentWidth;
  final Animation<double> progress;
  final void Function(double width, double panelWidth) onLayoutMetrics;

  @override
  _RenderSidebarDock createRenderObject(BuildContext context) =>
      _RenderSidebarDock(
        open: open,
        closing: closing,
        trailing: trailing,
        isRtl: isRtl,
        minDockedContentWidth: minDockedContentWidth,
        progress: progress,
        onLayoutMetrics: onLayoutMetrics,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderSidebarDock renderObject,
  ) {
    renderObject
      ..open = open
      ..closing = closing
      ..trailing = trailing
      ..isRtl = isRtl
      ..minDockedContentWidth = minDockedContentWidth
      ..progress = progress
      ..onLayoutMetrics = onLayoutMetrics;
  }
}

class _RenderSidebarDock extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _SidebarDockParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _SidebarDockParentData> {
  _RenderSidebarDock({
    required bool open,
    required bool closing,
    required bool trailing,
    required bool isRtl,
    required double minDockedContentWidth,
    required Animation<double> progress,
    required this.onLayoutMetrics,
  }) : _open = open,
       _closing = closing,
       _trailing = trailing,
       _isRtl = isRtl,
       _minDockedContentWidth = minDockedContentWidth,
       _progress = progress;

  bool _open;
  bool _closing;
  bool _trailing;
  bool _isRtl;
  double _minDockedContentWidth;
  Animation<double> _progress;
  void Function(double width, double panelWidth) onLayoutMetrics;
  bool _lastOverlay = false;

  void _onProgressChanged() {
    if (_lastOverlay) {
      markNeedsPaint();
      return;
    }
    markNeedsLayout();
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _progress.addListener(_onProgressChanged);
  }

  @override
  void detach() {
    _progress.removeListener(_onProgressChanged);
    super.detach();
  }

  set progress(Animation<double> value) {
    if (_progress == value) return;
    if (attached) _progress.removeListener(_onProgressChanged);
    _progress = value;
    if (attached) _progress.addListener(_onProgressChanged);
    markNeedsLayout();
  }

  set open(bool value) {
    if (_open == value) return;
    _open = value;
    markNeedsLayout();
  }

  set closing(bool value) {
    if (_closing == value) return;
    _closing = value;
    markNeedsLayout();
  }

  set trailing(bool value) {
    if (_trailing == value) return;
    _trailing = value;
    markNeedsLayout();
  }

  set isRtl(bool value) {
    if (_isRtl == value) return;
    _isRtl = value;
    markNeedsLayout();
  }

  set minDockedContentWidth(double value) {
    if (_minDockedContentWidth == value) return;
    _minDockedContentWidth = value;
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _SidebarDockParentData) {
      child.parentData = _SidebarDockParentData();
    }
  }

  RenderBox? _childFor(_SidebarDockSlot slot) {
    var child = firstChild;
    while (child != null) {
      final data = child.parentData! as _SidebarDockParentData;
      if (data.slot == slot) return child;
      child = data.nextSibling;
    }
    return null;
  }

  void _layoutBox(RenderBox? box, BoxConstraints c, Offset offset) {
    if (box == null) return;
    box.layout(c, parentUsesSize: true);
    (box.parentData! as _SidebarDockParentData).offset = offset;
  }

  @override
  void performLayout() {
    size = constraints.biggest;
    final content = _childFor(_SidebarDockSlot.content);
    final scrim = _childFor(_SidebarDockSlot.scrim);
    final panel = _childFor(_SidebarDockSlot.panel);
    final visible = _open || _closing;

    if (!visible || panel == null) {
      _lastOverlay = false;
      onLayoutMetrics(size.width, 240.0);
      _layoutBox(content, BoxConstraints.tight(size), Offset.zero);
      _layoutBox(scrim, BoxConstraints.tight(Size.zero), Offset.zero);
      return;
    }

    const kDockedPanelMaxWidth = 600.0;
    final panelMaxWidth = math.min(size.width, kDockedPanelMaxWidth);
    panel.layout(
      BoxConstraints(
        maxWidth: panelMaxWidth,
        minHeight: size.height,
        maxHeight: size.height,
      ),
      parentUsesSize: true,
    );
    final panelWidth = panel.size.width;
    final effectivePanelWidth = math.max(240.0, panelWidth);
    final narrowOverlay =
        size.width < _minDockedContentWidth + effectivePanelWidth;
    _lastOverlay = narrowOverlay;
    onLayoutMetrics(size.width, effectivePanelWidth);
    final panelOnRight = _trailing != _isRtl;
    final panelData = panel.parentData! as _SidebarDockParentData;
    panelData.offset = Offset(
      panelOnRight ? size.width - panelWidth : 0.0,
      0.0,
    );

    if (narrowOverlay) {
      _layoutBox(content, BoxConstraints.tight(size), Offset.zero);
      _layoutBox(scrim, BoxConstraints.tight(size), Offset.zero);
      return;
    }

    _layoutBox(scrim, BoxConstraints.tight(Size.zero), Offset.zero);
    final revealedWidth = (panelWidth * _progress.value.clamp(0.0, 1.0)).clamp(
      0.0,
      panelWidth,
    );
    final contentWidth = math.max(0.0, size.width - revealedWidth);
    _layoutBox(
      content,
      BoxConstraints.tight(Size(contentWidth, size.height)),
      Offset(panelOnRight ? 0.0 : revealedWidth, 0.0),
    );
  }

  final LayerHandle<ClipRectLayer> _contentClipLayer =
      LayerHandle<ClipRectLayer>();
  final LayerHandle<ClipRectLayer> _panelClipLayer =
      LayerHandle<ClipRectLayer>();

  @override
  void dispose() {
    _contentClipLayer.layer = null;
    _panelClipLayer.layer = null;
    super.dispose();
  }

  void _paintBox(PaintingContext context, Offset offset, RenderBox? box) {
    if (box == null) return;
    final data = box.parentData! as _SidebarDockParentData;
    context.paintChild(box, data.offset + offset);
  }

  void _paintPanel(PaintingContext context, Offset offset, RenderBox? panel) {
    if (panel == null) {
      _panelClipLayer.layer = null;
      return;
    }
    final data = panel.parentData! as _SidebarDockParentData;
    if (_progress.value < 1.0) {
      _panelClipLayer.layer = context.pushClipRect(
        needsCompositing,
        offset,
        Offset.zero & size,
        (ctx, off) => ctx.paintChild(panel, data.offset + off),
        oldLayer: _panelClipLayer.layer,
      );
      return;
    }
    _panelClipLayer.layer = null;
    context.paintChild(panel, data.offset + offset);
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    if (!_lastOverlay) {
      var child = firstChild;
      var clippedContent = false;
      var paintedPanel = false;
      while (child != null) {
        final data = child.parentData! as _SidebarDockParentData;
        if (data.slot == _SidebarDockSlot.content) {
          clippedContent = true;
          final box = child;
          _contentClipLayer.layer = context.pushClipRect(
            needsCompositing,
            data.offset + offset,
            Offset.zero & box.size,
            (ctx, off) => ctx.paintChild(box, off),
            oldLayer: _contentClipLayer.layer,
          );
        } else if (data.slot == _SidebarDockSlot.panel) {
          paintedPanel = true;
          _paintPanel(context, offset, child);
        } else {
          context.paintChild(child, data.offset + offset);
        }
        child = data.nextSibling;
      }
      if (!clippedContent) _contentClipLayer.layer = null;
      if (!paintedPanel) _panelClipLayer.layer = null;
      return;
    }
    _contentClipLayer.layer = null;
    _paintBox(context, offset, _childFor(_SidebarDockSlot.content));
    _paintBox(context, offset, _childFor(_SidebarDockSlot.scrim));
    _paintPanel(context, offset, _childFor(_SidebarDockSlot.panel));
  }

  bool _hitTestBox(BoxHitTestResult result, Offset position, RenderBox? box) {
    if (box == null) return false;
    final data = box.parentData! as _SidebarDockParentData;
    return result.addWithPaintOffset(
      offset: data.offset,
      position: position,
      hitTest: (res, transformed) => box.hitTest(res, position: transformed),
    );
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    if (!_open) {
      return _hitTestBox(result, position, _childFor(_SidebarDockSlot.content));
    }
    if (!_lastOverlay) {
      return _hitTestBox(result, position, _childFor(_SidebarDockSlot.panel)) ||
          _hitTestBox(result, position, _childFor(_SidebarDockSlot.content));
    }
    return _hitTestBox(result, position, _childFor(_SidebarDockSlot.panel)) ||
        _hitTestBox(result, position, _childFor(_SidebarDockSlot.scrim)) ||
        _hitTestBox(result, position, _childFor(_SidebarDockSlot.content));
  }
}

class _ClampedUnitAnimation extends Animation<double>
    with AnimationWithParentMixin<double> {
  _ClampedUnitAnimation(this.parent);

  @override
  final Animation<double> parent;

  @override
  double get value => parent.value.clamp(0.0, 1.0);
}

class _SidebarDockState extends State<SidebarDock>
    with SingleTickerProviderStateMixin {
  final GlobalKey _childBoundaryKey = GlobalKey(
    debugLabel: 'sidebar_dock_child',
  );
  final GlobalKey _panelBoundaryKey = GlobalKey(
    debugLabel: 'sidebar_dock_panel',
  );
  final _DrawerFocusTrap _overlayTrap = _DrawerFocusTrap(
    'sidebar_dock_overlay',
  );
  late final AnimationController _slideAnim = AnimationController.unbounded(
    vsync: this,
    value: widget.open ? 1.0 : 0.0,
  );
  late final Animation<double> _unitSlide = _ClampedUnitAnimation(_slideAnim);
  late final Animation<Offset> _slideFromRight = Tween<Offset>(
    begin: const Offset(1.0, 0.0),
    end: Offset.zero,
  ).animate(_unitSlide);
  late final Animation<Offset> _slideFromLeft = Tween<Offset>(
    begin: const Offset(-1.0, 0.0),
    end: Offset.zero,
  ).animate(_unitSlide);
  bool _overlayActive = false;
  bool _overlaySyncScheduled = false;
  bool _closing = false;
  int _animGeneration = 0;
  double? _lastLayoutWidth;
  double _lastPanelWidth = 240.0;

  bool get _reduceMotion => BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: widget.reduceMotionOverride,
  );

  bool get _panelVisible => widget.open || _closing;

  void _driveOpenSlide({double? from}) {
    final gen = ++_animGeneration;
    _closing = false;
    if (_reduceMotion) {
      _slideAnim
        ..stop()
        ..value = 1.0;
      return;
    }
    final start = (from ?? 0.0).clamp(0.0, 1.0);
    _slideAnim.value = start;
    const desc = BistreMotion.drawerSettleSpring;
    final sim = CriticallyDampedSpringSimulation(
      stiffness: desc.stiffness,
      mass: desc.mass,
      start: start,
      end: 1.0,
      velocity: 0.0,
      tolerance: BistreMotion.springTolerance,
    );
    unawaited(
      _slideAnim.animateWith(sim).then((_) {
        if (mounted && gen == _animGeneration && widget.open) {
          _slideAnim.value = 1.0;
        }
      }),
    );
  }

  void _driveCloseSlide() {
    final gen = ++_animGeneration;
    if (_reduceMotion) {
      _closing = false;
      _slideAnim
        ..stop()
        ..value = 0.0;
      return;
    }
    _closing = true;
    const desc = BistreMotion.drawerSettleSpring;
    final sim = CriticallyDampedSpringSimulation(
      stiffness: desc.stiffness,
      mass: desc.mass,
      start: _slideAnim.value.clamp(0.0, 1.0),
      end: 0.0,
      velocity: 0.0,
      tolerance: BistreMotion.springTolerance,
    );
    unawaited(
      _slideAnim.animateWith(sim).then((_) {
        if (!mounted || gen != _animGeneration || widget.open) return;
        setState(() {
          _closing = false;
          _slideAnim.value = 0.0;
        });
      }),
    );
  }

  bool _shouldOverlayForWidth(double width) =>
      _panelVisible && width < widget.minDockedContentWidth + _lastPanelWidth;

  void _syncOverlayTrap(bool active) {
    if (_overlayActive == active) return;
    _overlayActive = active;
    _overlayTrap.sync(active: active, onDismiss: widget.onDismissOverlay);
  }

  void _handleLayoutMetrics(double width, double panelWidth) {
    _lastLayoutWidth = width;
    _lastPanelWidth = panelWidth;
    final nextOverlay = _shouldOverlayForWidth(width);
    if (nextOverlay == _overlayActive || _overlaySyncScheduled) return;
    _overlaySyncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _overlaySyncScheduled = false;
      if (!mounted) return;
      final latestWidth = _lastLayoutWidth;
      final active = latestWidth != null && _shouldOverlayForWidth(latestWidth);
      if (active != _overlayActive) {
        setState(() => _syncOverlayTrap(active));
      }
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_slideAnim.isAnimating && _reduceMotion) {
      _closing = false;
      _slideAnim
        ..stop()
        ..value = widget.open ? 1.0 : 0.0;
    }
  }

  @override
  void didUpdateWidget(covariant SidebarDock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.reduceMotionOverride != widget.reduceMotionOverride &&
        _reduceMotion &&
        _slideAnim.isAnimating) {
      _closing = false;
      _slideAnim
        ..stop()
        ..value = widget.open ? 1.0 : 0.0;
    }
    if (!oldWidget.open && widget.open) {
      _driveOpenSlide(from: _closing ? _slideAnim.value : 0.0);
    } else if (oldWidget.open && !widget.open) {
      _driveCloseSlide();
    }
    if (!widget.open && _overlayActive) {
      _syncOverlayTrap(false);
    } else if (widget.open && _lastLayoutWidth != null) {
      _syncOverlayTrap(_shouldOverlayForWidth(_lastLayoutWidth!));
    }
  }

  @override
  void dispose() {
    _slideAnim.dispose();
    _overlayTrap.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final initialWidth =
        _lastLayoutWidth ??
        context.getInheritedWidgetOfExactType<MediaQuery>()?.data.size.width;
    final shouldOverlay =
        initialWidth != null && _shouldOverlayForWidth(initialWidth);
    _syncOverlayTrap(shouldOverlay);

    final theme = BistreTheme.of(context);
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    final panelOnRight = widget.trailing != isRtl;
    final boundedChild = RepaintBoundary(
      key: _childBoundaryKey,
      child: widget.child,
    );
    final panel = _panelVisible
        ? (widget.sidebar ?? widget.sidebarBuilder!(context))
        : null;
    final showEdge = _overlayActive;
    final framedPanel = panel == null
        ? null
        : DecoratedBox(
            decoration: showEdge
                ? BoxDecoration(
                    border: BorderDirectional(
                      start: widget.trailing
                          ? BorderSide(
                              color: theme.reducedEffects
                                  ? theme.borderControl
                                  : theme.borderHairline,
                            )
                          : BorderSide.none,
                      end: widget.trailing
                          ? BorderSide.none
                          : BorderSide(
                              color: theme.reducedEffects
                                  ? theme.borderControl
                                  : theme.borderHairline,
                            ),
                    ),
                    boxShadow: theme.reducedEffects
                        ? null
                        : theme.floatingShadow,
                  )
                : const BoxDecoration(),
            child: panel,
          );
    final boundedPanel = framedPanel == null
        ? null
        : RepaintBoundary(key: _panelBoundaryKey, child: framedPanel);
    final animatedPanel = boundedPanel == null
        ? null
        : _reduceMotion
        ? boundedPanel
        : _closing
        ? SlideTransition(
            position: panelOnRight ? _slideFromRight : _slideFromLeft,
            child: boundedPanel,
          )
        : FadeTransition(
            opacity: _unitSlide,
            alwaysIncludeSemantics: true,
            child: SlideTransition(
              position: panelOnRight ? _slideFromRight : _slideFromLeft,
              child: boundedPanel,
            ),
          );
    final panelSlot = animatedPanel == null
        ? null
        : _SidebarDockSlotWidget(
            slot: _SidebarDockSlot.panel,
            child: FocusTraversalGroup(
              child: _overlayTrap.wrapPanel(
                active: _overlayActive && widget.open,
                onDismiss: widget.onDismissOverlay,
                child: animatedPanel,
              ),
            ),
          );
    final contentSlot = _SidebarDockSlotWidget(
      slot: _SidebarDockSlot.content,
      child: FocusTraversalGroup(
        child: excludeInertSubtree(
          excluding: _overlayActive && widget.open,
          child: boundedChild,
        ),
      ),
    );
    final dismissOverlay = widget.onDismissOverlay;
    final scrimSlot = _overlayActive && dismissOverlay != null
        ? _SidebarDockSlotWidget(
            slot: _SidebarDockSlot.scrim,
            child: overlayDismissBackdrop(
              context,
              onDismiss: dismissOverlay,
              child: _reduceMotion
                  ? ColoredBox(color: theme.scrim)
                  : RepaintBoundary(
                      child: FadeTransition(
                        opacity: _unitSlide,
                        child: ColoredBox(color: theme.scrim),
                      ),
                    ),
            ),
          )
        : null;

    return _SidebarDockHost(
      open: widget.open,
      closing: _closing,
      trailing: widget.trailing,
      isRtl: isRtl,
      minDockedContentWidth: widget.minDockedContentWidth,
      progress: _unitSlide,
      onLayoutMetrics: _handleLayoutMetrics,
      children: [
        if (!widget.trailing && panelSlot != null) panelSlot,
        contentSlot,
        if (widget.trailing && panelSlot != null) panelSlot,
        ?scrimSlot,
      ],
    );
  }
}

class _DrawerFocusTrap {
  _DrawerFocusTrap(String debugLabel)
    : _scope = FocusScopeNode(debugLabel: debugLabel);

  final FocusScopeNode _scope;
  FocusNode? _returnFocus;
  VoidCallback? _registeredDismiss;

  void captureReturnFocus() {
    _returnFocus ??= FocusManager.instance.primaryFocus;
  }

  void _unregisterDismiss() {
    if (_registeredDismiss == null) return;
    AnchoredPopoverRegistry.unregister(_registeredDismiss!);
    _registeredDismiss = null;
  }

  void sync({required bool active, required VoidCallback? onDismiss}) {
    if (active && onDismiss != null) {
      captureReturnFocus();
      if (_registeredDismiss != onDismiss) {
        _unregisterDismiss();
        _registeredDismiss = onDismiss;
        AnchoredPopoverRegistry.register(onDismiss);
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final ctx = _scope.context;
        if (ctx != null && ctx.mounted) _scope.requestFocus();
      });
    } else {
      _unregisterDismiss();
      final ret = _returnFocus;
      _returnFocus = null;
      restoreFocusNextFrame(ret);
    }
  }

  Widget wrapPanel({
    required bool active,
    required VoidCallback? onDismiss,
    required Widget child,
  }) => Semantics(
    scopesRoute: active,
    explicitChildNodes: true,
    child: BistreOverlayFocusTrap(
      active: active,
      focusScopeNode: _scope,
      onDismiss: onDismiss,
      restoreFocus: false,
      child: child,
    ),
  );

  void dispose() {
    _unregisterDismiss();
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

/// Mobile push-slide drawer with critically damped 60/120 Hz VSYNC touch-drag and velocity-flick detents.
class InteractiveSidebarHost extends StatefulWidget {
  const InteractiveSidebarHost({
    super.key,
    required this.controller,
    required this.sidebarBuilder,
    required this.child,
    this.gestureEnabled = true,
    this.reduceMotionOverride = false,
    this.onOpenChanged,
  });

  final InteractiveSidebarController controller;
  final WidgetBuilder sidebarBuilder;
  final Widget child;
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
  late final Animation<Offset> _drawerParallax = Tween<Offset>(
    begin: const Offset(-0.18, 0.0),
    end: Offset.zero,
  ).animate(_anim);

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
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_anim.isAnimating && _reduced) {
      _dragging = false;
      _anim
        ..stop()
        ..value = _openState ? 1.0 : 0.0;
    }
  }

  @override
  void didUpdateWidget(covariant InteractiveSidebarHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.reduceMotionOverride != widget.reduceMotionOverride &&
        _anim.isAnimating &&
        _reduced) {
      _dragging = false;
      _anim
        ..stop()
        ..value = _openState ? 1.0 : 0.0;
    }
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
    final wasDragging = _dragging;
    _dragging = false;
    _anim
      ..stop()
      ..value = 0.0;
    if (wasDragging && _isFullyClosed && mounted) {
      setState(() {});
    }
  }

  void _animateTo(double target, {double velocity = 0.0}) {
    if (!mounted) return;
    if (_reduced) {
      _anim
        ..stop()
        ..value = target;
      return;
    }
    const desc = BistreMotion.drawerSettleSpring;
    final sim = CriticallyDampedSpringSimulation(
      stiffness: desc.stiffness,
      mass: desc.mass,
      start: _anim.value,
      end: target,
      velocity: velocity,
      tolerance: BistreMotion.springTolerance,
    );
    unawaited(
      _anim.animateWith(sim).then((_) {
        if (mounted && !_dragging) _anim.value = target;
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final dir = Directionality.of(context);
    final rtl = dir == TextDirection.rtl;
    final reduced = _reduced;
    final edgeColor = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final mountSidebar = !_isFullyClosed || _dragging;
    Widget? sidebarLayer;
    if (mountSidebar) {
      final framedSidebar = DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: BoxDecoration(
          border: BorderDirectional(end: BorderSide(color: edgeColor)),
        ),
        child: widget.sidebarBuilder(context),
      );
      sidebarLayer = _drawerTrap.wrapPanel(
        active: _openState,
        onDismiss: closeInteractive,
        child: RepaintBoundary(
          child: reduced
              ? framedSidebar
              : SlideTransition(
                  position: _drawerParallax,
                  textDirection: dir,
                  child: framedSidebar,
                ),
        ),
      );
    }
    final chatLayer = RepaintBoundary(child: widget.child);
    final scrimLayer = _isFullyClosed
        ? const SizedBox.shrink()
        : RepaintBoundary(
            child: overlayDismissBackdrop(
              context,
              onDismiss: closeInteractive,
              child: reduced
                  ? ColoredBox(color: theme.scrim)
                  : FadeTransition(
                      opacity: _anim,
                      child: ColoredBox(color: theme.scrim),
                    ),
            ),
          );
    final safePad = MediaQuery.paddingOf(context);
    final startBezel = math.max(
      _kBezelPx,
      (rtl ? safePad.right : safePad.left) + 24.0,
    );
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
                  _dragAllowed = _anim.value > 0.0 || fromStart <= startBezel;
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
                    setState(() => _dragging = true);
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
                  if (_isFullyClosed) {
                    setState(() => _dragging = false);
                  } else {
                    _dragging = false;
                  }
                  final vx = (rtl ? -1.0 : 1.0) * d.velocity.pixelsPerSecond.dx;
                  final open = vx > InteractiveSidebarHost.flingVelocityPxPerSec
                      ? true
                      : vx < -InteractiveSidebarHost.flingVelocityPxPerSec
                      ? false
                      : _anim.value >=
                            InteractiveSidebarHost.settleOpenThreshold;
                  _animateTo(
                    open ? 1.0 : 0.0,
                    velocity: drawerW > 0 ? vx / drawerW : 0.0,
                  );
                }
              : null,
          onHorizontalDragCancel: enabled
              ? () {
                  if (!_dragging) return;
                  if (_isFullyClosed) {
                    setState(() => _dragging = false);
                  } else {
                    _dragging = false;
                  }
                  _animateTo(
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
                if (sidebarLayer != null)
                  PositionedDirectional(
                    top: 0,
                    bottom: 0,
                    start: 0,
                    width: drawerW,
                    child: sidebarLayer,
                  ),
                AnimatedBuilder(
                  animation: _anim,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      boxShadow: _isFullyClosed || theme.reducedEffects
                          ? null
                          : theme.floatingShadow,
                    ),
                    child: DecoratedBox(
                      position: DecorationPosition.foreground,
                      decoration: BoxDecoration(
                        border: _isFullyClosed
                            ? null
                            : BorderDirectional(
                                start: BorderSide(color: edgeColor),
                              ),
                      ),
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          excludeInertSubtree(
                            excluding: _openState,
                            child: chatLayer,
                          ),
                          scrimLayer,
                        ],
                      ),
                    ),
                  ),
                  builder: (_, cachedChat) => Transform.translate(
                    offset: Offset(
                      (rtl ? -1.0 : 1.0) * drawerW * _anim.value,
                      0,
                    ),
                    child: cachedChat,
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
