import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../design/layout/label_control_layout.dart';

/// Composer toolbar layout: `leading`, then `gauge` and `trailing` at the end, in one row
/// whenever their real widths fit (or whenever `leading` can flex down to [minLeadingWidth]
/// with ellipsis); otherwise two balanced rows (`leading` on row 1, `gauge` at start and
/// `trailing` at end on row 2). Measured, never guessed from the text scale.
class ComposerToolbarLayout extends MultiChildRenderObjectWidget {
  ComposerToolbarLayout({
    super.key,
    required Widget leading,
    required Widget gauge,
    required Widget trailing,
    this.onMeasured,
    this.gap = 8,
    this.trailingGap = 14,
    this.rowGap = 8,
    this.minHeight = 0,
    this.minLeadingWidth,
  }) : super(children: [leading, gauge, trailing]);

  /// Reports the width one row needs and the width it had, after each layout (never during
  /// a dry layout).
  final void Function(double need, double width)? onMeasured;
  final double gap, trailingGap, rowGap, minHeight;

  /// When non-null, keeps a single row as long as `leading` receives at least this width
  /// (so flexible ellipsizing model labels stay inline instead of wrapping prematurely).
  final double? minLeadingWidth;

  @override
  RenderComposerToolbarLayout createRenderObject(BuildContext context) =>
      RenderComposerToolbarLayout(
        textDirection: Directionality.of(context),
        onMeasured: onMeasured,
        gap: gap,
        trailingGap: trailingGap,
        rowGap: rowGap,
        minHeight: minHeight,
        minLeadingWidth: minLeadingWidth,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    RenderComposerToolbarLayout renderObject,
  ) => renderObject.update(
    textDirection: Directionality.of(context),
    onMeasured: onMeasured,
    gap: gap,
    trailingGap: trailingGap,
    rowGap: rowGap,
    minHeight: minHeight,
    minLeadingWidth: minLeadingWidth,
  );
}

/// Render object for [ComposerToolbarLayout].
class RenderComposerToolbarLayout extends BistreMultiChildRenderBox {
  RenderComposerToolbarLayout({
    required TextDirection textDirection,
    this.onMeasured,
    required double gap,
    required double trailingGap,
    required double rowGap,
    required double minHeight,
    double? minLeadingWidth,
  }) : _textDirection = textDirection,
       _gap = gap,
       _trailingGap = trailingGap,
       _rowGap = rowGap,
       _minHeight = minHeight,
       _minLeadingWidth = minLeadingWidth;

  TextDirection _textDirection;
  double _gap, _trailingGap, _rowGap, _minHeight;
  double? _minLeadingWidth;
  void Function(double need, double width)? onMeasured;

  void update({
    required TextDirection textDirection,
    required void Function(double need, double width)? onMeasured,
    required double gap,
    required double trailingGap,
    required double rowGap,
    required double minHeight,
    required double? minLeadingWidth,
  }) {
    this.onMeasured = onMeasured;
    if (textDirection == _textDirection &&
        gap == _gap &&
        trailingGap == _trailingGap &&
        rowGap == _rowGap &&
        minHeight == _minHeight &&
        minLeadingWidth == _minLeadingWidth) {
      return;
    }
    _textDirection = textDirection;
    _gap = gap;
    _trailingGap = trailingGap;
    _rowGap = rowGap;
    _minHeight = minHeight;
    _minLeadingWidth = minLeadingWidth;
    markNeedsLayout();
  }

  double _x(double maxW, double start, double w) =>
      _textDirection == TextDirection.rtl ? maxW - start - w : start;

  double _placeTwoRows(
    RenderBox leading,
    Size leadingSize,
    RenderBox gauge,
    Size gaugeSize,
    RenderBox trailing,
    Size trailingSize,
    double maxW, {
    required bool gaugeOnSecondRow,
    required bool dry,
  }) {
    if (gaugeOnSecondRow) {
      final row1 = leadingSize.height;
      final row2 = math.max(gaugeSize.height, trailingSize.height);
      if (!dry) {
        placeChild(leading, _x(maxW, 0, leadingSize.width), 0);
        placeChild(
          gauge,
          _x(maxW, 0, gaugeSize.width),
          row1 + _rowGap + (row2 - gaugeSize.height) / 2,
        );
        placeChild(
          trailing,
          _x(maxW, maxW - trailingSize.width, trailingSize.width),
          row1 + _rowGap + (row2 - trailingSize.height) / 2,
        );
      }
      return row1 + _rowGap + row2;
    }
    final first = math.max(leadingSize.height, gaugeSize.height);
    if (!dry) {
      placeChild(
        leading,
        _x(maxW, 0, leadingSize.width),
        (first - leadingSize.height) / 2,
      );
      placeChild(
        gauge,
        _x(maxW, maxW - gaugeSize.width, gaugeSize.width),
        (first - gaugeSize.height) / 2,
      );
      placeChild(
        trailing,
        _x(maxW, maxW - trailingSize.width, trailingSize.width),
        first + _rowGap,
      );
    }
    return first + _rowGap + trailingSize.height;
  }

  @override
  Size layoutChildren(BoxConstraints constraints, {required bool dry}) {
    final kids = getChildrenAsList();
    if (kids.length != 3) return constraints.smallest;
    final [leading, gauge, trailing] = kids;
    final maxW = constraints.maxWidth;
    final need =
        leading.getMaxIntrinsicWidth(double.infinity) +
        _gap +
        gauge.getMaxIntrinsicWidth(double.infinity) +
        _trailingGap +
        trailing.getMaxIntrinsicWidth(double.infinity);
    final loose = BoxConstraints(maxWidth: maxW);
    final gaugeSize = measureChild(gauge, loose, dry);
    final trailingSize = measureChild(trailing, loose, dry);
    final singleRowLead =
        maxW - _gap - gaugeSize.width - _trailingGap - trailingSize.width;
    final minLead = _minLeadingWidth;
    final oneRow =
        need <= maxW || (minLead != null && singleRowLead >= minLead);
    final gaugeOnSecondRow =
        !oneRow && gaugeSize.width + _trailingGap + trailingSize.width <= maxW;
    final leadingMax = oneRow
        ? singleRowLead
        : (gaugeOnSecondRow ? maxW : maxW - _gap - gaugeSize.width);
    final leadingSize = measureChild(
      leading,
      BoxConstraints(maxWidth: math.max(0, leadingMax)),
      dry,
    );

    final double height;
    if (oneRow) {
      height = math.max(
        _minHeight,
        math.max(
          leadingSize.height,
          math.max(gaugeSize.height, trailingSize.height),
        ),
      );
      if (!dry) {
        placeChild(
          leading,
          _x(maxW, 0, leadingSize.width),
          (height - leadingSize.height) / 2,
        );
        final trailingStart = maxW - trailingSize.width;
        placeChild(
          trailing,
          _x(maxW, trailingStart, trailingSize.width),
          (height - trailingSize.height) / 2,
        );
        final gaugeStart = trailingStart - _trailingGap - gaugeSize.width;
        placeChild(
          gauge,
          _x(maxW, gaugeStart, gaugeSize.width),
          (height - gaugeSize.height) / 2,
        );
      }
    } else {
      height = _placeTwoRows(
        leading,
        leadingSize,
        gauge,
        gaugeSize,
        trailing,
        trailingSize,
        maxW,
        gaugeOnSecondRow: gaugeOnSecondRow,
        dry: dry,
      );
    }
    if (!dry) {
      onMeasured?.call(need, maxW);
    }
    return constraints.constrain(Size(maxW, height));
  }

  @override
  double computeMaxIntrinsicWidth(double height) =>
      getChildrenAsList().fold(
        0.0,
        (w, c) => w + c.getMaxIntrinsicWidth(height),
      ) +
      _gap +
      _trailingGap;
}
