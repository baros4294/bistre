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
  static const int _kMaxWidthCacheEntries = 64;
  static final Map<Object, double> _widthCache = {};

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
    final cached = _widthCache[key];
    if (cached != null) return cached;
    final width =
        measureSingleLineWidth(
          opt.label,
          style,
          textDirection: dir,
          textScaler: scaler,
        ) +
        (hasLeading ? 20.0 : 0.0);
    if (_widthCache.length >= _kMaxWidthCacheEntries) {
      _widthCache.remove(_widthCache.keys.first);
    }
    return _widthCache[key] = width;
  }

  double _chromeFor(double padH, double extra) =>
      options.length * (padH * 2 + extra) +
      (options.length > 1 ? (options.length - 1) * _tileGap : 0.0) +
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
    final fitsCompact = !fitsFull && totalContentW + compactChrome <= avail;
    final fitScale = expand && !fitsFull && !fitsCompact && totalContentW > 0
        ? (avail - compactChrome) / totalContentW
        : 0.0;
    final fitsScaled = fitScale >= 0.70;
    final padH = fitsFull ? _tilePadH : _compactPadH;
    Widget tile(int i) => _buildSegmentTile<T>(
      theme,
      options[i],
      options[i].value == selected,
      () => onSelected(options[i].value),
      padH: padH,
    );
    Widget row(bool useExpand) => bistreRow(
      [
        for (var i = 0; i < options.length; i++)
          useExpand
              ? Expanded(
                  flex: (contentW[i] + padH * 2 + (fitsFull ? 4.0 : 0.0))
                      .ceil()
                      .clamp(1, 10000),
                  child: tile(i),
                )
              : tile(i),
      ],
      spacing: _tileGap,
      max: useExpand,
    );
    if (!(fitsFull || fitsCompact || fitsScaled)) {
      return ScrollEdgeFade.singleChild(
        axis: Axis.horizontal,
        child: row(false),
      );
    }
    final inner = row(expand);
    if (!fitsScaled) return inner;
    return MediaQuery(
      data: MediaQuery.of(context).copyWith(
        textScaler: TextScaler.linear(
          textScaleOf(context) * fitScale.clamp(0.70, 1.0),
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
    ).copyWith(fontWeight: FontWeight.w600);
    final contentW = <double>[
      for (final opt in options) _measureContentWidth(opt, style, scaler, dir),
    ];
    final totalContentW = contentW.fold<double>(0.0, (a, b) => a + b);
    final totalNeeded = totalContentW + _chromeFor(_tilePadH, 4.0);

    return Semantics(
      container: true,
      label: semanticsLabel,
      child: _IntrinsicHintBox(
        intrinsicSize: Size(totalNeeded, 38.0),
        child: LayoutBuilder(
          builder: (context, constraints) => bistrePanel(
            theme.bgSurface,
            radius: BistreRadius.control,
            border: theme.borderControl,
            child: (const EdgeInsetsDirectional.all(3)).pad(
              _buildContent(
                context,
                theme,
                contentW,
                totalContentW,
                constraints.maxWidth.isFinite
                    ? constraints.maxWidth
                    : double.infinity,
              ),
            ),
          ),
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
  void updateRenderObject(
    BuildContext context,
    _RenderIntrinsicHintBox renderObject,
  ) => renderObject.intrinsicSize = intrinsicSize;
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

Widget _buildSegmentTile<T>(
  BistreThemeData theme,
  BistreSegmentedOption<T> option,
  bool selected,
  VoidCallback onTap, {
  double padH = 9.0,
}) => BistreInteractive(
  onTap: () {
    BistreHaptics.selection();
    onTap();
  },
  selected: selected,
  inMutuallyExclusiveGroup: true,
  semanticsLabel: option.label,
  pressScale: 1.0,
  focusBorderRadius: BistreRadius.r6,
  builder: (context, hovered, _) => bistrePanel(
    selected ? theme.bgElevated : (hovered ? theme.hoverTint : null),
    radius: BistreRadius.chip,
    border: selected && theme.cardShadow.isEmpty
        ? theme.borderControl
        : theme.borderControl.withValues(alpha: 0),
    boxShadow: selected ? theme.cardShadow : null,
    padding: BistreSpacing.xy(padH, 6),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.center,
      spacing: 5,
      children: [
        if (option.leading != null) option.leading!,
        InkText.caption(
          option.label,
          color: selected ? theme.inkPrimary : theme.inkSecondary,
          fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
          singleLine: true,
        ).flexible,
      ],
    ),
  ).constrain(minHeight: 32),
);
