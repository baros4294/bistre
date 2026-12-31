import 'dart:async';

import 'package:flutter/physics.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../primitives/tap_target_expander.dart' show AdaptiveTapTarget;
import '../theme/bistre_decorations.dart';
import '../theme/bistre_theme.dart';
import 'bistre_focus_ring.dart';
import 'bistre_haptics.dart';

export 'bistre_action_row.dart';
export 'bistre_interactive.dart';
export 'bistre_scrollbar.dart';
export 'bistre_search_field.dart';
export 'bistre_segmented_control.dart';
export 'bistre_settings_section.dart';
export 'bistre_status_mark.dart';
export 'bistre_switch.dart';
export 'bistre_two_press_confirm.dart';

/// Pure `package:flutter/widgets.dart` smooth VSYNC slider with keyboard support,
/// RTL-aware fill, critically damped thumb glide, visible brass focus ring, and zero layout animations.
class BistreSlider extends StatefulWidget {
  const BistreSlider({
    super.key,
    required this.value,
    required this.min,
    required this.max,
    required this.onChanged,
    required this.semanticsLabel,
    this.step = 1.0,
    this.onChangeEnd,
    this.reduceMotionOverride = false,
    this.unset = false,
    this.valueLabel,
    this.valueLabelBuilder,
  });

  final double value, min, max, step;
  final bool unset, reduceMotionOverride;
  final String? valueLabel;
  final String Function(double)? valueLabelBuilder;
  final ValueChanged<double> onChanged;
  final ValueChanged<double>? onChangeEnd;
  final String semanticsLabel;

  @override
  State<BistreSlider> createState() => _BistreSliderState();
}

class _BistreSliderState extends State<BistreSlider>
    with TickerProviderStateMixin {
  late final AnimationController _animFrac;
  late final AnimationController _thumbScaleCtrl;
  bool _focused = false, _hovered = false, _dragging = false;
  double? _dragFraction;
  int _animGen = 0;

  double _fractionFor(double v) {
    final span = (widget.max - widget.min).abs();
    return span > 0 ? ((v - widget.min) / span).clamp(0.0, 1.0) : 0.0;
  }

  double get _targetThumbScale => _dragging
      ? 1.15
      : (_hovered || (_focused && !BistreFocusModality.isSuppressed)
            ? 1.08
            : 1.0);

  void _syncThumbScale() {
    final target = _targetThumbScale;
    if ((_thumbScaleCtrl.value - target).abs() < 0.001) return;
    if (_reduceMotion) {
      _thumbScaleCtrl
        ..stop()
        ..value = target;
      return;
    }
    unawaited(
      _thumbScaleCtrl.animateTo(
        target,
        duration: BistreMotion.hover,
        curve: BistreMotion.easeOut,
      ),
    );
  }

  @override
  void initState() {
    super.initState();
    BistreFocusModality.ensureInitialized();
    _animFrac = AnimationController.unbounded(
      vsync: this,
      value: _fractionFor(widget.value),
    );
    _thumbScaleCtrl = AnimationController(
      vsync: this,
      lowerBound: 1.0,
      upperBound: 1.2,
      value: 1.0,
      duration: BistreMotion.hover,
    );
  }

  bool get _reduceMotion => BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: widget.reduceMotionOverride,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_reduceMotion) return;
    if (_animFrac.isAnimating) _animFrac.value = _fractionFor(widget.value);
    if (_thumbScaleCtrl.isAnimating) _thumbScaleCtrl.value = _targetThumbScale;
  }

  @override
  void didUpdateWidget(BistreSlider oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_dragging) return;
    final target = _fractionFor(widget.value);
    if ((target - _animFrac.value).abs() < 0.0005) return;
    _animateTo(target);
  }

  void _animateTo(double target) {
    final gen = ++_animGen;
    if (_reduceMotion) {
      _animFrac
        ..stop()
        ..value = target;
      return;
    }
    unawaited(
      _animFrac
          .animateWith(
            SpringSimulation(
              BistreMotion.sliderThumbSpring,
              _animFrac.value,
              target,
              _animFrac.velocity,
              tolerance: BistreMotion.springTolerance,
            ),
          )
          .then((_) {
            if (mounted && gen == _animGen) _animFrac.value = target;
          }),
    );
  }

  @override
  void dispose() {
    _animGen++;
    _animFrac.dispose();
    _thumbScaleCtrl.dispose();
    super.dispose();
  }

  double _snap(double raw) {
    final clamped = raw.clamp(widget.min, widget.max);
    if (widget.step <= 0) return clamped;
    final steps = ((clamped - widget.min) / widget.step).round();
    return (widget.min + steps * widget.step).clamp(widget.min, widget.max);
  }

  double _updateFromLocalOffset(
    double dx,
    double width,
    bool isRtl, {
    required bool dragging,
  }) {
    if (width <= 0) return widget.value;
    const inset = BistreSliderPainter.trackInset;
    final span = width - inset * 2;
    final rawFrac = span > 0
        ? ((dx - inset) / span).clamp(0.0, 1.0)
        : (dx / width).clamp(0.0, 1.0);
    final frac = isRtl ? (1.0 - rawFrac) : rawFrac;
    if (dragging) {
      _animGen++;
      _dragFraction = frac;
      _animFrac.value = frac;
    }
    final next = _snap(widget.min + frac * (widget.max - widget.min));
    if (!dragging) {
      _animateTo(_fractionFor(next));
    }
    if (widget.unset || (next - widget.value).abs() > 1e-6) {
      BistreHaptics.selection();
      widget.onChanged(next);
    }
    return next;
  }

  double? _lastDraggedValue;

  void _dragAt(double dx, double width, bool isRtl) => _lastDraggedValue =
      _updateFromLocalOffset(dx, width, isRtl, dragging: true);

  void _finishDrag({required bool commit}) {
    final target = commit ? (_lastDraggedValue ?? widget.value) : widget.value;
    _lastDraggedValue = null;
    setState(() {
      _dragging = false;
      _dragFraction = null;
    });
    _syncThumbScale();
    _animateTo(_fractionFor(target));
    if (commit) widget.onChangeEnd?.call(target);
  }

  void _commitStep(double next) {
    BistreHaptics.selection();
    _animateTo(_fractionFor(next));
    widget.onChanged(next);
    widget.onChangeEnd?.call(next);
  }

  KeyEventResult _handleKey(FocusNode node, KeyEvent event, bool isRtl) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final dir = isRtl ? -1 : 1;
    final double? next = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowRight => _snap(widget.value + dir * widget.step),
      LogicalKeyboardKey.arrowLeft => _snap(widget.value - dir * widget.step),
      LogicalKeyboardKey.arrowUp => _snap(widget.value + widget.step),
      LogicalKeyboardKey.arrowDown => _snap(widget.value - widget.step),
      LogicalKeyboardKey.pageUp => _snap(widget.value + 5 * widget.step),
      LogicalKeyboardKey.pageDown => _snap(widget.value - 5 * widget.step),
      LogicalKeyboardKey.home => widget.min,
      LogicalKeyboardKey.end => widget.max,
      _ => null,
    };
    if (next == null) return KeyEventResult.ignored;
    _commitStep(next);
    return KeyEventResult.handled;
  }

  void _setFlag(VoidCallback fn) {
    setState(fn);
    _syncThumbScale();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final isRtl = Directionality.of(context) == TextDirection.rtl;

    final decimals = widget.step < 1 ? 2 : 0;
    final incVal = _snap(widget.value + widget.step),
        decVal = _snap(widget.value - widget.step);
    String formatSemantic(double v) =>
        widget.valueLabelBuilder?.call(v) ?? v.toStringAsFixed(decimals);
    void stepTo(double target) {
      if ((target - widget.value).abs() > 1e-6 || widget.unset) {
        _commitStep(target);
      }
    }

    return AdaptiveTapTarget(
      child: Semantics(
        slider: true,
        label: widget.semanticsLabel,
        value: widget.valueLabel ?? formatSemantic(widget.value),
        increasedValue: formatSemantic(incVal),
        decreasedValue: formatSemantic(decVal),
        onIncrease: () => stepTo(incVal),
        onDecrease: () => stepTo(decVal),
        child: Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onKeyEvent: (n, e) => _handleKey(n, e, isRtl),
          child: FocusableActionDetector(
            onShowFocusHighlight: (v) => _setFlag(() => _focused = v),
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              onEnter: (_) => _setFlag(() => _hovered = true),
              onExit: (_) => _setFlag(() => _hovered = false),
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final trackW = constraints.maxWidth;

                  return Listener(
                    behavior: HitTestBehavior.translucent,
                    onPointerDown: (_) {
                      BistreFocusModality.markPointer();
                      _syncThumbScale();
                    },
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTapUp: (d) => widget.onChangeEnd?.call(
                        _updateFromLocalOffset(
                          d.localPosition.dx,
                          trackW,
                          isRtl,
                          dragging: false,
                        ),
                      ),
                      onHorizontalDragStart: (d) {
                        setState(() => _dragging = true);
                        _syncThumbScale();
                        _dragAt(d.localPosition.dx, trackW, isRtl);
                      },
                      onHorizontalDragUpdate: (d) =>
                          _dragAt(d.localPosition.dx, trackW, isRtl),
                      onHorizontalDragEnd: (_) => _finishDrag(commit: true),
                      onHorizontalDragCancel: () => _finishDrag(commit: false),
                      child: RepaintBoundary(
                        child: AnimatedBuilder(
                          animation: Listenable.merge(<Listenable>[
                            BistreFocusModality.pointerSuppressed,
                            _thumbScaleCtrl,
                          ]),
                          builder: (_, _) {
                            final showFocus =
                                _focused && !BistreFocusModality.isSuppressed;
                            final active = _hovered || _dragging;
                            return CustomPaint(
                              size: Size(trackW, 30),
                              painter: BistreSliderPainter(
                                animation: _animFrac,
                                dragFraction: _dragFraction,
                                isRtl: isRtl,
                                unset: widget.unset,
                                thumbScale: _reduceMotion
                                    ? _targetThumbScale
                                    : _thumbScaleCtrl.value,
                                trackColor: active
                                    ? BistreHsv.blendOver(
                                        theme.hoverTint,
                                        theme.bgSurface,
                                      )
                                    : theme.bgSurface,
                                trackBorder: active
                                    ? theme.inkSecondary
                                    : theme.borderControl,
                                fillColor: theme.accentBrass,
                                thumbFill: widget.unset
                                    ? theme.bgCanvas
                                    : theme.bgElevated,
                                thumbBorder: showFocus || active
                                    ? theme.accentBrass
                                    : widget.unset
                                    ? theme.inkMuted
                                    : theme.inkSecondary,
                                thumbBorderWidth: showFocus || _dragging
                                    ? 2.2
                                    : 1.6,
                                focusHaloColor: showFocus
                                    ? dualFocusHaloColor(theme)
                                    : null,
                                focusRingColor: showFocus
                                    ? calibratedFocusRingColor(theme)
                                    : null,
                              ),
                            );
                          },
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Leaf painter for [BistreSlider]; exposed for geometry tests.
@visibleForTesting
class BistreSliderPainter extends CustomPainter {
  BistreSliderPainter({
    required this.animation,
    required this.dragFraction,
    required this.isRtl,
    required this.unset,
    required this.thumbScale,
    required this.trackColor,
    required this.trackBorder,
    required this.fillColor,
    required this.thumbFill,
    required this.thumbBorder,
    required this.thumbBorderWidth,
    this.focusHaloColor,
    this.focusRingColor,
  }) : super(repaint: animation);

  static const double _thumbSize = 16.0, _trackHeight = 4.0;
  static const double _thumbInset =
      (_thumbSize / 2.0) * 1.15 + kDualFocusInnerWidth + kDualFocusOuterWidth;

  /// Horizontal track inset reserving space so the thumb's dual focus ring never clips at endpoints.
  static const double trackInset = _thumbInset - _thumbSize / 2.0;
  static final Paint _fillPaint = Paint();
  static final Paint _strokePaint = Paint()..style = PaintingStyle.stroke;

  final Animation<double> animation;
  final double? dragFraction;
  final bool isRtl, unset;
  final double thumbScale, thumbBorderWidth;
  final Color trackColor, trackBorder, fillColor, thumbFill, thumbBorder;
  final Color? focusHaloColor, focusRingColor;

  /// Horizontal center of the painted thumb inside a track of [width] logical pixels.
  double thumbCenterXForWidth(double width) {
    final fraction = (dragFraction ?? animation.value).clamp(0.0, 1.0);
    final usableW = (width - _thumbInset * 2).clamp(0.0, double.infinity);
    return isRtl
        ? width - _thumbInset - fraction * usableW
        : _thumbInset + fraction * usableW;
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final cy = size.height / 2.0, top = cy - _trackHeight / 2.0;
    const trackRadius = Radius.circular(_trackHeight / 2.0);
    final fraction = (dragFraction ?? animation.value).clamp(0.0, 1.0);
    final trackW = (size.width - trackInset * 2).clamp(0.0, double.infinity);
    RRect bar(double x, double w) => RRect.fromRectAndRadius(
      Rect.fromLTWH(x, top, w, _trackHeight),
      trackRadius,
    );
    Paint stroke(Color c, double w) => _strokePaint
      ..color = c
      ..strokeWidth = w;
    final trackRRect = bar(trackInset, trackW);
    canvas
      ..drawRRect(trackRRect, _fillPaint..color = trackColor)
      ..drawRRect(trackRRect, stroke(trackBorder, 1.0));
    if (!unset && fraction > 0) {
      final fillW = trackW * fraction;
      final fillLeft = isRtl ? trackInset + trackW - fillW : trackInset;
      canvas.drawRRect(bar(fillLeft, fillW), _fillPaint..color = fillColor);
    }

    final center = Offset(thumbCenterXForWidth(size.width), cy);
    final radius = (_thumbSize / 2.0) * thumbScale;
    if (focusHaloColor case final halo?) {
      canvas
        ..drawCircle(
          center,
          radius + kDualFocusInnerWidth + kDualFocusOuterWidth,
          _fillPaint..color = focusRingColor ?? fillColor,
        )
        ..drawCircle(
          center,
          radius + kDualFocusInnerWidth,
          _fillPaint..color = halo,
        );
    }
    canvas
      ..drawCircle(center, radius, _fillPaint..color = thumbFill)
      ..drawCircle(
        center,
        radius - thumbBorderWidth / 2.0,
        stroke(thumbBorder, thumbBorderWidth),
      );
    if (!unset) {
      canvas.drawCircle(
        center,
        (radius * 0.24).clamp(1.6, 2.4),
        _fillPaint..color = thumbBorder,
      );
    }
  }

  @override
  bool shouldRepaint(BistreSliderPainter old) =>
      old.animation != animation ||
      old.dragFraction != dragFraction ||
      old.isRtl != isRtl ||
      old.unset != unset ||
      old.thumbScale != thumbScale ||
      old.trackColor != trackColor ||
      old.trackBorder != trackBorder ||
      old.fillColor != fillColor ||
      old.thumbFill != thumbFill ||
      old.thumbBorder != thumbBorder ||
      old.thumbBorderWidth != thumbBorderWidth ||
      old.focusHaloColor != focusHaloColor ||
      old.focusRingColor != focusRingColor;
}
