import 'dart:math' as math;

import 'package:flutter/rendering.dart';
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

/// [Wrap] for the compact phone composer tray that paints a 1px vertical hairline inside the
/// slot at [dividerIndex] only when its preceding and following siblings remain on the same
/// row, eliminating any dangling trailing divider when the model selector wraps to a new line.
class ComposerTrayWrap extends Wrap {
  const ComposerTrayWrap({
    super.key,
    required this.dividerIndex,
    required this.dividerColor,
    super.spacing,
    super.runSpacing,
    super.crossAxisAlignment,
    super.children,
  });

  final int dividerIndex;
  final Color dividerColor;

  @override
  RenderComposerTrayWrap createRenderObject(BuildContext context) =>
      RenderComposerTrayWrap(
        dividerIndex: dividerIndex,
        dividerColor: dividerColor,
        spacing: spacing,
        runSpacing: runSpacing,
        crossAxisAlignment: crossAxisAlignment,
        textDirection: textDirection ?? Directionality.maybeOf(context),
      );

  @override
  void updateRenderObject(
    BuildContext context,
    RenderComposerTrayWrap renderObject,
  ) {
    super.updateRenderObject(context, renderObject);
    renderObject.updateDivider(
      dividerIndex: dividerIndex,
      dividerColor: dividerColor,
    );
  }
}

/// Render object for [ComposerTrayWrap].
class RenderComposerTrayWrap extends RenderWrap {
  RenderComposerTrayWrap({
    required int dividerIndex,
    required Color dividerColor,
    super.spacing,
    super.runSpacing,
    super.crossAxisAlignment,
    super.textDirection,
  }) : _dividerIndex = dividerIndex,
       _dividerColor = dividerColor;

  int _dividerIndex;
  Color _dividerColor;
  bool _dividerPainted = false;

  /// Whether the vertical hairline divider was painted on the latest layout (same row).
  bool get dividerPainted => _dividerPainted;

  void updateDivider({required int dividerIndex, required Color dividerColor}) {
    if (_dividerIndex == dividerIndex && _dividerColor == dividerColor) return;
    _dividerIndex = dividerIndex;
    _dividerColor = dividerColor;
    markNeedsPaint();
  }

  static double _centerY(RenderBox box) =>
      (box.parentData! as WrapParentData).offset.dy + box.size.height / 2;

  @override
  void performLayout() {
    super.performLayout();
    final kids = getChildrenAsList();
    if (_dividerIndex <= 0 || _dividerIndex >= kids.length - 1) {
      _dividerPainted = false;
      return;
    }
    final prev = kids[_dividerIndex - 1];
    final div = kids[_dividerIndex];
    final next = kids[_dividerIndex + 1];
    final prevY = _centerY(prev), divY = _centerY(div), nextY = _centerY(next);
    _dividerPainted = (prevY - nextY).abs() < 4.0;
    // If the invisible divider slot itself wrapped onto next's row, pull that row flush to start.
    if (!_dividerPainted && (divY - nextY).abs() < 4.0) {
      final delta = div.size.width + spacing;
      final shiftX = textDirection == TextDirection.rtl ? delta : -delta;
      for (var i = _dividerIndex + 1; i < kids.length; i++) {
        final pd = kids[i].parentData! as WrapParentData;
        if ((_centerY(kids[i]) - nextY).abs() < 4.0) {
          pd.offset = Offset(pd.offset.dx + shiftX, pd.offset.dy);
        }
      }
    }
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    super.paint(context, offset);
    if (!_dividerPainted) return;
    final kids = getChildrenAsList();
    if (_dividerIndex <= 0 || _dividerIndex >= kids.length - 1) return;
    final div = kids[_dividerIndex];
    final pd = div.parentData! as WrapParentData;
    final x = offset.dx + pd.offset.dx + (div.size.width - 1) / 2;
    final y = offset.dy + pd.offset.dy;
    context.canvas.drawRect(
      Rect.fromLTWH(x, y, 1, div.size.height),
      Paint()..color = _dividerColor,
    );
  }
}
