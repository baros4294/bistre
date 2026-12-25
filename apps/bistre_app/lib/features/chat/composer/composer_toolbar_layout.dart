import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../design/layout/label_control_layout.dart';

/// Composer toolbar layout: `leading`, then `gauge`, optional flexible `model`, and
/// `trailing` at the end, in one row whenever their real widths fit (any locale, any text
/// size); otherwise two rows (leading + gauge, then model + trailing at the end).
class ComposerToolbarLayout extends MultiChildRenderObjectWidget {
  ComposerToolbarLayout({
    super.key,
    required Widget leading,
    required Widget gauge,
    required Widget model,
    required Widget trailing,
    this.onMeasured,
    this.gap = 6,
    this.rowGap = 8,
  }) : super(children: [leading, gauge, model, trailing]);

  /// Reports the width one row needs and the width it had, after each layout (never during
  /// a dry layout).
  final void Function(double need, double width)? onMeasured;
  final double gap, rowGap;

  @override
  RenderComposerToolbarLayout createRenderObject(BuildContext context) =>
      RenderComposerToolbarLayout(
        textDirection: Directionality.of(context),
        onMeasured: onMeasured,
        gap: gap,
        rowGap: rowGap,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    RenderComposerToolbarLayout renderObject,
  ) => renderObject.update(
    textDirection: Directionality.of(context),
    onMeasured: onMeasured,
    gap: gap,
    rowGap: rowGap,
  );
}

/// Render object for [ComposerToolbarLayout].
class RenderComposerToolbarLayout extends BistreMultiChildRenderBox {
  static const double _minModelWidth = 72, _maxModelWidth = 210;

  RenderComposerToolbarLayout({
    required TextDirection textDirection,
    this.onMeasured,
    required double gap,
    required double rowGap,
  }) : _textDirection = textDirection,
       _gap = gap,
       _rowGap = rowGap;

  TextDirection _textDirection;
  double _gap, _rowGap;
  void Function(double need, double width)? onMeasured;

  void update({
    required TextDirection textDirection,
    required void Function(double need, double width)? onMeasured,
    required double gap,
    required double rowGap,
  }) {
    this.onMeasured = onMeasured;
    if (textDirection == _textDirection && gap == _gap && rowGap == _rowGap) {
      return;
    }
    _textDirection = textDirection;
    _gap = gap;
    _rowGap = rowGap;
    markNeedsLayout();
  }

  @override
  Size layoutChildren(BoxConstraints constraints, {required bool dry}) {
    final kids = getChildrenAsList();
    if (kids.length != 4) return constraints.smallest;
    final [leading, gauge, model, trailing] = kids;
    final maxW = constraints.maxWidth;
    final modelIntrinsic = model.getMaxIntrinsicWidth(double.infinity);
    final hasModel = modelIntrinsic > 0;
    final modelMinW = hasModel ? math.min(modelIntrinsic, _minModelWidth) : 0.0;
    final need =
        leading.getMaxIntrinsicWidth(double.infinity) +
        _gap +
        gauge.getMaxIntrinsicWidth(double.infinity) +
        (hasModel ? _gap + modelMinW : 0) +
        _gap +
        trailing.getMaxIntrinsicWidth(double.infinity);
    final oneRow = need <= maxW;
    final loose = BoxConstraints(maxWidth: maxW);

    final gaugeSize = measureChild(gauge, loose, dry);
    final trailingSize = measureChild(trailing, loose, dry);
    final leadingMax = oneRow
        ? maxW -
              _gap -
              gaugeSize.width -
              (hasModel ? _gap + modelMinW : 0) -
              _gap -
              trailingSize.width
        : maxW - _gap - gaugeSize.width;
    final leadingSize = measureChild(
      leading,
      BoxConstraints(maxWidth: math.max(0, leadingMax)),
      dry,
    );
    final modelAvail = oneRow
        ? maxW -
              leadingSize.width -
              _gap -
              gaugeSize.width -
              _gap -
              trailingSize.width -
              _gap
        : maxW - trailingSize.width - _gap;
    final modelMax = hasModel
        ? math.min(_maxModelWidth, math.max(0.0, modelAvail))
        : 0.0;
    final modelSize = measureChild(
      model,
      BoxConstraints(maxWidth: modelMax),
      dry,
    );

    final rtl = _textDirection == TextDirection.rtl;
    // Start-edge x for a box of width [w] at logical start offset [start].
    double x(double start, double w) => rtl ? maxW - start - w : start;

    late final double height;
    if (oneRow) {
      height = [
        leadingSize.height,
        gaugeSize.height,
        modelSize.height,
        trailingSize.height,
      ].reduce(math.max);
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
        final modelStart = hasModel
            ? trailingStart - _gap - modelSize.width
            : trailingStart;
        placeChild(
          model,
          x(modelStart, modelSize.width),
          (height - modelSize.height) / 2,
        );
        final gaugeStart = modelStart - _gap - gaugeSize.width;
        placeChild(
          gauge,
          x(gaugeStart, gaugeSize.width),
          (height - gaugeSize.height) / 2,
        );
      }
    } else {
      final first = math.max(leadingSize.height, gaugeSize.height);
      final second = math.max(modelSize.height, trailingSize.height);
      height = first + _rowGap + second;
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
        final trailingStart = maxW - trailingSize.width;
        placeChild(
          trailing,
          x(trailingStart, trailingSize.width),
          first + _rowGap + (second - trailingSize.height) / 2,
        );
        final modelStart = hasModel
            ? trailingStart - _gap - modelSize.width
            : trailingStart;
        placeChild(
          model,
          x(modelStart, modelSize.width),
          first + _rowGap + (second - modelSize.height) / 2,
        );
      }
    }
    if (!dry) {
      onMeasured?.call(need, maxW);
    }
    return constraints.constrain(Size(maxW, height));
  }

  @override
  double computeMaxIntrinsicWidth(double height) {
    final kids = getChildrenAsList();
    if (kids.length != 4) return 0;
    final [leading, gauge, model, trailing] = kids;
    final mw = model.getMaxIntrinsicWidth(height);
    return leading.getMaxIntrinsicWidth(height) +
        _gap +
        gauge.getMaxIntrinsicWidth(height) +
        (mw > 0 ? _gap + math.min(mw, _maxModelWidth) : 0) +
        _gap +
        trailing.getMaxIntrinsicWidth(height);
  }
}
