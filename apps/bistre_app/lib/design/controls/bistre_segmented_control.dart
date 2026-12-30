import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/physics.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../platform/host_memory.dart' show BoundedByteLruCache;
import '../layout/label_control_layout.dart';
import '../motion/scroll_edge_fade.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_decorations.dart';
import '../theme/bistre_theme.dart';
import 'bistre_haptics.dart';
import 'bistre_interactive.dart';
import 'bistre_keyboard_listbox.dart';
import 'press_feedback.dart';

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

const double _kTilePadH = 9.0, _kCompactPadH = 5.0, _kTileGap = 2.0;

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

  static final BoundedByteLruCache<Object, double> _widthCache =
      BoundedByteLruCache<Object, double>(
        name: 'segmented_width',
        maxEntries: 64,
        maxBytes: 8 * 1024,
      );

  static void debugClearWidthCache() => _widthCache.clear();

  @override
  State<BistreSegmentedControl<T>> createState() =>
      _BistreSegmentedControlState<T>();
}

class _BistreSegmentedControlState<T> extends State<BistreSegmentedControl<T>>
    with SingleTickerProviderStateMixin {
  final GlobalKey _rowKey = GlobalKey();
  final BistreRovingFocusList _focus = BistreRovingFocusList(
    debugLabelPrefix: 'segment',
  );
  AnimationController? _pillAnim;
  Rect? _fromRect, _toRect;
  bool _gliding = false;
  int? _pressedIndex;

  void _setPressed(int? index) {
    if (_pressedIndex != index && mounted)
      setState(() => _pressedIndex = index);
  }

  KeyEventResult _handleSegmentKey(BuildContext context, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final cur = _focus.focusedIndex;
    if (cur < 0) return KeyEventResult.ignored;
    final rtl = Directionality.of(context) == TextDirection.rtl;
    final key = event.logicalKey;
    final n = widget.options.length;
    int? target;
    if (key == LogicalKeyboardKey.home) {
      target = widget.options.indexWhere((o) => o.enabled);
    } else if (key == LogicalKeyboardKey.end) {
      target = widget.options.lastIndexWhere((o) => o.enabled);
    } else if (key == LogicalKeyboardKey.arrowRight ||
        key == LogicalKeyboardKey.arrowLeft) {
      final delta = (key == LogicalKeyboardKey.arrowRight) != rtl ? 1 : -1;
      for (var step = 1; step <= n; step++) {
        final idx = (cur + delta * step + n) % n;
        if (widget.options[idx].enabled) {
          target = idx;
          break;
        }
      }
    }
    if (target == null || target < 0 || target >= _focus.length) {
      return KeyEventResult.ignored;
    }
    _focus.focusNodeFor(target).requestFocus();
    final opt = widget.options[target];
    if (opt.value != widget.selected) {
      BistreHaptics.selection();
      widget.onSelected(opt.value);
    }
    return KeyEventResult.handled;
  }

  Rect? _measureRect(int index) {
    if (index < 0 || index >= _focus.length) return null;
    final rowObj = _rowKey.currentContext?.findRenderObject();
    final tileObj = _focus.keyFor(index).currentContext?.findRenderObject();
    if (rowObj is! RenderBox || tileObj is! RenderBox) return null;
    if (!rowObj.hasSize || !tileObj.hasSize) return null;
    if (!rowObj.attached || !tileObj.attached) return null;
    return tileObj.localToGlobal(Offset.zero, ancestor: rowObj) & tileObj.size;
  }

  Rect? _currentPillRect() =>
      _fromRect == null || _toRect == null || _pillAnim == null
      ? null
      : Rect.lerp(_fromRect, _toRect, _pillAnim!.value.clamp(0.0, 1.0));

  void _stopGlide() {
    _pillAnim?.stop();
    if (_gliding) _gliding = (_fromRect = _toRect = null) != null;
  }

  bool _isReduced(BuildContext context) => BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: widget.reduceMotionOverride,
  );

  @override
  void initState() {
    super.initState();
    _focus.syncCount(widget.options.length);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_gliding && _isReduced(context)) setState(_stopGlide);
  }

  @override
  void didUpdateWidget(covariant BistreSegmentedControl<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    _focus.syncCount(widget.options.length);
    if (oldWidget.selected == widget.selected) return;
    if (_isReduced(context)) return _stopGlide();
    final oldIdx = oldWidget.options.indexWhere(
      (o) => o.value == oldWidget.selected,
    );
    final newIdx = widget.options.indexWhere((o) => o.value == widget.selected);
    final startRect = _gliding ? _currentPillRect() : _measureRect(oldIdx);
    final endRect = _measureRect(newIdx);
    if (startRect == null || endRect == null || startRect == endRect) {
      return _stopGlide();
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
        if (mounted && _gliding) setState(_stopGlide);
      }),
    );
  }

  @override
  void dispose() {
    _focus.dispose();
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
    if (BistreSegmentedControl._widthCache.get(key) case final cached?) {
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
    BistreSegmentedControl._widthCache.put(key, width, bytes: 96);
    return width;
  }

  double _chromeFor(double padH, double extra) =>
      widget.options.length * (padH * 2 + extra) +
      math.max(0, widget.options.length - 1) * _kTileGap +
      8.0;

  static Color _pillBorder(BistreThemeData theme, {required bool active}) =>
      active && theme.cardShadow.isEmpty
      ? theme.borderControl
      : (active && theme.isDark
            ? theme.borderHairline
            : theme.borderControl.withValues(alpha: 0));

  Widget _buildGlidingPill(BistreThemeData theme, AnimationController anim) =>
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
                            radius: BistreRadius.control,
                            border: _pillBorder(theme, active: true),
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
      );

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
                      child: _tile(theme, widget.options[i], padH, i),
                    )
                  : _tile(theme, widget.options[i], padH, i),
          ],
          spacing: _kTileGap,
          max: useExpand,
        ),
      ),
    );
    final anim = _pillAnim;
    return !_gliding || anim == null
        ? row
        : Stack(
            clipBehavior: Clip.none,
            children: [_buildGlidingPill(theme, anim), row],
          );
  }

  Widget _buildContent(
    BuildContext context,
    BistreThemeData theme,
    List<double> contentW,
    double totalContentW,
    double avail,
  ) {
    final fitsFull = totalContentW + _chromeFor(_kTilePadH, 4.0) <= avail;
    final compactChrome = _chromeFor(_kCompactPadH, 2.0);
    final fitScale =
        !fitsFull && totalContentW + compactChrome > avail && totalContentW > 0
        ? (widget.expand ? (avail - compactChrome) / totalContentW : 0.0)
        : 1.0;
    final padH = fitsFull ? _kTilePadH : _kCompactPadH;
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
    if (fitScale >= 1.0) return inner;
    final mq =
        context.getInheritedWidgetOfExactType<MediaQuery>()?.data ??
        const MediaQueryData();
    return MediaQuery(
      data: mq.copyWith(
        textScaler: TextScaler.linear(textScaleOf(context) * fitScale),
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
      child: BistreIntrinsicHintBox(
        intrinsicSize: Size(totalContentW + _chromeFor(_kTilePadH, 4.0), 33.0),
        child: LayoutBuilder(
          builder: (context, constraints) => bistrePanel(
            theme.reducedEffects
                ? theme.bgSurface
                : theme.recessedSurfaceOn(theme.bgSurface, lightDepth: 0.065),
            radius: BistreRadius.card,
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
    int index,
  ) {
    final isSelected = option.value == widget.selected;
    final showRestingPill = isSelected && !_gliding;
    final labelColor = !option.enabled
        ? theme.inkMuted
        : (isSelected ? theme.inkPrimary : theme.inkSecondary);
    return KeyedSubtree(
      key: _focus.keyFor(index),
      child: TapTargetExpander(
        minSize: math.max(minTapTarget, 44.0),
        child: BistreInteractive(
          key: option.key,
          focusNode: _focus.focusNodeFor(index),
          enabled: option.enabled,
          insetFocusRing: true,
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
          builder: (context, hovered, _) {
            final pressed = _pressedIndex == index;
            final bg = showRestingPill
                ? oklchSurfaceState(
                    theme.bgElevated,
                    theme,
                    hovered: hovered,
                    pressed: pressed,
                  )
                : (hovered || pressed
                      ? hoverPressTint(theme, pressed: pressed)
                      : null);
            return Listener(
              onPointerDown: option.enabled ? (_) => _setPressed(index) : null,
              onPointerUp: (_) => _setPressed(null),
              onPointerCancel: (_) => _setPressed(null),
              child: EaseDecoration(
                decoration: bistreBox(
                  color: bg,
                  radius: BistreRadius.control,
                  borderColor: _pillBorder(theme, active: showRestingPill),
                  boxShadow: showRestingPill && !pressed
                      ? theme.cardShadow
                      : null,
                ),
                child: BistreSpacing.xy(padH, 4).pad(
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    mainAxisAlignment: MainAxisAlignment.center,
                    spacing: 5,
                    children: [
                      ?option.leading,
                      InkText.caption(
                        option.label,
                        color: labelColor,
                        fontWeight: isSelected
                            ? FontWeight.w600
                            : FontWeight.w500,
                        singleLine: true,
                      ).flexible,
                    ],
                  ),
                ),
              ).constrain(minHeight: 28),
            );
          },
        ),
      ),
    );
  }
}
