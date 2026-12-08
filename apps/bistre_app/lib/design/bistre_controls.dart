import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/physics.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'bistre_theme.dart';
import 'ink_primitives.dart';
import 'label_control_layout.dart';
import 'press_feedback.dart';
import 'scroll_edge_fade.dart';

/// Responsive horizontal page padding for settings views: `16 dp` on phones (`< 720 dp`) so
/// segmented controls and input rows keep generous breathing room, `28 dp` on desktop.
EdgeInsetsDirectional settingsPagePadding(
  BuildContext context, {
  double top = 22,
  double bottom = 36,
}) {
  final horizontal = MediaQuery.sizeOf(context).width < 720 ? 16.0 : 28.0;
  return EdgeInsetsDirectional.fromSTEB(horizontal, top, horizontal, bottom);
}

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
  static final SpringDescription _thumbSpring =
      SpringDescription.withDampingRatio(mass: 1, stiffness: 520);
  static const Tolerance _tolerance = Tolerance(
    distance: 0.002,
    velocity: 0.02,
  );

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
              _thumbSpring,
              _animFrac.value,
              target,
              _animFrac.velocity,
              tolerance: _tolerance,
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
      widget.onChanged(next);
    }
    return next;
  }

  double? _lastDraggedValue;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final isRtl = Directionality.of(context) == TextDirection.rtl;

    return Semantics(
      slider: true,
      label: widget.semanticsLabel,
      value:
          widget.valueLabel ??
          widget.value.toStringAsFixed(widget.step < 1 ? 2 : 0),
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
              const thumbSize = 16.0;
              final usableW = (trackW - thumbSize).clamp(0.0, double.infinity);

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
                  child: AnimatedBuilder(
                    animation: _animFrac,
                    builder: (context, _) {
                      final fraction = (_dragFraction ?? _animFrac.value).clamp(
                        0.0,
                        1.0,
                      );
                      // The thumb starts at the start edge (the right one in RTL).
                      final thumbOffset =
                          (isRtl ? -fraction : fraction) * usableW;
                      final thumbScale = _dragging
                          ? 1.15
                          : (_hovered || _focused ? 1.08 : 1.0);

                      return Stack(
                        alignment: AlignmentDirectional.centerStart,
                        children: [
                          SizedBox(
                            height: 4,
                            width: trackW,
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                color: theme.bgSurface,
                                borderRadius: BorderRadius.circular(999),
                                border: Border.all(
                                  color: theme.borderHairline,
                                  width: 0.5,
                                ),
                              ),
                            ),
                          ),
                          if (!widget.unset)
                            Align(
                              alignment: AlignmentDirectional.centerStart,
                              child: FractionallySizedBox(
                                widthFactor: fraction,
                                child: SizedBox(
                                  height: 4,
                                  child: DecoratedBox(
                                    decoration: BoxDecoration(
                                      color: theme.accentBrass,
                                      borderRadius: BorderRadius.circular(999),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          Transform.translate(
                            offset: Offset(thumbOffset, 0),
                            child: Transform.scale(
                              scale: thumbScale,
                              child: SizedBox.square(
                                dimension: thumbSize,
                                child: DecoratedBox(
                                  decoration: BoxDecoration(
                                    color: widget.unset
                                        ? theme.bgCanvas
                                        : theme.bgElevated,
                                    shape: BoxShape.circle,
                                    border: Border.all(
                                      color: _focused || _dragging || _hovered
                                          ? theme.accentBrass
                                          : widget.unset
                                          ? theme.inkMuted
                                          : theme.inkSecondary,
                                      width: _focused || _dragging ? 2.2 : 1.6,
                                    ),
                                    boxShadow: widget.unset
                                        ? null
                                        : theme.cardShadow,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      );
                    },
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
              if (enabled) widget.onChanged(!widget.value);
              return null;
            },
          ),
        },
        child: MouseRegion(
          cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: enabled ? () => widget.onChanged(!widget.value) : null,
            child: SizedBox(
              width: 42,
              height: 24,
              child: EaseDecoration(
                decoration: BoxDecoration(
                  color: !enabled
                      ? theme.bgSurface.withValues(alpha: 0.5)
                      : (widget.value ? theme.accentWax : theme.bgSurface),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(
                    color: _focused
                        ? theme.accentBrass
                        : (widget.value
                              ? theme.accentWax
                              : theme.borderHairline),
                    width: _focused ? 2 : 1,
                  ),
                ),
                child: Padding(
                  padding: const EdgeInsetsDirectional.all(2),
                  child: AnimatedBuilder(
                    animation: _ctrl,
                    builder: (context, child) {
                      final t = BistreMotion.easeOut.transform(_ctrl.value);
                      final dx = (isRtl ? -1.0 : 1.0) * (t * 18.0);
                      return Align(
                        alignment: AlignmentDirectional.centerStart,
                        child: Transform.translate(
                          offset: Offset(dx, 0),
                          child: child,
                        ),
                      );
                    },
                    child: SizedBox.square(
                      dimension: 18,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: widget.value
                              ? theme.onAccentWax
                              : theme.bgElevated,
                          shape: BoxShape.circle,
                          boxShadow: theme.cardShadow,
                        ),
                      ),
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

  double _measureTileWidth(
    BistreSegmentedOption<T> opt,
    TextStyle style,
    TextScaler scaler,
    TextDirection dir,
  ) {
    final tp = TextPainter(
      text: TextSpan(text: opt.label, style: style),
      maxLines: 1,
      textDirection: dir,
      textScaler: scaler,
    )..layout();
    final leadingW = opt.leading != null ? 20.0 : 0.0;
    return tp.width + leadingW + (_tilePadH * 2) + 2.0;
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

class _SegmentTile<T> extends StatefulWidget {
  const _SegmentTile({
    required this.option,
    required this.selected,
    required this.onTap,
  });

  final BistreSegmentedOption<T> option;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_SegmentTile<T>> createState() => _SegmentTileState<T>();
}

class _SegmentTileState<T> extends State<_SegmentTile<T>> {
  bool _hovered = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return Semantics(
      button: true,
      selected: widget.selected,
      label: widget.option.label,
      child: FocusableActionDetector(
        onShowHoverHighlight: (v) => setState(() => _hovered = v),
        onShowFocusHighlight: (v) => setState(() => _focused = v),
        shortcuts: const <ShortcutActivator, Intent>{
          SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
        },
        actions: <Type, Action<Intent>>{
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              widget.onTap();
              return null;
            },
          ),
        },
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: widget.selected
                    ? theme.bgElevated
                    : (_hovered ? theme.hoverTint : null),
                borderRadius: BorderRadius.circular(6),
                border: _focused
                    ? Border.all(color: theme.accentBrass, width: 1.5)
                    : null,
                boxShadow: widget.selected ? theme.cardShadow : null,
              ),
              child: Padding(
                padding: const EdgeInsetsDirectional.symmetric(
                  horizontal: 9,
                  vertical: 6,
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    if (widget.option.leading != null) ...[
                      widget.option.leading!,
                      const SizedBox(width: 5),
                    ],
                    Flexible(
                      child: InkText(
                        widget.option.label,
                        role: InkTextRole.captionMeta,
                        color: widget.selected
                            ? theme.inkPrimary
                            : theme.inkSecondary,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Spacious vertical settings card & section header enforcing consistent Studio Atelier rhythm.
class BistreSettingsSection extends StatelessWidget {
  const BistreSettingsSection({
    super.key,
    this.title = '',
    this.subtitle,
    required this.children,
  });

  /// Empty when the page title above already names the card (no heading repeats it).
  final String title;
  final String? subtitle;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return RepaintBoundary(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (title.isNotEmpty) ...[
            InkText(title, role: InkTextRole.titleMedium),
            if (subtitle != null && subtitle!.isNotEmpty) ...[
              const SizedBox(height: 3),
              InkText(
                subtitle!,
                role: InkTextRole.captionMeta,
                color: theme.inkMuted,
              ),
            ],
            const SizedBox(height: BistreSpacing.s12),
          ],
          FolioSurface(
            tone: FolioTone.elevated,
            padding: EdgeInsetsDirectional.zero,
            borderRadius: 12,
            boxShadow: theme.cardShadow,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(11),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var i = 0; i < children.length; i++) ...[
                    if (i > 0) const FolioDivider(),
                    children[i],
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Clean standardized row inside a `BistreSettingsSection`.
class BistreSettingRow extends StatelessWidget {
  const BistreSettingRow({
    super.key,
    required this.label,
    this.description,
    this.trailing,
    this.bottom,
    this.forceStacked,
  });

  final String label;
  final String? description;
  final Widget? trailing;
  final Widget? bottom;

  /// Overrides per-row inline/stacked auto-detection so sibling rows align as one column.
  final bool? forceStacked;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return Padding(
      padding: const EdgeInsetsDirectional.symmetric(
        horizontal: BistreSpacing.s16,
        vertical: 14,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // The control stays on its label's row whenever its real width fits beside a
          // readable label (a switch, a compact picker, a short button), on a phone and at
          // 200% text alike; only a control too wide for that drops below the label.
          Builder(
            builder: (context) {
              final labels = Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  InkText(
                    label,
                    role: InkTextRole.bodyCompact,
                    color: theme.inkPrimary,
                  ),
                  if (description != null && description!.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    InkText(
                      description!,
                      role: InkTextRole.captionMeta,
                      color: theme.inkMuted,
                    ),
                  ],
                ],
              );
              if (trailing == null) return labels;
              return LabelControlLayout(
                label: labels,
                control: trailing!,
                forceStacked: forceStacked,
              );
            },
          ),
          if (bottom != null) ...[
            const SizedBox(height: BistreSpacing.s12),
            bottom!,
          ],
        ],
      ),
    );
  }
}
