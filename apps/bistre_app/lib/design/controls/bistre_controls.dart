import 'dart:async';

import 'package:flutter/gestures.dart'
    show
        DragStartBehavior,
        GestureBinding,
        PointerDeviceKind,
        PointerScrollEvent;
import 'package:flutter/physics.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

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
    this.tickCount,
    this.valueLabel,
    this.valueLabelBuilder,
  });

  final double value, min, max, step;
  final bool unset, reduceMotionOverride;
  final int? tickCount;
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
  int _animGen = 0;
  Timer? _wheelSettleTimer;
  double? _wheelLastCommitted;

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
    _wheelSettleTimer?.cancel();
    _wheelSettleTimer = null;
    _animFrac.dispose();
    _thumbScaleCtrl.dispose();
    super.dispose();
  }

  void _cancelWheelSettle() {
    _wheelSettleTimer?.cancel();
    _wheelSettleTimer = null;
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
    const inset = BistreSliderPainter.thumbInset;
    final span = width - inset * 2;
    final rawFrac = span > 0
        ? ((dx - inset) / span).clamp(0.0, 1.0)
        : (dx / width).clamp(0.0, 1.0);
    final frac = isRtl ? (1.0 - rawFrac) : rawFrac;
    if (dragging) {
      _cancelWheelSettle();
      _animGen++;
      _animFrac
        ..stop()
        ..value = frac;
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
    setState(() => _dragging = false);
    _syncThumbScale();
    _animateTo(_fractionFor(target));
    if (commit) widget.onChangeEnd?.call(target);
  }

  static double? _sliderScrollDelta(PointerScrollEvent event) {
    final dx = event.scrollDelta.dx;
    final dy = event.scrollDelta.dy;
    if (dx != 0.0 && dx.abs() >= dy.abs()) return dx;
    final shiftMouse =
        HardwareKeyboard.instance.isShiftPressed &&
        event.kind == PointerDeviceKind.mouse;
    return shiftMouse && dy != 0.0 ? dy : null;
  }

  void _handleWheelScroll(PointerScrollEvent event, double trackW, bool isRtl) {
    final raw = _sliderScrollDelta(event);
    if (raw == null) return;
    final span = trackW - BistreSliderPainter.thumbInset * 2;
    if (span <= 0) return;
    final dir = isRtl ? -1.0 : 1.0;
    final isDiscreteMouse =
        event.kind == PointerDeviceKind.mouse && raw.abs() >= 12.0;
    GestureBinding.instance.pointerSignalResolver.register(event, (_) {
      if (!mounted) return;
      if (isDiscreteMouse) {
        _cancelWheelSettle();
        final stepDelta = raw.sign * dir * widget.step;
        final next = _snap(widget.value + stepDelta);
        if (widget.unset || (next - widget.value).abs() > 1e-6) {
          _commitStep(next);
        }
        return;
      }
      _animGen++;
      final nextFrac = (_animFrac.value + (raw * dir) / span).clamp(0.0, 1.0);
      _animFrac
        ..stop()
        ..value = nextFrac;
      final snapped = _snap(widget.min + nextFrac * (widget.max - widget.min));
      _wheelLastCommitted = snapped;
      if (widget.unset || (snapped - widget.value).abs() > 1e-6) {
        BistreHaptics.selection();
        widget.onChanged(snapped);
      }
      _cancelWheelSettle();
      _wheelSettleTimer = Timer(const Duration(milliseconds: 110), () {
        if (!mounted || _dragging) return;
        final target = _wheelLastCommitted ?? widget.value;
        _wheelLastCommitted = null;
        _animateTo(_fractionFor(target));
        widget.onChangeEnd?.call(target);
      });
    });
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
                    onPointerSignal: (event) {
                      if (event is PointerScrollEvent) {
                        _handleWheelScroll(event, trackW, isRtl);
                      }
                    },
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      dragStartBehavior: DragStartBehavior.down,
                      onTapUp: (d) => widget.onChangeEnd?.call(
                        _updateFromLocalOffset(
                          d.localPosition.dx,
                          trackW,
                          isRtl,
                          dragging: false,
                        ),
                      ),
                      onHorizontalDragStart: (d) {
                        _cancelWheelSettle();
                        setState(() => _dragging = true);
                        _syncThumbScale();
                        _dragAt(d.localPosition.dx, trackW, isRtl);
                      },
                      onHorizontalDragUpdate: (d) =>
                          _dragAt(d.localPosition.dx, trackW, isRtl),
                      onHorizontalDragEnd: (_) => _finishDrag(commit: true),
                      onHorizontalDragCancel: () => _finishDrag(commit: false),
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
                                  : (theme.reducedEffects
                                        ? theme.borderControl
                                        : folioBorderColor(theme)),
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
                              isDark: theme.isDark,
                              reducedEffects: theme.reducedEffects,
                              tickCount: widget.tickCount,
                            ),
                          );
                        },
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
    this.isDark = false,
    this.reducedEffects = false,
    this.tickCount,
  }) : super(repaint: animation);

  static const double _thumbSize = 19.0, _trackHeight = 6.5;

  /// Horizontal thumb center inset reserving room for the dual focus ring at endpoints.
  static const double thumbInset =
      (_thumbSize / 2.0) * 1.15 + kDualFocusInnerWidth + kDualFocusOuterWidth;

  /// Horizontal track inset reserving space so the thumb's dual focus ring never clips at endpoints.
  static const double trackInset = thumbInset - _thumbSize / 2.0;
  static final Paint _fillPaint = Paint();
  static final Paint _strokePaint = Paint()..style = PaintingStyle.stroke;

  final Animation<double> animation;
  final bool isRtl, unset, isDark, reducedEffects;
  final double thumbScale, thumbBorderWidth;
  final Color trackColor, trackBorder, fillColor, thumbFill, thumbBorder;
  final Color? focusHaloColor, focusRingColor;
  final int? tickCount;

  /// Horizontal center of the painted thumb inside a track of [width] logical pixels.
  double thumbCenterXForWidth(double width) {
    final fraction = animation.value.clamp(0.0, 1.0);
    final usableW = (width - thumbInset * 2).clamp(0.0, double.infinity);
    return isRtl
        ? width - thumbInset - fraction * usableW
        : thumbInset + fraction * usableW;
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final cy = size.height / 2.0, top = cy - _trackHeight / 2.0;
    const trackRadius = Radius.circular(_trackHeight / 2.0);
    final fraction = animation.value.clamp(0.0, 1.0);
    final trackW = (size.width - trackInset * 2).clamp(0.0, double.infinity);
    RRect bar(double x, double w) => RRect.fromRectAndRadius(
      Rect.fromLTWH(x, top, w, _trackHeight),
      trackRadius,
    );
    Paint stroke(Color c, double w) => _strokePaint
      ..color = c
      ..strokeWidth = w;
    final trackRRect = bar(trackInset, trackW);
    if (!reducedEffects) {
      // Lower bright specular catch-lip beneath the carved slider groove.
      canvas.drawRRect(
        trackRRect.shift(const Offset(0, 0.9)),
        stroke(
          (isDark ? const Color(0xFFF3D9B1) : const Color(0xFFFFFFFF))
              .withValues(alpha: isDark ? 0.14 : 0.85),
          0.95,
        ),
      );
      final grooveRect = Rect.fromLTWH(trackInset, top, trackW, _trackHeight);
      final groovePaint = Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: <Color>[
            Color.lerp(
              trackColor,
              isDark ? const Color(0xFF13100D) : const Color(0xFF3E2916),
              isDark ? 0.40 : 0.18,
            )!,
            trackColor,
            Color.lerp(
              trackColor,
              isDark ? const Color(0xFF3A3026) : const Color(0xFFFFFFFF),
              isDark ? 0.14 : 0.36,
            )!,
          ],
        ).createShader(grooveRect);
      canvas.drawRRect(trackRRect, groovePaint);
    } else {
      canvas.drawRRect(trackRRect, _fillPaint..color = trackColor);
    }
    canvas.drawRRect(trackRRect, stroke(trackBorder, 0.95));

    if (!unset && fraction > 0) {
      final fillW = trackW * fraction;
      final fillLeft = isRtl ? trackInset + trackW - fillW : trackInset;
      final fillRect = Rect.fromLTWH(fillLeft, top, fillW, _trackHeight);
      final fillBar = bar(fillLeft, fillW);
      if (!reducedEffects) {
        final brassFill = Paint()
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: <Color>[
              Color.lerp(fillColor, const Color(0xFFFFF4DC), 0.34)!,
              fillColor,
              Color.lerp(fillColor, const Color(0xFF3B1E08), 0.30)!,
            ],
          ).createShader(fillRect);
        canvas.drawRRect(fillBar, brassFill);
        if (fillW > 6.0) {
          canvas.drawLine(
            Offset(fillLeft + 2.5, top + 1.1),
            Offset(fillLeft + fillW - 2.5, top + 1.1),
            stroke(const Color(0xFFFFFFFF).withValues(alpha: 0.38), 0.8),
          );
        }
      } else {
        canvas.drawRRect(fillBar, _fillPaint..color = fillColor);
      }
    }

    // Horological engraved vernier calibration ticks along discrete tracks.
    final ticks = tickCount;
    if (ticks != null && ticks >= 2 && trackW > 24) {
      final tickPaint = stroke(
        (isDark ? const Color(0xFFEAD4B0) : const Color(0xFF6B533B)).withValues(
          alpha: reducedEffects ? 0.8 : 0.38,
        ),
        1.0,
      );
      final usableW = (size.width - thumbInset * 2).clamp(0.0, double.infinity);
      for (var i = 0; i < ticks; i++) {
        final tf = i / (ticks - 1);
        final tx = isRtl
            ? size.width - thumbInset - tf * usableW
            : thumbInset + tf * usableW;
        final major = i == 0 || i == ticks - 1 || i == ticks ~/ 2;
        final tickTop = top + _trackHeight + 2.8;
        final tickBot = tickTop + (major ? 4.2 : 2.8);
        canvas.drawLine(Offset(tx, tickTop), Offset(tx, tickBot), tickPaint);
      }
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
    if (!reducedEffects) {
      final shadowInk = isDark
          ? const Color(0xFF14110E)
          : const Color(0xFF2B1608);
      final shadowRect = Rect.fromCircle(
        center: center.translate(0, 2.2),
        radius: radius + 3.0,
      );
      canvas.drawOval(
        shadowRect,
        Paint()
          ..shader = RadialGradient(
            colors: <Color>[
              shadowInk.withValues(alpha: isDark ? 0.56 : 0.28),
              shadowInk.withValues(alpha: isDark ? 0.24 : 0.12),
              shadowInk.withValues(alpha: 0.0),
            ],
            stops: const <double>[0.0, 0.58, 1.0],
          ).createShader(shadowRect),
      );
      final thumbRect = Rect.fromCircle(center: center, radius: radius);
      final domeStops = isDark
          ? <Color>[
              const Color(0xFFFFF7E8),
              Color.lerp(const Color(0xFFE7D4B6), fillColor, 0.14)!,
              BistreHsv.shiftOklchLightness(
                Color.lerp(const Color(0xFFB5966C), fillColor, 0.18)!,
                -0.06,
              ),
            ]
          : <Color>[
              const Color(0xFFFFFFFF),
              BistreHsv.shiftOklchLightness(thumbFill, -0.02),
              BistreHsv.shiftOklchLightness(thumbFill, -0.14),
            ];
      canvas.drawCircle(
        center,
        radius,
        Paint()
          ..shader = RadialGradient(
            center: const Alignment(-0.30, -0.34),
            radius: 0.94,
            colors: domeStops,
          ).createShader(thumbRect),
      );
      canvas.drawCircle(
        center,
        radius - 1.4,
        stroke(
          const Color(0xFFFFFFFF).withValues(alpha: isDark ? 0.34 : 0.85),
          0.85,
        ),
      );
    } else {
      canvas.drawCircle(center, radius, _fillPaint..color = thumbFill);
    }
    canvas.drawCircle(
      center,
      radius - thumbBorderWidth / 2.0,
      stroke(thumbBorder, reducedEffects ? thumbBorderWidth : 1.05),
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
      old.isRtl != isRtl ||
      old.unset != unset ||
      old.isDark != isDark ||
      old.reducedEffects != reducedEffects ||
      old.thumbScale != thumbScale ||
      old.trackColor != trackColor ||
      old.trackBorder != trackBorder ||
      old.fillColor != fillColor ||
      old.thumbFill != thumbFill ||
      old.thumbBorder != thumbBorder ||
      old.thumbBorderWidth != thumbBorderWidth ||
      old.focusHaloColor != focusHaloColor ||
      old.focusRingColor != focusRingColor ||
      old.tickCount != tickCount;
}
