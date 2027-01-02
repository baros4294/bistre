import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/physics.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../platform/host_memory.dart' show BoundedByteLruCache;
import '../layout/label_control_layout.dart';
import '../motion/scroll_edge_fade.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_decorations.dart'
    show
        Folio3DBevelOverlay,
        FolioCarvedWell,
        folioBorderColor,
        folioCardPressedShadows,
        folioCardSurfaceGradient,
        folioKeycapShadows;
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
    this.walnutTrack = false,
    this.reduceMotionOverride = false,
    this.semanticsLabel,
  });

  final List<BistreSegmentedOption<T>> options;
  final T selected;
  final ValueChanged<T> onSelected;
  final bool expand, walnutTrack, reduceMotionOverride;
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
  int _glideGen = 0;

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
    _glideGen++;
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
    final gen = ++_glideGen;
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
        if (mounted && _gliding && gen == _glideGen) setState(_stopGlide);
      }),
    );
  }

  @override
  void dispose() {
    _glideGen++;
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
      active
      ? (theme.reducedEffects
            ? theme.borderControl
            : (theme.isDark
                  ? theme.accentBrass.withValues(alpha: 0.28)
                  : theme.borderHairline))
      : theme.borderControl.withValues(alpha: 0);

  Widget _buildGlidingPill(
    BistreThemeData theme,
    AnimationController anim,
  ) => IgnorePointer(
    child: LayoutBuilder(
      builder: (context, constraints) {
        final rtl = Directionality.of(context) == TextDirection.rtl;
        return RepaintBoundary(
          child: AnimatedBuilder(
            animation: anim,
            builder: (_, _) {
              final rect = _currentPillRect();
              if (rect == null) return const SizedBox.shrink();
              final dx = rtl ? rect.right - constraints.maxWidth : rect.left;
              final glideSin = math.sin(math.pi * anim.value.clamp(0.0, 1.0));
              final sx = theme.reducedEffects ? 1.0 : 1.0 + 0.055 * glideSin;
              final sy = theme.reducedEffects ? 1.0 : 1.0 - 0.038 * glideSin;
              return Align(
                alignment: AlignmentDirectional.topStart,
                child: Transform.translate(
                  offset: Offset(dx, rect.top),
                  child: SizedBox(
                    width: rect.width,
                    height: rect.height,
                    child: Center(
                      heightFactor: 1.0,
                      child: Transform(
                        alignment: Alignment.center,
                        transform: Matrix4.identity()
                          ..scaleByDouble(sx, sy, 1, 1),
                        child: SizedBox(
                          width: rect.width,
                          height: math.min(rect.height, 30),
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              color: theme.reducedEffects
                                  ? theme.bgElevated
                                  : null,
                              gradient: folioCardSurfaceGradient(
                                theme,
                                base: theme.isDark
                                    ? Color.lerp(
                                        theme.bgElevated,
                                        const Color(0xFF473A2E),
                                        0.38,
                                      )
                                    : null,
                              ),
                              borderRadius: BistreRadius.control,
                              border: Border.all(
                                color: _pillBorder(theme, active: true),
                              ),
                              boxShadow: folioKeycapShadows(theme),
                            ),
                            child: const Folio3DBevelOverlay(
                              radius: BistreRadius.control,
                              child: SizedBox.expand(),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        );
      },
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
                      flex: fitsFull
                          ? 1
                          : (contentW[i] + padH * 2).ceil().clamp(1, 10000),
                      child: _tile(theme, widget.options[i], padH, i, true),
                    )
                  : _tile(theme, widget.options[i], padH, i, false),
          ],
          spacing: _kTileGap,
          max: useExpand,
        ),
      ),
    );
    final anim = _pillAnim;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        Positioned.fill(
          child: _gliding && anim != null
              ? _buildGlidingPill(theme, anim)
              : const SizedBox.shrink(),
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
    final fitsFull = totalContentW + _chromeFor(_kTilePadH, 4.0) <= avail;
    final fitsCompact = totalContentW + _chromeFor(_kCompactPadH, 2.0) <= avail;
    final padH = fitsFull ? _kTilePadH : _kCompactPadH;
    // Never shrink the user's accessibility text scale: scroll horizontally if tight.
    if (!fitsFull && !fitsCompact) {
      return ScrollEdgeFade.singleChild(
        axis: Axis.horizontal,
        child: _buildTrackRow(theme, contentW, padH, fitsFull, false),
      );
    }
    return _buildTrackRow(theme, contentW, padH, fitsFull, widget.expand);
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
    final lineH = scaler.scale(style.fontSize ?? 12.0) * (style.height ?? 1.35);
    final pillH = math.max(28.0, lineH.ceilToDouble() + 10.0);
    final trackH = pillH + 6.0;
    return Semantics(
      container: true,
      label: widget.semanticsLabel,
      child: BistreIntrinsicHintBox(
        intrinsicSize: Size(
          totalContentW + _chromeFor(_kTilePadH, 4.0),
          trackH,
        ),
        child: LayoutBuilder(
          builder: (context, constraints) => Stack(
            alignment: AlignmentDirectional.center,
            children: [
              PositionedDirectional(
                start: 0,
                end: 0,
                child: SizedBox(
                  height: trackH,
                  child: FolioCarvedWell(
                    fill: theme.reducedEffects
                        ? theme.bgSurface
                        : theme.recessedSurfaceOn(
                            theme.bgSurface,
                            lightDepth: 0.13,
                            darkDepth: 0.56,
                          ),
                    borderColor: folioBorderColor(theme),
                    walnut: widget.walnutTrack,
                    depth: widget.walnutTrack ? 1.18 : 1.0,
                    child: const SizedBox.expand(),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(
                  3.0,
                  2.0,
                  3.0,
                  4.0,
                ),
                child: _buildContent(
                  context,
                  theme,
                  contentW,
                  totalContentW,
                  constraints.maxWidth - 6.0,
                ),
              ),
            ],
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
    bool expandTile,
  ) {
    final isSelected = option.value == widget.selected;
    final showRestingPill = isSelected && !_gliding;
    final isWalnut = widget.walnutTrack && !theme.reducedEffects;
    final labelColor = !option.enabled
        ? theme.inkMuted
        : isSelected
        ? theme.inkPrimary
        : isWalnut
        ? const Color(0xFFF3E6D3)
        : theme.inkSecondary;
    return KeyedSubtree(
      key: _focus.keyFor(index),
      child: AdaptiveTapTarget(
        compact: true,
        child: BistreInteractive(
          key: option.key,
          focusNode: _focus.focusNodeFor(index),
          enabled: option.enabled,
          insetFocusRing: true,
          onTap: option.enabled
              ? () {
                  if (option.value == widget.selected) return;
                  BistreHaptics.selection();
                  widget.onSelected(option.value);
                }
              : null,
          selected: isSelected,
          inMutuallyExclusiveGroup: true,
          semanticsLabel: option.label,
          pressScale: 1.0,
          stateBuilder: (context, hovered, _, pressed) {
            final labelRow = Row(
              mainAxisSize: expandTile ? MainAxisSize.max : MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              spacing: 5,
              children: [
                ?option.leading,
                InkText.caption(
                  option.label,
                  color: labelColor,
                  fontWeight: isSelected ? FontWeight.w600 : FontWeight.w500,
                  singleLine: true,
                ).flexible,
              ],
            );
            final pillBase = theme.isDark && !theme.reducedEffects
                ? Color.lerp(theme.bgElevated, const Color(0xFF473A2E), 0.38)!
                : theme.bgElevated;
            final bg = showRestingPill
                ? oklchSurfaceState(
                    pillBase,
                    theme,
                    hovered: hovered,
                    pressed: pressed,
                  )
                : (hovered || pressed
                      ? hoverPressTint(theme, pressed: pressed)
                      : null);
            final pillChild = BistreSpacing.xy(padH, 5).pad(labelRow);
            final is3DPill = showRestingPill && !theme.reducedEffects;
            return Center(
              heightFactor: 1.0,
              child: EaseDecoration(
                snap: pressed || _gliding,
                decoration: BoxDecoration(
                  color: bg,
                  gradient: is3DPill
                      ? folioCardSurfaceGradient(theme, base: bg)
                      : null,
                  borderRadius: BistreRadius.control,
                  border: Border.all(
                    color: _pillBorder(theme, active: showRestingPill),
                  ),
                  boxShadow: showRestingPill
                      ? (pressed
                            ? folioCardPressedShadows(theme)
                            : folioKeycapShadows(theme))
                      : null,
                ),
                child: showRestingPill
                    ? ClipRRect(
                        borderRadius: BistreRadius.control,
                        child: Folio3DBevelOverlay(
                          radius: BistreRadius.control,
                          child: pillChild,
                        ),
                      )
                    : pillChild,
              ).constrain(minHeight: 28),
            );
          },
        ),
      ),
    );
  }
}
