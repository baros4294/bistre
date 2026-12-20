import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../overlays/popover_placement.dart';

/// Shared layout measurements read by [DockChannel] and [_RenderSlideFollower] at paint time.
class DockMetrics {
  double sidebarWidth = 0.0;
  bool overlayMode = false;
  bool fromRight = false;
}

/// Live animation channel for one `SidebarDock` instance.
class DockChannel {
  DockChannel({
    required this.progress,
    required this.phase,
    required this.metrics,
  });

  final Animation<double> progress;
  final ValueNotifier<int> phase;
  final DockMetrics metrics;
  bool inFlight = false;

  double currentOffsetPx() {
    if (!inFlight || metrics.overlayMode || metrics.sidebarWidth <= 0.0) {
      return 0.0;
    }
    final shown = metrics.sidebarWidth * progress.value.clamp(0.0, 1.0);
    return metrics.fromRight ? -shown : shown;
  }
}

/// Curve-backed [Simulation] whose first tick clamps a heavy mount stall (`> 24 ms`) to one frame.
class ClampedCurveSimulation extends Simulation {
  ClampedCurveSimulation({
    required this.begin,
    required this.end,
    required this.durationSec,
    required this.curve,
    required this.firstStepSec,
  });

  static const double _stallThresholdSec = 0.024;
  final double begin, end, durationSec, firstStepSec;
  final Curve curve;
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

/// Broadcasts active GPU-composited slide channels for ancestor `SidebarDock`s while in flight.
class SidebarDockMotion extends InheritedWidget {
  const SidebarDockMotion({
    super.key,
    required this.leadingChannels,
    required this.trailingChannels,
    required super.child,
  });

  final List<DockChannel> leadingChannels;
  final List<DockChannel> trailingChannels;

  static SidebarDockMotion? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<SidebarDockMotion>();

  @override
  bool updateShouldNotify(SidebarDockMotion oldWidget) =>
      !listEquals(oldWidget.leadingChannels, leadingChannels) ||
      !listEquals(oldWidget.trailingChannels, trailingChannels);
}

/// Translates [child] by a fraction of ancestor `SidebarDock`s' active slide offsets on GPU.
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
    return _SlideFollowerWidget(
      leadingChannels: leadingFactor == 0.0
          ? const <DockChannel>[]
          : motion.leadingChannels,
      trailingChannels: trailingFactor == 0.0
          ? const <DockChannel>[]
          : motion.trailingChannels,
      leadingFactor: leadingFactor,
      trailingFactor: trailingFactor,
      child: RepaintBoundary(child: child),
    );
  }
}

class _SlideFollowerWidget extends SingleChildRenderObjectWidget {
  const _SlideFollowerWidget({
    required this.leadingChannels,
    required this.trailingChannels,
    required this.leadingFactor,
    required this.trailingFactor,
    required super.child,
  });

  final List<DockChannel> leadingChannels, trailingChannels;
  final double leadingFactor, trailingFactor;

  @override
  _RenderSlideFollower createRenderObject(BuildContext context) =>
      _RenderSlideFollower(
        leadingChannels: leadingChannels,
        trailingChannels: trailingChannels,
        leadingFactor: leadingFactor,
        trailingFactor: trailingFactor,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderSlideFollower renderObject,
  ) => renderObject.updateChannels(
    leadingChannels: leadingChannels,
    trailingChannels: trailingChannels,
    leadingFactor: leadingFactor,
    trailingFactor: trailingFactor,
  );
}

class _RenderSlideFollower extends RenderProxyBox {
  _RenderSlideFollower({
    required List<DockChannel> leadingChannels,
    required List<DockChannel> trailingChannels,
    required double leadingFactor,
    required double trailingFactor,
  }) : _leading = leadingChannels,
       _trailing = trailingChannels,
       _leadingFactor = leadingFactor,
       _trailingFactor = trailingFactor;

  List<DockChannel> _leading, _trailing;
  double _leadingFactor, _trailingFactor;
  final LayerHandle<TransformLayer> _tx = LayerHandle<TransformLayer>();

  void _sub(bool add) {
    for (final c in <List<DockChannel>>[_leading, _trailing].expand((e) => e)) {
      if (add) {
        c.progress.addListener(_onTick);
        c.phase.addListener(_onPhase);
      } else {
        c.progress.removeListener(_onTick);
        c.phase.removeListener(_onPhase);
      }
    }
  }

  void updateChannels({
    required List<DockChannel> leadingChannels,
    required List<DockChannel> trailingChannels,
    required double leadingFactor,
    required double trailingFactor,
  }) {
    final sameLists =
        listEquals(_leading, leadingChannels) &&
        listEquals(_trailing, trailingChannels);
    if (sameLists &&
        _leadingFactor == leadingFactor &&
        _trailingFactor == trailingFactor) {
      return;
    }
    if (!sameLists && attached) _sub(false);
    _leading = leadingChannels;
    _trailing = trailingChannels;
    _leadingFactor = leadingFactor;
    _trailingFactor = trailingFactor;
    if (!sameLists && attached) _sub(true);
    markNeedsCompositingBitsUpdate();
    markNeedsPaint();
  }

  void _onTick() => markNeedsPaint();
  void _onPhase() {
    markNeedsCompositingBitsUpdate();
    markNeedsPaint();
  }

  double _currentDx() {
    var dx = 0.0;
    if (_leadingFactor != 0.0) {
      for (final c in _leading) {
        dx += c.currentOffsetPx() * _leadingFactor;
      }
    }
    if (_trailingFactor != 0.0) {
      for (final c in _trailing) {
        dx += c.currentOffsetPx() * _trailingFactor;
      }
    }
    return dx;
  }

  @override
  bool get isRepaintBoundary => true;

  @override
  bool get alwaysNeedsCompositing =>
      _leading.any((c) => c.inFlight) || _trailing.any((c) => c.inFlight);

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _sub(true);
  }

  @override
  void detach() {
    _sub(false);
    super.detach();
  }

  @override
  void dispose() {
    _tx.layer = null;
    super.dispose();
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final dx = _currentDx();
    if (dx == 0.0) {
      _tx.layer = null;
      super.paint(context, offset);
      return;
    }
    _tx.layer = context.pushTransform(
      needsCompositing,
      offset,
      Matrix4.translationValues(dx, 0.0, 0.0),
      super.paint,
      oldLayer: _tx.layer,
    );
  }

  @override
  void applyPaintTransform(RenderBox child, Matrix4 transform) {
    final dx = _currentDx();
    if (dx != 0.0) transform.translateByDouble(dx, 0.0, 0.0, 1.0);
  }

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) =>
      result.addWithPaintOffset(
        offset: Offset(_currentDx(), 0.0),
        position: position,
        hitTest: (r, pos) => super.hitTest(r, position: pos),
      );
}

class DockParentData extends ContainerBoxParentData<RenderBox> {}

/// Shared config carrier for `SidebarDock` render object updates.
class DockRenderConfig {
  const DockRenderConfig({
    required this.progress,
    required this.open,
    required this.inFlight,
    required this.fromRight,
    required this.minDockedContentWidth,
    required this.metrics,
    required this.onDismissOverlay,
    required this.scrimColor,
    this.onOverlayModeChanged,
  });

  final Animation<double> progress;
  final bool open, inFlight, fromRight;
  final double minDockedContentWidth;
  final DockMetrics metrics;
  final VoidCallback? onDismissOverlay;
  final Color scrimColor;
  final ValueChanged<bool>? onOverlayModeChanged;
}

/// Shared modal-drawer focus trap, Esc dismissal, and accessible scrim controller
/// used by both desktop overlay `SidebarDock` and mobile `InteractiveSidebarHost`.
class DrawerOverlayTrap {
  DrawerOverlayTrap(String debugLabel)
    : scope = FocusScopeNode(debugLabel: debugLabel);

  final FocusScopeNode scope;
  FocusNode? _returnFocus;
  VoidCallback? _registeredDismiss;

  void sync({required bool active, required VoidCallback? onDismiss}) {
    if (active && onDismiss != null) {
      _returnFocus ??= FocusManager.instance.primaryFocus;
      if (_registeredDismiss != onDismiss) {
        if (_registeredDismiss != null) {
          AnchoredPopoverRegistry.unregister(_registeredDismiss!);
        }
        _registeredDismiss = onDismiss;
        AnchoredPopoverRegistry.register(onDismiss);
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final ctx = scope.context;
        if (ctx != null && ctx.mounted) scope.requestFocus();
      });
    } else {
      if (_registeredDismiss != null) {
        AnchoredPopoverRegistry.unregister(_registeredDismiss!);
        _registeredDismiss = null;
      }
      final back = _returnFocus;
      _returnFocus = null;
      restoreFocusNextFrame(back);
    }
  }

  Widget wrapPanel({
    required bool active,
    required VoidCallback? onDismiss,
    required Widget child,
  }) => !active
      ? child
      : Semantics(
          scopesRoute: true,
          explicitChildNodes: true,
          child: FocusScope(
            node: scope,
            autofocus: true,
            onKeyEvent: (_, event) {
              if (onDismiss != null &&
                  event is KeyDownEvent &&
                  event.logicalKey == LogicalKeyboardKey.escape) {
                onDismiss();
                return KeyEventResult.handled;
              }
              return KeyEventResult.ignored;
            },
            child: child,
          ),
        );

  static Widget buildScrim(
    BuildContext context, {
    required VoidCallback? onDismiss,
    Color? color,
  }) => overlayDismissBackdrop(context, onDismiss: onDismiss, color: color);

  void dispose() {
    if (_registeredDismiss != null) {
      AnchoredPopoverRegistry.unregister(_registeredDismiss!);
      _registeredDismiss = null;
    }
    scope.dispose();
  }
}
