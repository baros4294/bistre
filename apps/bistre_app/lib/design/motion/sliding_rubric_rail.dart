import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../primitives/bistre_icons.dart';
import '../theme/bistre_decorations.dart';
import '../theme/bistre_theme.dart';
import 'bistre_motion_widgets.dart' show CriticallyDampedSpringCurve;
import 'disclosure_reveal.dart';

/// GPU-composited VSYNC chevron rotation for collapsible disclosures and pickers.
///
/// Rotates `chevronEnd` by +0.25 turns in LTR (-0.25 in RTL) when [vertical] is false,
/// or rotates `chevronDown` by 0.5 turns when [vertical] is true. Honors reduced motion
/// with instant 0 ms settle and zero `saveLayer`.
class VSyncDisclosureChevron extends StatelessWidget {
  const VSyncDisclosureChevron({
    super.key,
    required this.open,
    this.size = 16,
    this.color,
    this.vertical = false,
    this.reduceMotionOverride = false,
  });

  final bool open, vertical, reduceMotionOverride;
  final double size;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    final turns = vertical
        ? (open ? 0.5 : 0.0)
        : (open ? (isRtl ? -0.25 : 0.25) : 0.0);
    final icon = vertical ? BistreUiIcon.chevronDown : BistreUiIcon.chevronEnd;
    final glyph = icon.glyph(size, color ?? theme.inkMuted);
    final duration = BistreMotion.duration(
      context,
      BistreMotion.accordion,
      reduceMotionOverride: reduceMotionOverride,
    );
    if (duration == Duration.zero) {
      return Transform.rotate(angle: turns * 6.283185307179586, child: glyph);
    }
    return RepaintBoundary(
      child: AnimatedRotation(
        turns: turns,
        duration: duration,
        curve: CriticallyDampedSpringCurve.open,
        child: glyph,
      ),
    );
  }
}

/// GPU-composited vertical selection rail that glides a tonal highlight pill between
/// active items on a critically damped spring.
///
/// Zero idle tickers when settled; instant 0 ms settle under reduced motion; RTL-safe;
/// zero `saveLayer`.
class SlidingRubricSelectionRail<T> extends StatefulWidget {
  const SlidingRubricSelectionRail({
    super.key,
    required this.selected,
    required this.itemIds,
    required this.builder,
    this.reduceMotionOverride = false,
    this.borderRadius = BistreRadius.card,
    this.fillColor,
    this.borderColor,
    this.boxShadow,
    this.showBookmarkBar = false,
    this.barHeight = 20,
    this.barStartInset = 5,
    this.barWidth = 2.5,
    this.barColor,
    this.fullHeightBar = false,
    this.barRadius = BistreRadius.tiny,
  });

  final T? selected;
  final List<T> itemIds;
  final Widget Function(
    BuildContext context,
    Key Function(T id) keyFor,
    bool gliding,
  )
  builder;
  final bool reduceMotionOverride, fullHeightBar, showBookmarkBar;
  final BorderRadius borderRadius, barRadius;
  final Color? fillColor, borderColor, barColor;
  final List<BoxShadow>? boxShadow;
  final double barHeight, barStartInset, barWidth;

  @override
  State<SlidingRubricSelectionRail<T>> createState() =>
      _SlidingRubricSelectionRailState<T>();
}

class _SlidingRubricSelectionRailState<T>
    extends State<SlidingRubricSelectionRail<T>>
    with SingleTickerProviderStateMixin {
  final GlobalKey _railKey = GlobalKey();
  final Map<T, GlobalKey> _itemKeys = <T, GlobalKey>{};
  AnimationController? _anim;
  Rect? _fromRect, _toRect;
  bool _gliding = false;
  int _runToken = 0;

  GlobalKey _keyFor(T id) => _itemKeys.putIfAbsent(id, GlobalKey.new);

  void _pruneKeys() {
    final active = widget.itemIds.toSet();
    _itemKeys.removeWhere((k, _) => !active.contains(k));
  }

  Rect? _measureRect(T? id) {
    if (id == null) return null;
    final key = _itemKeys[id];
    if (key == null) return null;
    final railObj = _railKey.currentContext?.findRenderObject();
    final itemObj = key.currentContext?.findRenderObject();
    if (railObj is! RenderBox ||
        itemObj is! RenderBox ||
        !railObj.hasSize ||
        !itemObj.hasSize ||
        !railObj.attached ||
        !itemObj.attached ||
        !railObj.size.isFinite ||
        !itemObj.size.isFinite) {
      return null;
    }
    final origin = itemObj.localToGlobal(Offset.zero, ancestor: railObj);
    final rect = origin & itemObj.size;
    return rect.isFinite && !rect.isEmpty ? rect : null;
  }

  Rect? _currentRect() {
    final from = _fromRect, to = _toRect, anim = _anim;
    if (from == null || to == null || anim == null) return null;
    return Rect.lerp(from, to, anim.value.clamp(0.0, 1.0));
  }

  void _stopGlide() {
    _runToken++;
    _anim?.stop();
    if (_gliding) {
      _gliding = false;
      _fromRect = _toRect = null;
    }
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
  void didUpdateWidget(covariant SlidingRubricSelectionRail<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    _pruneKeys();
    if (oldWidget.selected == widget.selected) return;
    if (BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    )) {
      _stopGlide();
      return;
    }
    final startRect = _gliding
        ? _currentRect()
        : _measureRect(oldWidget.selected);
    final endRect = _measureRect(widget.selected);
    if (startRect == null || endRect == null || startRect == endRect) {
      _stopGlide();
      return;
    }
    final ctrl = _anim ??= AnimationController.unbounded(vsync: this);
    final token = ++_runToken;
    _fromRect = startRect;
    _toRect = endRect;
    _gliding = true;
    ctrl.value = 0.0;
    final sim = CriticallyDampedSpringSimulation(
      stiffness: BistreMotion.segmentedPillSpring.stiffness,
      start: 0.0,
      end: 1.0,
      velocity: 0.0,
      tolerance: BistreMotion.springTolerance,
    );
    unawaited(
      ctrl.animateWith(sim).then((_) {
        if (!mounted || token != _runToken || !_gliding) return;
        setState(_stopGlide);
      }),
    );
  }

  @override
  void dispose() {
    _runToken++;
    _anim?.dispose();
    super.dispose();
  }

  Widget _buildGlidingPill(BistreThemeData theme, Rect rect, double t) {
    final baseDec = folioActiveCardDecoration(
      theme,
      radius: widget.borderRadius,
      fill: widget.fillColor,
    );
    final barH = widget.fullHeightBar
        ? math.max(12.0, rect.height - 16.0)
        : widget.barHeight;
    final inner = widget.showBookmarkBar
        ? Align(
            alignment: AlignmentDirectional.centerStart,
            child: Padding(
              padding: EdgeInsetsDirectional.only(start: widget.barStartInset),
              child: folioBookmarkBar(
                theme,
                width: widget.barWidth,
                height: barH,
              ),
            ),
          )
        : const SizedBox.expand();
    final card = DecoratedBox(
      decoration: baseDec.copyWith(
        border: widget.borderColor != null
            ? Border.all(color: widget.borderColor!)
            : baseDec.border,
        boxShadow: widget.boxShadow ?? baseDec.boxShadow,
      ),
      child: theme.reducedEffects
          ? inner
          : ClipRRect(
              borderRadius: widget.borderRadius,
              child: Folio3DBevelOverlay(
                radius: widget.borderRadius,
                child: inner,
              ),
            ),
    );
    final lift = math.sin(math.pi * t.clamp(0.0, 1.0));
    final s = theme.reducedEffects ? 1.0 : 1.0 + 0.015 * lift;
    return Transform.scale(
      scale: s,
      child: SizedBox(width: rect.width, height: rect.height, child: card),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final content = KeyedSubtree(
      key: _railKey,
      child: widget.builder(context, _keyFor, _gliding),
    );
    final anim = _anim;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        Positioned.fill(
          child: _gliding && anim != null
              ? IgnorePointer(
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final rtl =
                          Directionality.of(context) == TextDirection.rtl;
                      return RepaintBoundary(
                        child: AnimatedBuilder(
                          animation: anim,
                          builder: (_, _) {
                            final rect = _currentRect();
                            if (rect == null || !rect.isFinite) {
                              return const SizedBox.shrink();
                            }
                            final dx = rtl
                                ? rect.right - constraints.maxWidth
                                : rect.left;
                            return Align(
                              alignment: AlignmentDirectional.topStart,
                              child: Transform.translate(
                                offset: Offset(dx, rect.top),
                                child: _buildGlidingPill(
                                  theme,
                                  rect,
                                  anim.value,
                                ),
                              ),
                            );
                          },
                        ),
                      );
                    },
                  ),
                )
              : const SizedBox.shrink(),
        ),
        content,
      ],
    );
  }
}
