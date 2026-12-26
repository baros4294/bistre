import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../layout/label_control_layout.dart';
import '../motion/scroll_edge_fade.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_decorations.dart';
import '../theme/bistre_theme.dart';
import 'bistre_haptics.dart';
import 'bistre_interactive.dart';

/// Compact segmented control strictly for 2-3 short mutually exclusive choices.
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
    this.semanticsLabel,
  });

  final List<BistreSegmentedOption<T>> options;
  final T selected;
  final ValueChanged<T> onSelected;
  final bool expand;
  final String? semanticsLabel;

  static const double _tilePadH = 9.0, _compactPadH = 5.0, _tileGap = 2.0;
  static final Map<Object, double> _widthCache = {};

  /// Clears cached segment widths (e.g. after dynamic font loading in tests).
  static void debugClearWidthCache() => _widthCache.clear();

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
    if (_widthCache[key] case final cached?) return cached;
    final width =
        measureSingleLineWidth(
          opt.label,
          style,
          textDirection: dir,
          textScaler: scaler,
        ) +
        (hasLeading ? 20.0 : 0.0);
    if (_widthCache.length >= 64) _widthCache.remove(_widthCache.keys.first);
    return _widthCache[key] = width;
  }

  double _chromeFor(double padH, double extra) =>
      options.length * (padH * 2 + extra) +
      math.max(0, options.length - 1) * _tileGap +
      8.0;

  Widget _buildContent(
    BuildContext context,
    BistreThemeData theme,
    List<double> contentW,
    double totalContentW,
    double avail,
  ) {
    final fitsFull = totalContentW + _chromeFor(_tilePadH, 4.0) <= avail;
    final compactChrome = _chromeFor(_compactPadH, 2.0);
    final fitScale =
        !fitsFull && totalContentW + compactChrome > avail && totalContentW > 0
        ? (expand ? (avail - compactChrome) / totalContentW : 0.0)
        : 1.0;
    final padH = fitsFull ? _tilePadH : _compactPadH;
    Widget row(bool useExpand) => bistreRow(
      [
        for (var i = 0; i < options.length; i++)
          useExpand
              ? Expanded(
                  flex: (contentW[i] + padH * 2 + (fitsFull ? 4.0 : 0.0))
                      .ceil()
                      .clamp(1, 10000),
                  child: _tile(theme, options[i], padH),
                )
              : _tile(theme, options[i], padH),
      ],
      spacing: _tileGap,
      max: useExpand,
    );
    if (fitScale < 0.70) {
      return ScrollEdgeFade.singleChild(
        axis: Axis.horizontal,
        child: row(false),
      );
    }
    final inner = row(expand);
    return fitScale >= 1.0
        ? inner
        : MediaQuery(
            data: MediaQuery.of(context).copyWith(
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
    ).copyWith(fontWeight: FontWeight.w600);
    final contentW = <double>[
      for (final opt in options) _measureContentWidth(opt, style, scaler, dir),
    ];
    final totalContentW = contentW.fold<double>(0.0, (a, b) => a + b);
    return Semantics(
      container: true,
      label: semanticsLabel,
      child: _IntrinsicHintBox(
        intrinsicSize: Size(totalContentW + _chromeFor(_tilePadH, 4.0), 38.0),
        child: LayoutBuilder(
          builder: (context, constraints) => bistrePanel(
            theme.reducedEffects
                ? theme.bgSurface
                : BistreHsv.blendOver(
                    theme.inkPrimary.withValues(
                      alpha: theme.isDark ? 0.08 : 0.055,
                    ),
                    theme.bgSurface,
                  ),
            radius: BistreRadius.control,
            border: theme.reducedEffects
                ? theme.borderControl
                : theme.borderHairline,
            padding: const EdgeInsetsDirectional.all(3),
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
  ) {
    final isSelected = option.value == selected;
    return BistreInteractive(
      onTap: () {
        BistreHaptics.selection();
        onSelected(option.value);
      },
      selected: isSelected,
      inMutuallyExclusiveGroup: true,
      semanticsLabel: option.label,
      pressScale: 1.0,
      focusBorderRadius: BistreRadius.r6,
      builder: (context, hovered, _) => bistrePanel(
        isSelected ? theme.bgElevated : (hovered ? theme.hoverTint : null),
        radius: BistreRadius.chip,
        border: isSelected && theme.cardShadow.isEmpty
            ? theme.borderControl
            : theme.borderControl.withValues(alpha: 0),
        boxShadow: isSelected ? theme.cardShadow : null,
        padding: BistreSpacing.xy(padH, 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          spacing: 5,
          children: [
            if (option.leading != null) option.leading!,
            InkText.caption(
              option.label,
              color: isSelected ? theme.inkPrimary : theme.inkSecondary,
              fontWeight: isSelected ? FontWeight.w600 : FontWeight.w500,
              singleLine: true,
            ).flexible,
          ],
        ),
      ).constrain(minHeight: 32),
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
