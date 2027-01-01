import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../motion/disclosure_reveal.dart' show CriticallyDampedSpringSimulation;
import '../theme/bistre_decorations.dart';
import '../theme/bistre_theme.dart';
import 'bistre_focus_ring.dart';

/// Which side of the viewport the resizable pane is anchored to in directional coordinates.
enum ResizePaneSide {
  /// Anchored at the directional start edge (LTR left, RTL right), e.g. sidebar or Settings nav.
  leading,

  /// Anchored at the directional end edge (LTR right, RTL left), e.g. Studio workbench or drawer.
  trailing,
}

/// Architectural `1 px` vertical split-pane divider with an expanded invisible pointer grab zone
/// (`>= 10 dp`), calm hover/drag accent intensification, critically damped double-click spring
/// snap-back (`0 ms` under reduced motion), full keyboard adjustability, and slider semantics.
class ResizeDivider extends StatefulWidget {
  const ResizeDivider({
    super.key,
    required this.width,
    required this.defaultWidth,
    required this.minWidth,
    required this.maxWidth,
    required this.paneSide,
    required this.onChanged,
    required this.semanticsLabel,
    this.semanticsHint,
    this.hitExtent = 10.0,
    this.keyboardStep = 16.0,
    this.enabled = true,
    this.reduceMotionOverride = false,
    this.hideIdleLine = false,
  }) : assert(hitExtent >= 8.0);

  final double width, defaultWidth, minWidth, maxWidth;
  final ResizePaneSide paneSide;
  final ValueChanged<double> onChanged;
  final String semanticsLabel;
  final String? semanticsHint;
  final double hitExtent, keyboardStep;
  final bool enabled, reduceMotionOverride, hideIdleLine;

  @override
  State<ResizeDivider> createState() => _ResizeDividerState();
}

class _ResizeDividerState extends State<ResizeDivider>
    with TickerProviderStateMixin {
  late final AnimationController _chromeAnim = AnimationController(
    vsync: this,
    duration: BistreMotion.micro,
  );
  late final AnimationController _resetAnim = AnimationController.unbounded(
    vsync: this,
  );

  bool _hovered = false;
  bool _dragging = false;
  bool _focused = false;
  double _dragStartWidth = 0.0;
  double _dragAccumulatedDx = 0.0;

  bool get _reduceMotion => BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: widget.reduceMotionOverride,
  );

  double get _safeMin => math.min(widget.minWidth, widget.maxWidth);
  double get _safeMax => math.max(widget.minWidth, widget.maxWidth);

  double _clampWidth(double value) => value.clamp(_safeMin, _safeMax);

  double _directionSign(BuildContext context) {
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    return (widget.paneSide == ResizePaneSide.leading) != isRtl ? 1.0 : -1.0;
  }

  @override
  void initState() {
    super.initState();
    BistreFocusModality.ensureInitialized();
    BistreFocusModality.pointerSuppressed.addListener(_onModalityChanged);
    _resetAnim.addListener(_onResetTick);
  }

  @override
  void didUpdateWidget(covariant ResizeDivider oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.reduceMotionOverride != widget.reduceMotionOverride &&
        _reduceMotion) {
      if (_resetAnim.isAnimating) {
        _resetAnim.stop();
        widget.onChanged(_clampWidth(widget.defaultWidth));
      }
      _syncChromeAnim();
    }
  }

  @override
  void dispose() {
    BistreFocusModality.pointerSuppressed.removeListener(_onModalityChanged);
    _resetAnim.removeListener(_onResetTick);
    _resetAnim.dispose();
    _chromeAnim.dispose();
    super.dispose();
  }

  void _onModalityChanged() {
    if (_focused && mounted) {
      _syncChromeAnim();
      setState(() {});
    }
  }

  bool get _showKeyboardFocus => _focused && !BistreFocusModality.isSuppressed;

  void _syncChromeAnim() {
    final target = (_hovered || _dragging || _showKeyboardFocus) ? 1.0 : 0.0;
    if (!mounted) return;
    if (_reduceMotion) {
      _chromeAnim.value = target;
    } else {
      unawaited(
        _chromeAnim.animateTo(
          target,
          duration: BistreMotion.micro,
          curve: BistreMotion.easeOut,
        ),
      );
    }
  }

  void _cancelResetSpring() {
    if (_resetAnim.isAnimating) _resetAnim.stop();
  }

  void _onResetTick() {
    if (!mounted || !widget.enabled) return;
    widget.onChanged(_clampWidth(_resetAnim.value));
  }

  void _resetToDefault() {
    if (!widget.enabled) return;
    final target = _clampWidth(widget.defaultWidth);
    _cancelResetSpring();
    if ((widget.width - target).abs() < 0.25 || _reduceMotion) {
      widget.onChanged(target);
      return;
    }
    const desc = BistreMotion.drawerSettleSpring;
    final sim = CriticallyDampedSpringSimulation(
      stiffness: desc.stiffness,
      mass: desc.mass,
      start: widget.width,
      end: target,
      velocity: 0.0,
      tolerance: const Tolerance(distance: 0.2, velocity: 1.0),
    );
    unawaited(
      _resetAnim.animateWith(sim).then((_) {
        if (mounted && widget.enabled && !_dragging) {
          widget.onChanged(target);
        }
      }),
    );
  }

  void _adjustBy(double delta) {
    if (!widget.enabled) return;
    _cancelResetSpring();
    final next = _clampWidth(widget.width + delta);
    if ((next - widget.width).abs() >= 0.01) {
      widget.onChanged(next);
    }
  }

  void _handleDragStart(DragStartDetails details) {
    if (!widget.enabled) return;
    BistreFocusModality.markPointer();
    _cancelResetSpring();
    _dragStartWidth = widget.width;
    _dragAccumulatedDx = 0.0;
    if (!_dragging) {
      setState(() => _dragging = true);
      _syncChromeAnim();
    }
  }

  void _handleDragUpdate(DragUpdateDetails details) {
    if (!widget.enabled || !_dragging) return;
    _dragAccumulatedDx += details.delta.dx;
    final sign = _directionSign(context);
    final next = _clampWidth(_dragStartWidth + _dragAccumulatedDx * sign);
    if ((next - widget.width).abs() >= 0.25) {
      widget.onChanged(next);
    }
  }

  void _handleDragEnd() {
    if (_dragging) {
      setState(() => _dragging = false);
      _syncChromeAnim();
    }
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (!widget.enabled ||
        (event is! KeyDownEvent && event is! KeyRepeatEvent)) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    final step = HardwareKeyboard.instance.isShiftPressed
        ? widget.keyboardStep * 3.0
        : widget.keyboardStep;
    final sign = _directionSign(context);
    if (key == LogicalKeyboardKey.arrowRight) {
      _adjustBy(step * sign);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowLeft) {
      _adjustBy(-step * sign);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.home) {
      _cancelResetSpring();
      widget.onChanged(_safeMin);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.end) {
      _cancelResetSpring();
      widget.onChanged(_safeMax);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.space) {
      _resetToDefault();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final current = _clampWidth(widget.width);
    final increased = _clampWidth(current + widget.keyboardStep);
    final decreased = _clampWidth(current - widget.keyboardStep);
    final activeEmphasis = _dragging || _showKeyboardFocus;
    final restColor = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final activeColor = theme.reducedEffects
        ? theme.borderControl
        : theme.accentBrass;
    final focusHaloColor = _showKeyboardFocus
        ? dualFocusHaloColor(theme)
        : null;

    return _ExpandedHorizontalHitBox(
      hitExtent: widget.enabled ? widget.hitExtent : 1.0,
      child: Semantics(
        slider: true,
        enabled: widget.enabled,
        label: widget.semanticsLabel,
        hint: widget.semanticsHint,
        value: '${current.round()} px',
        increasedValue: '${increased.round()} px',
        decreasedValue: '${decreased.round()} px',
        onIncrease: widget.enabled
            ? () => _adjustBy(widget.keyboardStep)
            : null,
        onDecrease: widget.enabled
            ? () => _adjustBy(-widget.keyboardStep)
            : null,
        child: Focus(
          canRequestFocus: widget.enabled,
          onFocusChange: (value) {
            if (_focused != value) {
              setState(() => _focused = value);
              _syncChromeAnim();
            }
          },
          onKeyEvent: _handleKeyEvent,
          child: MouseRegion(
            cursor: widget.enabled
                ? SystemMouseCursors.resizeColumn
                : MouseCursor.defer,
            onEnter: (_) {
              if (!_hovered) {
                setState(() => _hovered = true);
                _syncChromeAnim();
              }
            },
            onExit: (_) {
              if (_hovered) {
                setState(() => _hovered = false);
                _syncChromeAnim();
              }
            },
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              dragStartBehavior: DragStartBehavior.down,
              onHorizontalDragStart: widget.enabled ? _handleDragStart : null,
              onHorizontalDragUpdate: widget.enabled ? _handleDragUpdate : null,
              onHorizontalDragEnd: widget.enabled
                  ? (_) => _handleDragEnd()
                  : null,
              onHorizontalDragCancel: widget.enabled ? _handleDragEnd : null,
              onDoubleTap: widget.enabled ? _resetToDefault : null,
              child: SizedBox(
                width: 1.0,
                height: double.infinity,
                child: AnimatedBuilder(
                  animation: _chromeAnim,
                  builder: (_, _) => CustomPaint(
                    painter: _ResizeDividerPainter(
                      progress: _chromeAnim.value,
                      restColor: widget.hideIdleLine
                          ? restColor.withValues(alpha: 0)
                          : restColor,
                      activeColor: activeColor,
                      focusHaloColor: focusHaloColor,
                      activeEmphasis: activeEmphasis,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ResizeDividerPainter extends CustomPainter {
  const _ResizeDividerPainter({
    required this.progress,
    required this.restColor,
    required this.activeColor,
    required this.focusHaloColor,
    required this.activeEmphasis,
  });

  static final Paint _paint = Paint();

  final double progress;
  final Color restColor, activeColor;
  final Color? focusHaloColor;
  final bool activeEmphasis;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final cx = size.width / 2.0;
    final lineColor = Color.lerp(restColor, activeColor, progress) ?? restColor;
    final lineWidth = 1.0 + progress * 1.0;
    if (focusHaloColor != null && progress > 0.01) {
      final haloWidth = lineWidth + 2.0;
      canvas.drawRect(
        Rect.fromLTWH(cx - haloWidth / 2.0, 0.0, haloWidth, size.height),
        _paint..color = focusHaloColor!.withValues(alpha: progress),
      );
    }
    canvas.drawRect(
      Rect.fromLTWH(cx - lineWidth / 2.0, 0.0, lineWidth, size.height),
      _paint..color = lineColor,
    );
    if (progress > 0.01 && size.height >= 48.0) {
      final gripHeight = activeEmphasis ? 32.0 : 24.0;
      final gripWidth = activeEmphasis ? 3.0 : 2.5;
      final top = (size.height - gripHeight) / 2.0;
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(cx - gripWidth / 2.0, top, gripWidth, gripHeight),
          const Radius.circular(1.5),
        ),
        _paint..color = activeColor.withValues(alpha: activeColor.a * progress),
      );
    }
  }

  @override
  bool shouldRepaint(covariant _ResizeDividerPainter oldDelegate) =>
      oldDelegate.progress != progress ||
      oldDelegate.restColor != restColor ||
      oldDelegate.activeColor != activeColor ||
      oldDelegate.focusHaloColor != focusHaloColor ||
      oldDelegate.activeEmphasis != activeEmphasis;
}

class _ExpandedHorizontalHitBox extends SingleChildRenderObjectWidget {
  const _ExpandedHorizontalHitBox({
    required this.hitExtent,
    required super.child,
  });

  final double hitExtent;

  @override
  _RenderExpandedHorizontalHitBox createRenderObject(BuildContext context) =>
      _RenderExpandedHorizontalHitBox(hitExtent: hitExtent);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderExpandedHorizontalHitBox renderObject,
  ) {
    renderObject.hitExtent = hitExtent;
  }
}

class _RenderExpandedHorizontalHitBox extends RenderProxyBox {
  _RenderExpandedHorizontalHitBox({required double hitExtent})
    : _hitExtent = hitExtent;

  double _hitExtent;
  set hitExtent(double value) {
    if (_hitExtent == value) return;
    _hitExtent = value;
  }

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    final extra = math.max(0.0, (_hitExtent - size.width) / 2.0);
    if (position.dx < -extra ||
        position.dx > size.width + extra ||
        position.dy < 0.0 ||
        position.dy > size.height) {
      return false;
    }
    final maxX = math.max(0.0, size.width - 0.01);
    final clamped = Offset(position.dx.clamp(0.0, maxX), position.dy);
    if (hitTestChildren(result, position: clamped) || hitTestSelf(clamped)) {
      result.add(BoxHitTestEntry(this, clamped));
      return true;
    }
    return false;
  }
}
