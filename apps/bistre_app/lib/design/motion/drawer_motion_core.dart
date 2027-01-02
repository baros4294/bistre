import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../overlays/popover_placement.dart';
import '../theme/bistre_theme.dart';
import 'disclosure_reveal.dart'
    show ClampedStartSimulation, CriticallyDampedSpringSimulation;

/// Exhaustive presentation mode for [SidebarDock].
enum SidebarDockMode { docked, overlay }

/// Exhaustive lifecycle phase for [SidebarDock].
enum SidebarDockPhase { closed, opening, open, closing }

/// Exhaustive lifecycle phase for [InteractiveSidebarHost].
enum InteractiveDrawerPhase { closed, dragging, animating, open }

/// Resolves whether a visible dock panel should overlay content or dock inline.
SidebarDockMode resolveSidebarDockMode({
  required double viewportWidth,
  required double panelWidth,
  required double minDockedContentWidth,
  required bool visible,
}) {
  if (!visible) return SidebarDockMode.docked;
  return viewportWidth < minDockedContentWidth + math.max(220.0, panelWidth)
      ? SidebarDockMode.overlay
      : SidebarDockMode.docked;
}

class ClampedUnitAnimation extends Animation<double>
    with AnimationWithParentMixin<double> {
  ClampedUnitAnimation(this.parent);

  @override
  final Animation<double> parent;

  @override
  double get value => parent.value.clamp(0.0, 1.0);
}

/// Critically damped spring driver shared by desktop docks and mobile drawers.
class DrawerSpringDriver {
  DrawerSpringDriver({
    required TickerProvider vsync,
    required double initialValue,
    bool unbounded = true,
  }) : controller = unbounded
           ? AnimationController.unbounded(vsync: vsync, value: initialValue)
           : AnimationController(
               vsync: vsync,
               value: initialValue,
               duration: BistreMotion.travelling,
             );

  final AnimationController controller;
  late final Animation<double> unit = ClampedUnitAnimation(controller);
  int _gen = 0;

  double get value => controller.value;
  bool get isAnimating => controller.isAnimating;

  void snapTo(double target) {
    _gen++;
    controller
      ..stop()
      ..value = target;
  }

  bool snapIfReduced(bool reduced, double target) {
    if (!isAnimating || !reduced) return false;
    snapTo(target);
    return true;
  }

  void stop() {
    _gen++;
    controller.stop();
  }

  void animateTo(
    double target, {
    required bool reduceMotion,
    double? from,
    double velocity = 0.0,
    VoidCallback? onSettled,
  }) {
    final gen = ++_gen;
    if (reduceMotion) {
      controller
        ..stop()
        ..value = target;
      onSettled?.call();
      return;
    }
    final start = (from ?? controller.value).clamp(0.0, 1.0);
    controller.value = start;
    const desc = BistreMotion.drawerSettleSpring;
    final sim = ClampedStartSimulation(
      CriticallyDampedSpringSimulation(
        stiffness: desc.stiffness,
        mass: desc.mass,
        start: start,
        end: target,
        velocity: velocity,
        tolerance: BistreMotion.springTolerance,
      ),
      firstStepSec: 1.0 / 60.0,
    );
    unawaited(
      controller.animateWith(sim).then((_) {
        if (gen != _gen) return;
        controller.value = target;
        onSettled?.call();
      }),
    );
  }

  void dispose() {
    _gen++;
    controller.dispose();
  }
}

/// Shared focus trap and dismiss registration for overlay sidebars and drawers.
class DrawerFocusTrap {
  DrawerFocusTrap(String label) : _scope = FocusScopeNode(debugLabel: label);

  final FocusScopeNode _scope;
  FocusNode? _returnFocus;
  VoidCallback? _registeredDismiss;

  void captureReturnFocus() =>
      _returnFocus ??= FocusManager.instance.primaryFocus;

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
      return;
    }
    _unregisterDismiss();
    final ret = _returnFocus;
    _returnFocus = null;
    restoreFocusNextFrame(ret);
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

enum SidebarDockSlot { content, scrim, panel }

class _DockParentData extends ContainerBoxParentData<RenderBox> {
  SidebarDockSlot? slot;
}

class SidebarDockSlotWidget extends ParentDataWidget<_DockParentData> {
  const SidebarDockSlotWidget({
    super.key,
    required this.slot,
    required super.child,
  });

  final SidebarDockSlot slot;

  @override
  void applyParentData(RenderObject renderObject) {
    final data = renderObject.parentData! as _DockParentData;
    if (data.slot != slot) {
      data.slot = slot;
      renderObject.parent?.markNeedsLayout();
    }
  }

  @override
  Type get debugTypicalAncestorWidgetClass => SidebarDockHost;
}

typedef DockLayoutConfig = ({
  bool open,
  bool closing,
  bool trailing,
  bool isRtl,
  double minDockedContentWidth,
});

class SidebarDockHost extends MultiChildRenderObjectWidget {
  const SidebarDockHost({
    super.key,
    required this.config,
    required this.progress,
    required this.onModeResolved,
    required super.children,
  });

  final DockLayoutConfig config;
  final Animation<double> progress;
  final void Function(SidebarDockMode mode, double width, double? panelWidth)
  onModeResolved;

  @override
  RenderSidebarDock createRenderObject(BuildContext context) =>
      RenderSidebarDock(
        config: config,
        progress: progress,
        onModeResolved: onModeResolved,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    RenderSidebarDock renderObject,
  ) {
    renderObject
      ..config = config
      ..progress = progress
      ..onModeResolved = onModeResolved;
  }
}

class RenderSidebarDock extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _DockParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _DockParentData> {
  RenderSidebarDock({
    required DockLayoutConfig config,
    required Animation<double> progress,
    required this.onModeResolved,
  }) : _config = config,
       _progress = progress;

  DockLayoutConfig _config;
  Animation<double> _progress;
  void Function(SidebarDockMode mode, double width, double? panelWidth)
  onModeResolved;
  SidebarDockMode _mode = SidebarDockMode.docked;
  final LayerHandle<ClipRectLayer> _panelClip = LayerHandle<ClipRectLayer>();

  void _onProgress() {
    if (_mode == SidebarDockMode.docked) {
      markNeedsLayout();
      return;
    }
    markNeedsPaint();
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _progress.addListener(_onProgress);
  }

  @override
  void detach() {
    _progress.removeListener(_onProgress);
    super.detach();
  }

  set progress(Animation<double> value) {
    if (_progress == value) return;
    if (attached) _progress.removeListener(_onProgress);
    _progress = value;
    if (attached) _progress.addListener(_onProgress);
    markNeedsLayout();
  }

  set config(DockLayoutConfig value) {
    if (_config == value) return;
    _config = value;
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _DockParentData) {
      child.parentData = _DockParentData();
    }
  }

  _DockParentData _pd(RenderBox box) => box.parentData! as _DockParentData;

  RenderBox? _childFor(SidebarDockSlot slot) {
    for (var c = firstChild; c != null; c = childAfter(c)) {
      if (_pd(c).slot == slot) return c;
    }
    return null;
  }

  void _layoutBox(RenderBox? box, BoxConstraints c, Offset offset) {
    if (box == null) return;
    box.layout(c, parentUsesSize: true);
    _pd(box).offset = offset;
  }

  @override
  void performLayout() {
    size = constraints.biggest;
    final content = _childFor(SidebarDockSlot.content);
    final scrim = _childFor(SidebarDockSlot.scrim);
    final panel = _childFor(SidebarDockSlot.panel);
    final visible = _config.open || _config.closing;
    if (!visible || panel == null) {
      _mode = SidebarDockMode.docked;
      onModeResolved(_mode, size.width, null);
      _layoutBox(content, BoxConstraints.tight(size), Offset.zero);
      _layoutBox(scrim, BoxConstraints.tight(Size.zero), Offset.zero);
      if (panel != null) {
        panel.layout(
          BoxConstraints(
            maxWidth: math.min(size.width, 600.0),
            minHeight: size.height,
            maxHeight: size.height,
          ),
          parentUsesSize: true,
        );
        _pd(panel).offset = Offset.zero;
      }
      return;
    }

    panel.layout(
      BoxConstraints(
        maxWidth: math.min(size.width, 600.0),
        minHeight: size.height,
        maxHeight: size.height,
      ),
      parentUsesSize: true,
    );
    final panelW = panel.size.width;
    final effPanelW = math.max(220.0, panelW);
    _mode = resolveSidebarDockMode(
      viewportWidth: size.width,
      panelWidth: effPanelW,
      minDockedContentWidth: _config.minDockedContentWidth,
      visible: visible,
    );
    onModeResolved(_mode, size.width, effPanelW);

    final onRight = _config.trailing != _config.isRtl;
    _pd(panel).offset = Offset(onRight ? size.width - panelW : 0.0, 0.0);
    if (_mode == SidebarDockMode.overlay) {
      _layoutBox(content, BoxConstraints.tight(size), Offset.zero);
      _layoutBox(scrim, BoxConstraints.tight(size), Offset.zero);
      return;
    }
    _layoutBox(scrim, BoxConstraints.tight(Size.zero), Offset.zero);
    // Resize docked content continuously in 1:1 lockstep with the sliding
    // panel so centered content and composer glide seamlessly without a
    // post-animation width snap.
    final revW = (panelW * _progress.value.clamp(0.0, 1.0)).clamp(0.0, panelW);
    _layoutBox(
      content,
      BoxConstraints.tight(Size(math.max(0.0, size.width - revW), size.height)),
      Offset(onRight ? 0.0 : revW, 0.0),
    );
  }

  @override
  void dispose() {
    _panelClip.layer = null;
    super.dispose();
  }

  void _paintPanel(PaintingContext context, Offset offset, RenderBox? panel) {
    if (panel == null || (!_config.open && !_config.closing)) {
      _panelClip.layer = null;
      return;
    }
    final panelOff = _pd(panel).offset;
    if (_progress.value < 1.0) {
      _panelClip.layer = context.pushClipRect(
        needsCompositing,
        offset,
        Offset.zero & size,
        (ctx, off) => ctx.paintChild(panel, panelOff + off),
        oldLayer: _panelClip.layer,
      );
      return;
    }
    _panelClip.layer = null;
    context.paintChild(panel, panelOff + offset);
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final content = _childFor(SidebarDockSlot.content);
    final scrim = _childFor(SidebarDockSlot.scrim);
    final panel = _childFor(SidebarDockSlot.panel);
    if (_mode == SidebarDockMode.overlay) {
      if (content != null) {
        context.paintChild(content, _pd(content).offset + offset);
      }
      if (scrim != null) context.paintChild(scrim, _pd(scrim).offset + offset);
      _paintPanel(context, offset, panel);
      return;
    }
    final onRight = _config.trailing != _config.isRtl;
    if (!onRight) _paintPanel(context, offset, panel);
    if (content != null) {
      context.paintChild(content, _pd(content).offset + offset);
    }
    if (onRight) _paintPanel(context, offset, panel);
  }

  bool _hitBox(BoxHitTestResult res, Offset pos, RenderBox? box) =>
      box != null &&
      res.addWithPaintOffset(
        offset: _pd(box).offset,
        position: pos,
        hitTest: (r, p) => box.hitTest(r, position: p),
      );

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    final content = _childFor(SidebarDockSlot.content);
    if (!_config.open) {
      return _hitBox(result, position, content);
    }
    return _hitBox(result, position, _childFor(SidebarDockSlot.panel)) ||
        (_mode == SidebarDockMode.overlay &&
            _hitBox(result, position, _childFor(SidebarDockSlot.scrim))) ||
        _hitBox(result, position, content);
  }
}
