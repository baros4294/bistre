import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/physics.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../layout/label_control_layout.dart';
import '../motion/scroll_edge_fade.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_theme.dart';
import 'bistre_haptics.dart';
import 'bistre_interactive.dart';

export 'bistre_interactive.dart';
export 'bistre_settings_section.dart';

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
  });

  final double value;

  /// No value is chosen here (it follows a default, or Auto): the track has no fill and
  /// the thumb is hollow, so its place says nothing; moving it chooses a value.
  final bool unset;

  /// What a screen reader hears as the value, when the number alone says the wrong thing
  /// (Default, Auto).
  final String? valueLabel;
  final double min;
  final double max;
  final double step;
  final ValueChanged<double> onChanged;
  final ValueChanged<double>? onChangeEnd;
  final String semanticsLabel;
  final bool reduceMotionOverride;

  @override
  State<BistreSlider> createState() => _BistreSliderState();
}

class _BistreSliderState extends State<BistreSlider>
    with SingleTickerProviderStateMixin {
  late final AnimationController _animFrac;
  bool _focused = false;
  bool _hovered = false;
  bool _dragging = false;
  double? _dragFraction;

  double _fractionFor(double v) {
    final span = (widget.max - widget.min).abs();
    return span > 0 ? ((v - widget.min) / span).clamp(0.0, 1.0) : 0.0;
  }

  @override
  void initState() {
    super.initState();
    _animFrac = AnimationController.unbounded(
      vsync: this,
      value: _fractionFor(widget.value),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_animFrac.isAnimating &&
        BistreMotion.shouldReduceMotion(
          context,
          reduceMotionOverride: widget.reduceMotionOverride,
        )) {
      _animFrac.value = _fractionFor(widget.value);
    }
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
    if (BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    )) {
      _animFrac.value = target;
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
          .then((_) => _animFrac.value = target),
    );
  }

  @override
  void dispose() {
    _animFrac.dispose();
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
    final rawFrac = (dx / width).clamp(0.0, 1.0);
    final frac = isRtl ? (1.0 - rawFrac) : rawFrac;
    if (dragging) {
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

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final isRtl = Directionality.of(context) == TextDirection.rtl;

    final decimals = widget.step < 1 ? 2 : 0;
    final incVal = _snap(widget.value + widget.step);
    final decVal = _snap(widget.value - widget.step);

    return Semantics(
      slider: true,
      label: widget.semanticsLabel,
      value: widget.valueLabel ?? widget.value.toStringAsFixed(decimals),
      increasedValue: incVal.toStringAsFixed(decimals),
      decreasedValue: decVal.toStringAsFixed(decimals),
      onIncrease: () {
        if ((incVal - widget.value).abs() > 1e-6 || widget.unset) {
          BistreHaptics.selection();
          _animateTo(_fractionFor(incVal));
          widget.onChanged(incVal);
          widget.onChangeEnd?.call(incVal);
        }
      },
      onDecrease: () {
        if ((decVal - widget.value).abs() > 1e-6 || widget.unset) {
          BistreHaptics.selection();
          _animateTo(_fractionFor(decVal));
          widget.onChanged(decVal);
          widget.onChangeEnd?.call(decVal);
        }
      },
      child: FocusableActionDetector(
        onShowFocusHighlight: (v) => setState(() => _focused = v),
        onShowHoverHighlight: (v) => setState(() => _hovered = v),
        shortcuts: const <ShortcutActivator, Intent>{
          SingleActivator(LogicalKeyboardKey.arrowRight): _SliderStepIntent(
            1,
            horizontal: true,
          ),
          SingleActivator(LogicalKeyboardKey.arrowLeft): _SliderStepIntent(
            -1,
            horizontal: true,
          ),
          SingleActivator(LogicalKeyboardKey.arrowUp): _SliderStepIntent(1),
          SingleActivator(LogicalKeyboardKey.arrowDown): _SliderStepIntent(-1),
        },
        actions: <Type, Action<Intent>>{
          _SliderStepIntent: CallbackAction<_SliderStepIntent>(
            onInvoke: (intent) {
              final dir = (intent.horizontal && isRtl)
                  ? -intent.delta
                  : intent.delta;
              final next = _snap(widget.value + dir * widget.step);
              BistreHaptics.selection();
              _animateTo(_fractionFor(next));
              widget.onChanged(next);
              widget.onChangeEnd?.call(next);
              return null;
            },
          ),
        },
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final trackW = constraints.maxWidth;

              return GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapDown: (d) {
                  final next = _updateFromLocalOffset(
                    d.localPosition.dx,
                    trackW,
                    isRtl,
                    dragging: false,
                  );
                  widget.onChangeEnd?.call(next);
                },
                onHorizontalDragStart: (d) {
                  setState(() => _dragging = true);
                  _lastDraggedValue = _updateFromLocalOffset(
                    d.localPosition.dx,
                    trackW,
                    isRtl,
                    dragging: true,
                  );
                },
                onHorizontalDragUpdate: (d) {
                  _lastDraggedValue = _updateFromLocalOffset(
                    d.localPosition.dx,
                    trackW,
                    isRtl,
                    dragging: true,
                  );
                },
                onHorizontalDragEnd: (_) {
                  final committed = _lastDraggedValue ?? widget.value;
                  _lastDraggedValue = null;
                  setState(() {
                    _dragging = false;
                    _dragFraction = null;
                  });
                  _animateTo(_fractionFor(committed));
                  widget.onChangeEnd?.call(committed);
                },
                onHorizontalDragCancel: () {
                  _lastDraggedValue = null;
                  setState(() {
                    _dragging = false;
                    _dragFraction = null;
                  });
                  _animateTo(_fractionFor(widget.value));
                },
                child: SizedBox(
                  height: 30,
                  width: trackW,
                  child: RepaintBoundary(
                    child: CustomPaint(
                      size: Size(trackW, 30),
                      painter: BistreSliderPainter(
                        animation: _animFrac,
                        dragFraction: _dragFraction,
                        isRtl: isRtl,
                        unset: widget.unset,
                        thumbScale: _dragging
                            ? 1.15
                            : (_hovered || _focused ? 1.08 : 1.0),
                        trackColor: theme.bgSurface,
                        trackBorder: theme.borderHairline,
                        fillColor: theme.accentBrass,
                        thumbFill: widget.unset
                            ? theme.bgCanvas
                            : theme.bgElevated,
                        thumbBorder: _focused || _dragging || _hovered
                            ? theme.accentBrass
                            : widget.unset
                            ? theme.inkMuted
                            : theme.inkSecondary,
                        thumbBorderWidth: _focused || _dragging ? 2.2 : 1.6,
                        shadow: widget.unset || theme.cardShadow.isEmpty
                            ? null
                            : theme.cardShadow.first,
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

class _SliderStepIntent extends Intent {
  const _SliderStepIntent(this.delta, {this.horizontal = false});
  final int delta;
  final bool horizontal;
}

/// Leaf painter for [BistreSlider]; exposed for geometry tests (`auto_compact_setting_test.dart`).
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
    required this.shadow,
  }) : super(repaint: animation);

  static const double _thumbSize = 16.0;
  static const double _trackHeight = 4.0;

  final Animation<double> animation;
  final double? dragFraction;
  final bool isRtl;
  final bool unset;
  final double thumbScale;
  final Color trackColor;
  final Color trackBorder;
  final Color fillColor;
  final Color thumbFill;
  final Color thumbBorder;
  final double thumbBorderWidth;
  final BoxShadow? shadow;

  /// Horizontal center of the painted thumb inside a track of [width] logical pixels.
  double thumbCenterXForWidth(double width) {
    final fraction = (dragFraction ?? animation.value).clamp(0.0, 1.0);
    final usableW = (width - _thumbSize).clamp(0.0, double.infinity);
    return isRtl
        ? width - _thumbSize / 2.0 - fraction * usableW
        : _thumbSize / 2.0 + fraction * usableW;
  }

  @override
  void paint(Canvas canvas, Size size) {
    final cy = size.height / 2.0;
    final fraction = (dragFraction ?? animation.value).clamp(0.0, 1.0);
    final trackRect = Rect.fromLTWH(
      0,
      cy - _trackHeight / 2.0,
      size.width,
      _trackHeight,
    );
    final trackRRect = RRect.fromRectAndRadius(
      trackRect,
      const Radius.circular(_trackHeight / 2.0),
    );
    canvas.drawRRect(trackRRect, Paint()..color = trackColor);
    canvas.drawRRect(
      trackRRect,
      Paint()
        ..color = trackBorder
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.5,
    );

    if (!unset && fraction > 0) {
      final fillW = size.width * fraction;
      final fillRect = isRtl
          ? Rect.fromLTWH(
              size.width - fillW,
              cy - _trackHeight / 2.0,
              fillW,
              _trackHeight,
            )
          : Rect.fromLTWH(0, cy - _trackHeight / 2.0, fillW, _trackHeight);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          fillRect,
          const Radius.circular(_trackHeight / 2.0),
        ),
        Paint()..color = fillColor,
      );
    }

    final centerX = thumbCenterXForWidth(size.width);
    final center = Offset(centerX, cy);
    final radius = (_thumbSize / 2.0) * thumbScale;
    final s = shadow;
    if (s != null) {
      canvas.drawCircle(
        center + s.offset,
        radius,
        Paint()
          ..color = s.color
          ..maskFilter = MaskFilter.blur(BlurStyle.normal, s.blurSigma),
      );
    }
    canvas.drawCircle(center, radius, Paint()..color = thumbFill);
    canvas.drawCircle(
      center,
      radius - thumbBorderWidth / 2.0,
      Paint()
        ..color = thumbBorder
        ..style = PaintingStyle.stroke
        ..strokeWidth = thumbBorderWidth,
    );
  }

  @override
  bool shouldRepaint(BistreSliderPainter old) =>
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
      old.shadow != shadow;
}

/// Pure-Widgets tactile toggle switch using GPU `Transform.translate` (zero layout animations).
class BistreSwitch extends StatefulWidget {
  const BistreSwitch({
    super.key,
    required this.value,
    required this.onChanged,
    required this.semanticsLabel,
    this.reduceMotionOverride = false,
    this.enabled = true,
  });

  final bool value;
  final ValueChanged<bool> onChanged;
  final String semanticsLabel;
  final bool reduceMotionOverride;
  final bool enabled;

  @override
  State<BistreSwitch> createState() => _BistreSwitchState();
}

class _BistreSwitchState extends State<BistreSwitch>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  bool _focused = false;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(vsync: this, value: widget.value ? 1.0 : 0.0);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_ctrl.isAnimating &&
        BistreMotion.shouldReduceMotion(
          context,
          reduceMotionOverride: widget.reduceMotionOverride,
        )) {
      _ctrl.value = widget.value ? 1.0 : 0.0;
    }
  }

  @override
  void didUpdateWidget(BistreSwitch oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.value != widget.value) {
      final dur = BistreMotion.overlayDuration(
        context,
        reduceMotionOverride: widget.reduceMotionOverride,
      );
      _ctrl
        ..duration = dur
        ..reverseDuration = BistreMotion.leaveDuration(
          context,
          reduceMotionOverride: widget.reduceMotionOverride,
        );
      if (dur == Duration.zero) {
        _ctrl.value = widget.value ? 1.0 : 0.0;
      } else {
        unawaited(widget.value ? _ctrl.forward() : _ctrl.reverse());
      }
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final isRtl = Directionality.of(context) == TextDirection.rtl;

    final enabled = widget.enabled;
    final offTrack = !enabled
        ? theme.bgSurface.withValues(alpha: 0.5)
        : theme.bgSurface;
    final onTrack = !enabled
        ? theme.bgSurface.withValues(alpha: 0.5)
        : theme.accentWax;
    final offBorder = _focused ? theme.accentBrass : theme.borderHairline;
    final onBorder = _focused ? theme.accentBrass : theme.accentWax;
    final thumbChild = SizedBox.square(
      dimension: 18,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: widget.value ? theme.onAccentWax : theme.bgElevated,
          shape: BoxShape.circle,
          boxShadow: theme.cardShadow,
        ),
      ),
    );
    return Semantics(
      toggled: widget.value,
      enabled: enabled,
      button: true,
      label: widget.semanticsLabel,
      child: FocusableActionDetector(
        enabled: enabled,
        onShowFocusHighlight: (v) => setState(() => _focused = v),
        shortcuts: const <ShortcutActivator, Intent>{
          SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
        },
        actions: <Type, Action<Intent>>{
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              if (enabled) {
                BistreHaptics.selection();
                widget.onChanged(!widget.value);
              }
              return null;
            },
          ),
        },
        child: TapTargetExpander(
          minSize: minTapTarget,
          child: MouseRegion(
            cursor: enabled
                ? SystemMouseCursors.click
                : SystemMouseCursors.basic,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: enabled
                  ? () {
                      BistreHaptics.selection();
                      widget.onChanged(!widget.value);
                    }
                  : null,
              child: SizedBox(
                width: 42,
                height: 24,
                // Single controller drives both track color and thumb translation (zero EaseDecoration overhead).
                child: AnimatedBuilder(
                  animation: _ctrl,
                  child: thumbChild,
                  builder: (context, child) {
                    final t = BistreMotion.easeOut.transform(_ctrl.value);
                    final dx = (isRtl ? -1.0 : 1.0) * (t * 18.0);
                    return DecoratedBox(
                      decoration: BoxDecoration(
                        color: BistreHsv.lerpColor(offTrack, onTrack, t),
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(
                          color: BistreHsv.lerpColor(offBorder, onBorder, t),
                          width: _focused ? 2 : 1,
                        ),
                      ),
                      child: Padding(
                        padding: const EdgeInsetsDirectional.all(2),
                        child: Align(
                          alignment: AlignmentDirectional.centerStart,
                          child: Transform.translate(
                            offset: Offset(dx, 0),
                            child: child,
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
      ),
    );
  }
}

/// Compact segmented control strictly for 2–3 short mutually exclusive choices.
class BistreSegmentedOption<T> {
  const BistreSegmentedOption({
    required this.value,
    required this.label,
    this.leading,
  });

  final T value;
  final String label;
  final Widget? leading;
}

class BistreSegmentedControl<T> extends StatelessWidget {
  const BistreSegmentedControl({
    super.key,
    required this.options,
    required this.selected,
    required this.onSelected,
    this.expand = false,
  });

  final List<BistreSegmentedOption<T>> options;
  final T selected;
  final ValueChanged<T> onSelected;
  final bool expand;

  static const double _tilePadH = 9.0;
  static const double _tileGap = 2.0;
  static const int _kMaxWidthCacheEntries = 64;
  static final Map<Object, double> _widthCache = <Object, double>{};

  double _measureTileWidth(
    BistreSegmentedOption<T> opt,
    TextStyle style,
    TextScaler scaler,
    TextDirection dir,
  ) {
    final hasLeading = opt.leading != null;
    final key = (
      opt.label,
      style.fontFamily,
      style.fontSize,
      scaler.scale(100),
      dir,
      hasLeading,
    );
    final cached = _widthCache[key];
    if (cached != null) return cached;
    final tp = TextPainter(
      text: TextSpan(text: opt.label, style: style),
      maxLines: 1,
      textDirection: dir,
      textScaler: scaler,
    )..layout();
    final leadingW = hasLeading ? 20.0 : 0.0;
    final width = tp.width + leadingW + (_tilePadH * 2) + 2.0;
    if (_widthCache.length >= _kMaxWidthCacheEntries) {
      _widthCache.remove(_widthCache.keys.first);
    }
    _widthCache[key] = width;
    return width;
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final dir = Directionality.of(context);
    final scaler = MediaQuery.textScalerOf(context);
    final style = BistreTypography.captionMeta(
      theme.inkPrimary,
      config: theme.typography,
    );
    final naturalWidths = <double>[
      for (final opt in options) _measureTileWidth(opt, style, scaler, dir),
    ];
    final totalNeeded =
        naturalWidths.fold<double>(0.0, (a, b) => a + b) +
        (options.length > 1 ? (options.length - 1) * _tileGap : 0.0) +
        8.0;

    return _IntrinsicHintBox(
      intrinsicWidth: totalNeeded,
      intrinsicHeight: 38.0,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final avail = constraints.maxWidth.isFinite
              ? constraints.maxWidth
              : double.infinity;
          final fitsSingleRow = totalNeeded <= avail;

          Widget content;
          if (fitsSingleRow) {
            content = Row(
              mainAxisSize: expand ? MainAxisSize.max : MainAxisSize.min,
              children: [
                for (var i = 0; i < options.length; i++) ...[
                  if (i > 0) const SizedBox(width: _tileGap),
                  if (expand)
                    Expanded(
                      flex: naturalWidths[i].ceil().clamp(1, 10000),
                      child: _SegmentTile<T>(
                        option: options[i],
                        selected: options[i].value == selected,
                        onTap: () => onSelected(options[i].value),
                      ),
                    )
                  else
                    _SegmentTile<T>(
                      option: options[i],
                      selected: options[i].value == selected,
                      onTap: () => onSelected(options[i].value),
                    ),
                ],
              ],
            );
          } else if (options.length <= 4) {
            // Multi-row balanced wrap so 2-4 options (e.g. Tool access on 360dp phone or
            // 200% text) stay 100% readable with zero ellipsis truncation.
            content = Wrap(
              spacing: 4,
              runSpacing: 4,
              children: [
                for (final opt in options)
                  _SegmentTile<T>(
                    option: opt,
                    selected: opt.value == selected,
                    onTap: () => onSelected(opt.value),
                  ),
              ],
            );
          } else {
            // 5+ options scroll cleanly in a single horizontal strip with edge fade.
            content = ScrollEdgeFade(
              axis: Axis.horizontal,
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (var i = 0; i < options.length; i++) ...[
                      if (i > 0) const SizedBox(width: _tileGap),
                      _SegmentTile<T>(
                        option: options[i],
                        selected: options[i].value == selected,
                        onTap: () => onSelected(options[i].value),
                      ),
                    ],
                  ],
                ),
              ),
            );
          }

          return DecoratedBox(
            decoration: BoxDecoration(
              color: theme.bgSurface,
              borderRadius: BorderRadius.circular(9),
              border: Border.all(color: theme.borderHairline),
            ),
            child: Padding(
              padding: const EdgeInsetsDirectional.all(3),
              child: content,
            ),
          );
        },
      ),
    );
  }
}

/// Supplies pre-measured intrinsic dimensions for a [LayoutBuilder] child so parents such as
/// [LabelControlLayout] can query intrinsic width without triggering Flutter's `LayoutBuilder`
/// intrinsic-dimension assertion.
class _IntrinsicHintBox extends SingleChildRenderObjectWidget {
  const _IntrinsicHintBox({
    required this.intrinsicWidth,
    required this.intrinsicHeight,
    required super.child,
  });

  final double intrinsicWidth;
  final double intrinsicHeight;

  @override
  _RenderIntrinsicHintBox createRenderObject(BuildContext context) =>
      _RenderIntrinsicHintBox(
        intrinsicWidth: intrinsicWidth,
        intrinsicHeight: intrinsicHeight,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderIntrinsicHintBox renderObject,
  ) {
    renderObject
      ..intrinsicWidth = intrinsicWidth
      ..intrinsicHeight = intrinsicHeight;
  }
}

class _RenderIntrinsicHintBox extends RenderProxyBox {
  _RenderIntrinsicHintBox({
    required double intrinsicWidth,
    required double intrinsicHeight,
  }) : _intrinsicWidth = intrinsicWidth,
       _intrinsicHeight = intrinsicHeight;

  double _intrinsicWidth;
  set intrinsicWidth(double v) {
    if (_intrinsicWidth == v) return;
    _intrinsicWidth = v;
    markNeedsLayout();
  }

  double _intrinsicHeight;
  set intrinsicHeight(double v) {
    if (_intrinsicHeight == v) return;
    _intrinsicHeight = v;
    markNeedsLayout();
  }

  @override
  double computeMinIntrinsicWidth(double height) =>
      math.min(_intrinsicWidth, 120.0);

  @override
  double computeMaxIntrinsicWidth(double height) => _intrinsicWidth;

  @override
  double computeMinIntrinsicHeight(double width) => _intrinsicHeight;

  @override
  double computeMaxIntrinsicHeight(double width) => _intrinsicHeight;

  @override
  Size computeDryLayout(BoxConstraints constraints) =>
      constraints.constrain(Size(_intrinsicWidth, _intrinsicHeight));
}

class _SegmentTile<T> extends StatelessWidget {
  const _SegmentTile({
    required this.option,
    required this.selected,
    required this.onTap,
  });

  final BistreSegmentedOption<T> option;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return BistreInteractive(
      onTap: () {
        BistreHaptics.selection();
        onTap();
      },
      selected: selected,
      semanticsLabel: option.label,
      pressScale: 1.0,
      builder: (context, hovered, focused) => DecoratedBox(
        decoration: BoxDecoration(
          color: selected
              ? theme.bgElevated
              : (hovered ? theme.hoverTint : null),
          borderRadius: BistreRadius.chip,
          border: focused
              ? Border.all(color: theme.accentBrass, width: 1.5)
              : null,
          boxShadow: selected ? theme.cardShadow : null,
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 32),
          child: Padding(
            padding: const EdgeInsetsDirectional.symmetric(
              horizontal: 9,
              vertical: 6,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (option.leading != null) ...[
                  option.leading!,
                  const SizedBox(width: 5),
                ],
                Flexible(
                  child: InkText(
                    option.label,
                    role: InkTextRole.captionMeta,
                    color: selected ? theme.inkPrimary : theme.inkSecondary,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
