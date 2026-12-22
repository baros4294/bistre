import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Measures the single-line rendered width of [text] using [style], [textDirection], and [textScaler].
double measureSingleLineWidth(
  String text,
  TextStyle style, {
  required TextDirection textDirection,
  required TextScaler textScaler,
}) {
  final tp = TextPainter(
    text: TextSpan(text: text, style: style),
    maxLines: 1,
    textDirection: textDirection,
    textScaler: textScaler,
  );
  try {
    tp.layout();
    return tp.width;
  } finally {
    tp.dispose();
  }
}

/// A label and its control: side by side whenever the control's real width fits next to a
/// readable label, otherwise the control drops below the label. Small controls (a switch, a
/// compact picker, a short button) therefore stay on their label's row on a phone and at
/// 200% text; only wide ones (a text field, a long segmented choice) stack. Measured, never
/// guessed from the window width or the text scale.
class LabelControlLayout extends MultiChildRenderObjectWidget {
  LabelControlLayout({
    super.key,
    required Widget label,
    required Widget control,
    this.gap = 16,
    this.stackGap = 8,
    this.minLabelWidth = 120,
    this.forceStacked,
  }) : super(children: [label, control]);

  /// Space between the label and the control in a row.
  final double gap;

  /// Space between the label and the control once stacked.
  final double stackGap;

  /// The label keeps at least this much width (times the text scale) before the control
  /// drops below it; a label shorter than that only needs its own width.
  final double minLabelWidth;

  /// When non-null, overrides per-row auto-stacking so a group of sibling rows aligns uniformly.
  final bool? forceStacked;

  @override
  RenderLabelControlLayout createRenderObject(BuildContext context) =>
      RenderLabelControlLayout(
        textDirection: Directionality.of(context),
        textScale: MediaQuery.textScalerOf(context).scale(14) / 14,
        gap: gap,
        stackGap: stackGap,
        minLabelWidth: minLabelWidth,
        forceStacked: forceStacked,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    RenderLabelControlLayout renderObject,
  ) => renderObject.update(
    textDirection: Directionality.of(context),
    textScale: MediaQuery.textScalerOf(context).scale(14) / 14,
    gap: gap,
    stackGap: stackGap,
    minLabelWidth: minLabelWidth,
    forceStacked: forceStacked,
  );
}

/// Shared parent data for [BistreMultiChildRenderBox] subclasses.
class MultiChildBoxParentData extends ContainerBoxParentData<RenderBox> {}

/// Shared base class for multi-child `RenderBox` layouts supporting dry layout,
/// intrinsic sizing, default painting, and hit-testing without repeating boilerplate.
abstract class BistreMultiChildRenderBox extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, MultiChildBoxParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, MultiChildBoxParentData> {
  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! MultiChildBoxParentData) {
      child.parentData = MultiChildBoxParentData();
    }
  }

  /// Measures [child] using `getDryLayout` when [dry] is true, or `layout` otherwise.
  Size measureChild(RenderBox child, BoxConstraints c, bool dry) => dry
      ? child.getDryLayout(c)
      : (child..layout(c, parentUsesSize: true)).size;

  /// Sets the child's painted offset during a non-dry layout pass.
  void placeChild(RenderBox child, double dx, double dy) {
    (child.parentData! as MultiChildBoxParentData).offset = Offset(dx, dy);
  }

  /// Shared layout implementation invoked by both [computeDryLayout] and [performLayout].
  Size layoutChildren(BoxConstraints constraints, {required bool dry}) =>
      super.computeDryLayout(constraints);

  @override
  Size computeDryLayout(BoxConstraints constraints) =>
      layoutChildren(constraints, dry: true);

  @override
  void performLayout() {
    size = layoutChildren(constraints, dry: false);
  }

  @override
  double computeMinIntrinsicWidth(double height) => getChildrenAsList().fold(
    0.0,
    (w, c) => math.max(w, c.getMinIntrinsicWidth(height)),
  );

  @override
  double computeMinIntrinsicHeight(double width) =>
      computeDryLayout(BoxConstraints(maxWidth: width)).height;

  @override
  double computeMaxIntrinsicHeight(double width) =>
      computeDryLayout(BoxConstraints(maxWidth: width)).height;

  @override
  void paint(PaintingContext context, Offset offset) =>
      defaultPaint(context, offset);

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);
}

/// Render object for [LabelControlLayout]; [isStacked] reports the last layout.
class RenderLabelControlLayout extends BistreMultiChildRenderBox {
  RenderLabelControlLayout({
    required TextDirection textDirection,
    required double textScale,
    required double gap,
    required double stackGap,
    required double minLabelWidth,
    bool? forceStacked,
  }) : _textDirection = textDirection,
       _textScale = textScale,
       _gap = gap,
       _stackGap = stackGap,
       _minLabelWidth = minLabelWidth,
       _forceStacked = forceStacked;

  TextDirection _textDirection;
  double _textScale, _gap, _stackGap, _minLabelWidth;
  bool? _forceStacked;
  bool _stacked = false;

  /// Whether the last layout put the control below the label.
  bool get isStacked => _stacked;

  void update({
    required TextDirection textDirection,
    required double textScale,
    required double gap,
    required double stackGap,
    required double minLabelWidth,
    required bool? forceStacked,
  }) {
    if (textDirection == _textDirection &&
        textScale == _textScale &&
        gap == _gap &&
        stackGap == _stackGap &&
        minLabelWidth == _minLabelWidth &&
        forceStacked == _forceStacked) {
      return;
    }
    _textDirection = textDirection;
    _textScale = textScale;
    _gap = gap;
    _stackGap = stackGap;
    _minLabelWidth = minLabelWidth;
    _forceStacked = forceStacked;
    markNeedsLayout();
  }

  @override
  Size layoutChildren(BoxConstraints constraints, {required bool dry}) {
    final kids = getChildrenAsList();
    if (kids.length != 2) return constraints.smallest;
    final [label, control] = kids;
    final maxW = constraints.maxWidth;
    final controlW = math.min(
      control.getMaxIntrinsicWidth(double.infinity),
      maxW,
    );
    final labelNeed = math.min(
      label.getMaxIntrinsicWidth(double.infinity),
      _minLabelWidth * _textScale,
    );
    final stacked = _forceStacked ?? (labelNeed + _gap + controlW > maxW);
    final rtl = _textDirection == TextDirection.rtl;
    double x(double start, double w) => rtl ? maxW - start - w : start;

    late final double height;
    if (!stacked) {
      // All the room beside the label: a `Wrap`'s intrinsic width leaves out its spacing,
      // so exactly that width would wrap it onto a second line.
      final controlSize = measureChild(
        control,
        BoxConstraints(maxWidth: math.max(controlW, maxW - labelNeed - _gap)),
        dry,
      );
      final effectiveGap = controlSize.width > 0 ? _gap : 0.0;
      final labelSize = measureChild(
        label,
        BoxConstraints(
          maxWidth: math.max(0, maxW - effectiveGap - controlSize.width),
        ),
        dry,
      );
      height = math.max(labelSize.height, controlSize.height);
      if (!dry) {
        placeChild(
          label,
          x(0, labelSize.width),
          (height - labelSize.height) / 2,
        );
        placeChild(
          control,
          x(maxW - controlSize.width, controlSize.width),
          (height - controlSize.height) / 2,
        );
      }
    } else {
      final labelSize = measureChild(
        label,
        BoxConstraints(maxWidth: maxW),
        dry,
      );
      final controlSize = measureChild(
        control,
        BoxConstraints(maxWidth: maxW),
        dry,
      );
      height = labelSize.height + _stackGap + controlSize.height;
      if (!dry) {
        placeChild(label, x(0, labelSize.width), 0);
        placeChild(
          control,
          x(0, controlSize.width),
          labelSize.height + _stackGap,
        );
      }
    }
    if (!dry) _stacked = stacked;
    return constraints.constrain(Size(maxW, height));
  }

  @override
  double computeMaxIntrinsicWidth(double height) =>
      getChildrenAsList().fold(
        0.0,
        (w, c) => w + c.getMaxIntrinsicWidth(height),
      ) +
      _gap;
}
