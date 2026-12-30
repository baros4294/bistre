import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../design/layout/label_control_layout.dart';

/// Composer toolbar layout: `leading`, then `gauge` and `trailing` at the end, in one row
/// whenever their real widths fit (any locale, any text size); otherwise two rows (leading +
/// gauge, then trailing at the end). Measured, never guessed from the text scale.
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
  }) : super(children: [leading, gauge, trailing]);

  /// Reports the width one row needs and the width it had, after each layout (never during
  /// a dry layout).
  final void Function(double need, double width)? onMeasured;
  final double gap, trailingGap, rowGap, minHeight;

  @override
  RenderComposerToolbarLayout createRenderObject(BuildContext context) =>
      RenderComposerToolbarLayout(
        textDirection: Directionality.of(context),
        onMeasured: onMeasured,
        gap: gap,
        trailingGap: trailingGap,
        rowGap: rowGap,
        minHeight: minHeight,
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
  }) : _textDirection = textDirection,
       _gap = gap,
       _trailingGap = trailingGap,
       _rowGap = rowGap,
       _minHeight = minHeight;

  TextDirection _textDirection;
  double _gap, _trailingGap, _rowGap, _minHeight;
  void Function(double need, double width)? onMeasured;

  void update({
    required TextDirection textDirection,
    required void Function(double need, double width)? onMeasured,
    required double gap,
    required double trailingGap,
    required double rowGap,
    required double minHeight,
  }) {
    this.onMeasured = onMeasured;
    if (textDirection == _textDirection &&
        gap == _gap &&
        trailingGap == _trailingGap &&
        rowGap == _rowGap &&
        minHeight == _minHeight) {
      return;
    }
    _textDirection = textDirection;
    _gap = gap;
    _trailingGap = trailingGap;
    _rowGap = rowGap;
    _minHeight = minHeight;
    markNeedsLayout();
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
    final oneRow = need <= maxW;
    final loose = BoxConstraints(maxWidth: maxW);

    final gaugeSize = measureChild(gauge, loose, dry);
    final trailingSize = measureChild(trailing, loose, dry);
    final leadingMax = oneRow
        ? maxW - _gap - gaugeSize.width - _trailingGap - trailingSize.width
        : maxW - _gap - gaugeSize.width;
    final leadingSize = measureChild(
      leading,
      BoxConstraints(maxWidth: math.max(0, leadingMax)),
      dry,
    );

    final rtl = _textDirection == TextDirection.rtl;
    // Start-edge x for a box of width [w] at logical start offset [start].
    double x(double start, double w) => rtl ? maxW - start - w : start;

    late final double height;
    if (oneRow) {
      height = math.max(
        _minHeight,
        [
          leadingSize.height,
          gaugeSize.height,
          trailingSize.height,
        ].reduce(math.max),
      );
      if (!dry) {
        placeChild(
          leading,
          x(0, leadingSize.width),
          (height - leadingSize.height) / 2,
        );
        final trailingStart = maxW - trailingSize.width;
        placeChild(
          trailing,
          x(trailingStart, trailingSize.width),
          (height - trailingSize.height) / 2,
        );
        final gaugeStart = trailingStart - _trailingGap - gaugeSize.width;
        placeChild(
          gauge,
          x(gaugeStart, gaugeSize.width),
          (height - gaugeSize.height) / 2,
        );
      }
    } else {
      final first = math.max(leadingSize.height, gaugeSize.height);
      height = first + _rowGap + trailingSize.height;
      if (!dry) {
        placeChild(
          leading,
          x(0, leadingSize.width),
          (first - leadingSize.height) / 2,
        );
        placeChild(
          gauge,
          x(maxW - gaugeSize.width, gaugeSize.width),
          (first - gaugeSize.height) / 2,
        );
        placeChild(
          trailing,
          x(maxW - trailingSize.width, trailingSize.width),
          first + _rowGap,
        );
      }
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
