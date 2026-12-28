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
import '../theme/bistre_decorations.dart';
import '../theme/bistre_theme.dart';
import 'bistre_haptics.dart';
import 'bistre_interactive.dart';

/// Compact segmented control strictly for 2-3 short mutually exclusive choices.
class BistreSegmentedOption<T> {
  const BistreSegmentedOption({
    this.key,
    required this.value,
    required this.label,
    this.leading,
    this.enabled = true,
  });

  final Key? key;
  final T value;
  final String label;
  final Widget? leading;
  final bool enabled;
}

class BistreSegmentedControl<T> extends StatefulWidget {
  const BistreSegmentedControl({
    super.key,
    required this.options,
    required this.selected,
    required this.onSelected,
    this.expand = false,
    this.reduceMotionOverride = false,
    this.semanticsLabel,
  });

  final List<BistreSegmentedOption<T>> options;
  final T selected;
  final ValueChanged<T> onSelected;
  final bool expand, reduceMotionOverride;
  final String? semanticsLabel;

  static const double _tilePadH = 9.0, _compactPadH = 5.0, _tileGap = 2.0;
  static final Map<Object, double> _widthCache = {};

  /// Clears cached segment widths (e.g. after dynamic font loading in tests).
  static void debugClearWidthCache() => _widthCache.clear();

  @override
  State<BistreSegmentedControl<T>> createState() =>
      _BistreSegmentedControlState<T>();
}

class _BistreSegmentedControlState<T> extends State<BistreSegmentedControl<T>>
    with SingleTickerProviderStateMixin {
  final GlobalKey _rowKey = GlobalKey();
  final List<GlobalKey> _tileKeys = <GlobalKey>[];
  final List<FocusNode> _tileFocus = <FocusNode>[];
  AnimationController? _pillAnim;
  Rect? _fromRect, _toRect;
  bool _gliding = false;

  void _syncTileKeys() {
    while (_tileKeys.length < widget.options.length) {
      _tileKeys.add(GlobalKey());
      _tileFocus.add(FocusNode(debugLabel: 'segment_${_tileFocus.length}'));
    }
    while (_tileKeys.length > widget.options.length) {
      _tileKeys.removeLast();
      _tileFocus.removeLast().dispose();
    }
  }

  KeyEventResult _handleSegmentKey(BuildContext context, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final cur = _tileFocus.indexWhere((n) => n.hasFocus);
    if (cur < 0) return KeyEventResult.ignored;
    final rtl = Directionality.of(context) == TextDirection.rtl;
    final key = event.logicalKey;
    int? target;
    if (key == LogicalKeyboardKey.home) {
      target = widget.options.indexWhere((o) => o.enabled);
    } else if (key == LogicalKeyboardKey.end) {
      target = widget.options.lastIndexWhere((o) => o.enabled);
    } else if (key == LogicalKeyboardKey.arrowRight ||
        key == LogicalKeyboardKey.arrowLeft) {
      final delta = (key == LogicalKeyboardKey.arrowRight) != rtl ? 1 : -1;
      for (var step = 1; step <= widget.options.length; step++) {
        final idx =
            (cur + delta * step + widget.options.length) %
            widget.options.length;
        if (widget.options[idx].enabled) {
          target = idx;
          break;
        }
      }
    }
    if (target == null || target < 0 || target >= _tileFocus.length) {
      return KeyEventResult.ignored;
    }
    _tileFocus[target].requestFocus();
    final opt = widget.options[target];
    if (opt.value != widget.selected) {
      BistreHaptics.selection();
      widget.onSelected(opt.value);
    }
    return KeyEventResult.handled;
  }

  Rect? _measureRect(int index) {
    if (index < 0 || index >= _tileKeys.length) return null;
    final rowObj = _rowKey.currentContext?.findRenderObject();
    final tileObj = _tileKeys[index].currentContext?.findRenderObject();
    if (rowObj is! RenderBox ||
        tileObj is! RenderBox ||
        !rowObj.hasSize ||
        !tileObj.hasSize ||
        !rowObj.attached ||
        !tileObj.attached) {
      return null;
    }
    final origin = tileObj.localToGlobal(Offset.zero, ancestor: rowObj);
    return origin & tileObj.size;
  }

  Rect? _currentPillRect() {
    final from = _fromRect, to = _toRect, anim = _pillAnim;
    if (from == null || to == null || anim == null) return null;
    return Rect.lerp(from, to, anim.value.clamp(0.0, 1.0));
  }

  void _stopGlide() {
    _pillAnim?.stop();
    if (_gliding) {
      _gliding = false;
      _fromRect = _toRect = null;
    }
  }

  @override
  void initState() {
    super.initState();
    _syncTileKeys();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_gliding &&
        BistreMotion.shouldReduceMotion(
          context,
          reduceMotionOverride: widget.reduceMotionOverride,
        )) {
      setState(_stopGlide);
    }
  }

  @override
  void didUpdateWidget(covariant BistreSegmentedControl<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncTileKeys();
    if (oldWidget.selected == widget.selected) return;
    if (BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    )) {
      _stopGlide();
      return;
    }
    final oldIdx = oldWidget.options.indexWhere(
      (o) => o.value == oldWidget.selected,
    );
    final newIdx = widget.options.indexWhere((o) => o.value == widget.selected);
    final startRect = _gliding ? _currentPillRect() : _measureRect(oldIdx);
    final endRect = _measureRect(newIdx);
    if (startRect == null || endRect == null || startRect == endRect) {
      _stopGlide();
      return;
    }
    final ctrl = _pillAnim ??= AnimationController.unbounded(vsync: this);
    _fromRect = startRect;
    _toRect = endRect;
    _gliding = true;
    ctrl.value = 0.0;
    final sim = SpringSimulation(
      BistreMotion.segmentedPillSpring,
      0.0,
      1.0,
      0.0,
      tolerance: BistreMotion.springTolerance,
    );
    unawaited(
      ctrl.animateWith(sim).then((_) {
        if (!mounted || !_gliding) return;
        setState(_stopGlide);
      }),
    );
  }

  @override
  void dispose() {
    for (final node in _tileFocus) {
      node.dispose();
    }
    _pillAnim?.dispose();
    super.dispose();
  }

  double _measureContentWidth(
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
    if (BistreSegmentedControl._widthCache[key] case final cached?) {
      return cached;
    }
    final width =
        measureSingleLineWidth(
          opt.label,
          style,
          textDirection: dir,
          textScaler: scaler,
        ) +
        (hasLeading ? 20.0 : 0.0);
    if (BistreSegmentedControl._widthCache.length >= 64) {
      BistreSegmentedControl._widthCache.remove(
        BistreSegmentedControl._widthCache.keys.first,
      );
    }
    return BistreSegmentedControl._widthCache[key] = width;
  }

  double _chromeFor(double padH, double extra) =>
      widget.options.length * (padH * 2 + extra) +
      math.max(0, widget.options.length - 1) * BistreSegmentedControl._tileGap +
      8.0;

  Widget _buildTrackRow(
    BistreThemeData theme,
    List<double> contentW,
    double padH,
    bool fitsFull,
    bool useExpand,
  ) {
    final row = KeyedSubtree(
      key: _rowKey,
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onKeyEvent: (_, e) => _handleSegmentKey(context, e),
        child: bistreRow(
          [
            for (var i = 0; i < widget.options.length; i++)
              useExpand
                  ? Expanded(
                      flex: (contentW[i] + padH * 2 + (fitsFull ? 4.0 : 0.0))
                          .ceil()
                          .clamp(1, 10000),
                      child: _tile(
                        theme,
                        widget.options[i],
                        padH,
                        _tileKeys[i],
                        _tileFocus[i],
                      ),
                    )
                  : _tile(
                      theme,
                      widget.options[i],
                      padH,
                      _tileKeys[i],
                      _tileFocus[i],
                    ),
          ],
          spacing: BistreSegmentedControl._tileGap,
          max: useExpand,
        ),
      ),
    );
    final anim = _pillAnim;
    if (!_gliding || anim == null) return row;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        Positioned.fill(
          child: IgnorePointer(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final rtl = Directionality.of(context) == TextDirection.rtl;
                return RepaintBoundary(
                  child: AnimatedBuilder(
                    animation: anim,
                    builder: (_, _) {
                      final rect = _currentPillRect();
                      if (rect == null) return const SizedBox.shrink();
                      final dx = rtl
                          ? rect.right - constraints.maxWidth
                          : rect.left;
                      return Align(
                        alignment: AlignmentDirectional.topStart,
                        child: Transform.translate(
                          offset: Offset(dx, rect.top),
                          child: SizedBox(
                            width: rect.width,
                            height: rect.height,
                            child: bistrePanel(
                              theme.bgElevated,
                              radius: const BorderRadius.all(
                                Radius.circular(8),
                              ),
                              border: theme.cardShadow.isEmpty
                                  ? theme.borderControl
                                  : (theme.isDark
                                        ? theme.borderHairline
                                        : theme.borderControl.withValues(
                                            alpha: 0,
                                          )),
                              boxShadow: theme.cardShadow,
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                );
              },
            ),
          ),
        ),
        row,
      ],
    );
  }

  Widget _buildContent(
    BuildContext context,
    BistreThemeData theme,
    List<double> contentW,
    double totalContentW,
    double avail,
  ) {
    final fitsFull =
        totalContentW + _chromeFor(BistreSegmentedControl._tilePadH, 4.0) <=
        avail;
    final compactChrome = _chromeFor(BistreSegmentedControl._compactPadH, 2.0);
    final fitScale =
        !fitsFull && totalContentW + compactChrome > avail && totalContentW > 0
        ? (widget.expand ? (avail - compactChrome) / totalContentW : 0.0)
        : 1.0;
    final padH = fitsFull
        ? BistreSegmentedControl._tilePadH
        : BistreSegmentedControl._compactPadH;
    if (fitScale < 0.70) {
      return ScrollEdgeFade.singleChild(
        axis: Axis.horizontal,
        child: _buildTrackRow(theme, contentW, padH, fitsFull, false),
      );
    }
    final inner = _buildTrackRow(
      theme,
      contentW,
      padH,
      fitsFull,
      widget.expand,
    );
    return fitScale >= 1.0
        ? inner
        : MediaQuery(
            data:
                (context.getInheritedWidgetOfExactType<MediaQuery>()?.data ??
                        const MediaQueryData())
                    .copyWith(
                      textScaler: TextScaler.linear(
                        textScaleOf(context) * fitScale,
                      ),
                    ),
            child: inner,
          );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final dir = Directionality.of(context);
    final scaler = MediaQuery.textScalerOf(context);
    final style = BistreTypography.captionMeta(
      theme.inkPrimary,
      config: theme.typography,
      isRtl: dir == TextDirection.rtl,
    ).copyWith(fontWeight: FontWeight.w600);
    final contentW = <double>[
      for (final opt in widget.options)
        _measureContentWidth(opt, style, scaler, dir),
    ];
    final totalContentW = contentW.fold<double>(0.0, (a, b) => a + b);
    return Semantics(
      container: true,
      label: widget.semanticsLabel,
      child: _IntrinsicHintBox(
        intrinsicSize: Size(
          totalContentW + _chromeFor(BistreSegmentedControl._tilePadH, 4.0),
          33.0,
        ),
        child: LayoutBuilder(
          builder: (context, constraints) => bistrePanel(
            theme.reducedEffects
                ? theme.bgSurface
                : theme.recessedSurfaceOn(theme.bgSurface, lightDepth: 0.065),
            radius: const BorderRadius.all(Radius.circular(10)),
            border: theme.reducedEffects
                ? theme.borderControl
                : theme.borderHairline.withValues(
                    alpha: theme.borderHairline.a * 0.55,
                  ),
            padding: const EdgeInsetsDirectional.all(2.5),
            child: _buildContent(
              context,
              theme,
              contentW,
              totalContentW,
              constraints.maxWidth,
            ),
          ),
        ),
      ),
    );
  }

  Widget _tile(
    BistreThemeData theme,
    BistreSegmentedOption<T> option,
    double padH,
    Key tileKey,
    FocusNode focusNode,
  ) {
    final isSelected = option.value == widget.selected;
    final showRestingPill = isSelected && !_gliding;
    final labelColor = !option.enabled
        ? theme.inkMuted
        : (isSelected ? theme.inkPrimary : theme.inkSecondary);
    return KeyedSubtree(
      key: tileKey,
      child: TapTargetExpander(
        minSize: math.max(minTapTarget, 44.0),
        child: BistreInteractive(
          key: option.key,
          focusNode: focusNode,
          enabled: option.enabled,
          onTap: option.enabled
              ? () {
                  BistreHaptics.selection();
                  widget.onSelected(option.value);
                }
              : null,
          selected: isSelected,
          inMutuallyExclusiveGroup: true,
          semanticsLabel: option.label,
          pressScale: 1.0,
          builder: (context, hovered, _) => bistrePanel(
            showRestingPill
                ? theme.bgElevated
                : (hovered && !isSelected ? theme.hoverTint : null),
            radius: const BorderRadius.all(Radius.circular(8)),
            border: showRestingPill && theme.cardShadow.isEmpty
                ? theme.borderControl
                : (showRestingPill && theme.isDark
                      ? theme.borderHairline
                      : theme.borderControl.withValues(alpha: 0)),
            boxShadow: showRestingPill ? theme.cardShadow : null,
            padding: BistreSpacing.xy(padH, 4),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              spacing: 5,
              children: [
                if (option.leading != null) option.leading!,
                InkText.caption(
                  option.label,
                  color: labelColor,
                  fontWeight: isSelected ? FontWeight.w600 : FontWeight.w500,
                  singleLine: true,
                ).flexible,
              ],
            ),
          ).constrain(minHeight: 28),
        ),
      ),
    );
  }
}

/// Supplies pre-measured intrinsic dimensions for a [LayoutBuilder] child so parents such as
/// [LabelControlLayout] can query intrinsic width without triggering Flutter's `LayoutBuilder`
/// intrinsic-dimension assertion.
class _IntrinsicHintBox extends SingleChildRenderObjectWidget {
  const _IntrinsicHintBox({required this.intrinsicSize, required super.child});

  final Size intrinsicSize;

  @override
  _RenderIntrinsicHintBox createRenderObject(BuildContext context) =>
      _RenderIntrinsicHintBox(intrinsicSize);

  @override
  void updateRenderObject(BuildContext _, _RenderIntrinsicHintBox r) =>
      r.intrinsicSize = intrinsicSize;
}

class _RenderIntrinsicHintBox extends RenderProxyBox {
  _RenderIntrinsicHintBox(this._intrinsicSize);

  Size _intrinsicSize;
  set intrinsicSize(Size v) {
    if (_intrinsicSize == v) return;
    _intrinsicSize = v;
    markNeedsLayout();
  }

  @override
  double computeMinIntrinsicWidth(double height) =>
      math.min(_intrinsicSize.width, 120.0);

  @override
  double computeMaxIntrinsicWidth(double height) => _intrinsicSize.width;

  @override
  double computeMinIntrinsicHeight(double width) => _intrinsicSize.height;

  @override
  double computeMaxIntrinsicHeight(double width) => _intrinsicSize.height;

  @override
  Size computeDryLayout(BoxConstraints constraints) =>
      constraints.constrain(_intrinsicSize);
}
