import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../theme/bistre_decorations.dart';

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

/// Default desktop inline trailing column cap when `clampedTrailing` is true.
const double kDefaultMaxTrailingWidth = 240.0;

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
    this.scaleMinLabelWidth = true,
    this.forceStacked,
    this.alignStackedControlEnd = false,
    this.maxTrailingWidth,
    this.clampedTrailing = false,
  }) : super(children: [label, control]);

  /// Space between the label and the control in a row.
  final double gap;

  /// Space between the label and the control once stacked.
  final double stackGap;

  /// The label keeps at least this much width (times the text scale when
  /// [scaleMinLabelWidth] is true) before the control drops below it; a label
  /// shorter than that only needs its own width.
  final double minLabelWidth;

  /// Whether [minLabelWidth] scales linearly with the ambient text scale.
  final bool scaleMinLabelWidth;

  /// When non-null, overrides per-row auto-stacking so a group of sibling rows aligns uniformly.
  final bool? forceStacked;

  /// When true, pins the control to the far end (instead of start) when stacked below the label.
  final bool alignStackedControlEnd;

  /// Optional maximum inline width for [control] on desktop; automatically ignored
  /// (expanding up to full row width) when stacked on phones or large text scales.
  final double? maxTrailingWidth;

  /// Convenience shorthand clamping inline [control] width to [kDefaultMaxTrailingWidth]
  /// unless [maxTrailingWidth] is set; ignored when stacked.
  final bool clampedTrailing;

  _LabelControlCfg _cfg(BuildContext context) => (
    dir: Directionality.of(context),
    scale: textScaleOf(context),
    gap: gap,
    stackGap: stackGap,
    minLabelW: minLabelWidth,
    scaleMinLabelW: scaleMinLabelWidth,
    forceStacked: forceStacked,
    alignStackedControlEnd: alignStackedControlEnd,
    maxTrailingW:
        maxTrailingWidth ?? (clampedTrailing ? kDefaultMaxTrailingWidth : null),
  );

  @override
  RenderLabelControlLayout createRenderObject(BuildContext context) =>
      RenderLabelControlLayout(_cfg(context));

  @override
  void updateRenderObject(
    BuildContext context,
    RenderLabelControlLayout renderObject,
  ) => renderObject.cfg = _cfg(context);
}

typedef _LabelControlCfg = ({
  TextDirection dir,
  double scale,
  double gap,
  double stackGap,
  double minLabelW,
  bool scaleMinLabelW,
  bool? forceStacked,
  bool alignStackedControlEnd,
  double? maxTrailingW,
});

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
  RenderLabelControlLayout(this._cfg);

  _LabelControlCfg _cfg;
  bool _stacked = false;

  /// Whether the last layout put the control below the label.
  bool get isStacked => _stacked;

  set cfg(_LabelControlCfg v) {
    if (v == _cfg) return;
    _cfg = v;
    markNeedsLayout();
  }

  @override
  Size layoutChildren(BoxConstraints constraints, {required bool dry}) {
    final kids = getChildrenAsList();
    if (kids.length != 2) return constraints.smallest;
    final [label, control] = kids;
    final maxW = constraints.maxWidth;
    final (
      :dir,
      :scale,
      :gap,
      :stackGap,
      :minLabelW,
      :scaleMinLabelW,
      :forceStacked,
      :alignStackedControlEnd,
      :maxTrailingW,
    ) = _cfg;
    final finiteW = maxW.isFinite;
    final inlineCap = maxTrailingW == null
        ? null
        : maxTrailingW * scale.clamp(1.0, kMaxTextScaledWidthFactor);
    final rawControlW = control.getMaxIntrinsicWidth(double.infinity);
    final cappedControlW = inlineCap == null
        ? rawControlW
        : math.min(rawControlW, inlineCap);
    final controlW = finiteW ? math.min(cappedControlW, maxW) : cappedControlW;
    final labelNeed = math.min(
      label.getMaxIntrinsicWidth(double.infinity),
      scaleMinLabelW ? minLabelW * scale : minLabelW,
    );
    final intrinsicGap = controlW > 0 ? gap : 0.0;
    final stacked =
        forceStacked ?? (finiteW && labelNeed + intrinsicGap + controlW > maxW);
    final rtl = dir == TextDirection.rtl;

    late final double width, height;
    if (!stacked) {
      final availControlW = finiteW
          ? math.max(controlW, maxW - labelNeed - intrinsicGap)
          : double.infinity;
      final controlMaxW = inlineCap == null
          ? availControlW
          : math.min(availControlW, inlineCap);
      final controlSize = measureChild(
        control,
        BoxConstraints(maxWidth: controlMaxW),
        dry,
      );
      final effectiveGap = controlSize.width > 0 ? gap : 0.0;
      final labelMaxW = finiteW
          ? math.max(0.0, maxW - effectiveGap - controlSize.width)
          : double.infinity;
      final labelSize = measureChild(
        label,
        BoxConstraints(maxWidth: labelMaxW),
        dry,
      );
      width = finiteW
          ? maxW
          : labelSize.width + effectiveGap + controlSize.width;
      height = math.max(labelSize.height, controlSize.height);
      final constrained = constraints.constrain(Size(width, height));
      if (!dry) {
        double x(double start, double w) =>
            rtl ? constrained.width - start - w : start;
        placeChild(
          label,
          x(0, labelSize.width),
          (constrained.height - labelSize.height) / 2,
        );
        placeChild(
          control,
          x(constrained.width - controlSize.width, controlSize.width),
          (constrained.height - controlSize.height) / 2,
        );
        _stacked = stacked;
      }
      return constrained;
    }
    final labelSize = measureChild(label, BoxConstraints(maxWidth: maxW), dry);
    final controlSize = measureChild(
      control,
      BoxConstraints(maxWidth: maxW),
      dry,
    );
    final effectiveStackGap = (labelSize.height > 0 && controlSize.height > 0)
        ? stackGap
        : 0.0;
    width = finiteW ? maxW : math.max(labelSize.width, controlSize.width);
    height = labelSize.height + effectiveStackGap + controlSize.height;
    final constrained = constraints.constrain(Size(width, height));
    if (!dry) {
      double x(double start, double w) =>
          rtl ? constrained.width - start - w : start;
      final topOffset = math.max(0.0, (constrained.height - height) / 2);
      placeChild(label, x(0, labelSize.width), topOffset);
      placeChild(
        control,
        x(
          alignStackedControlEnd ? constrained.width - controlSize.width : 0,
          controlSize.width,
        ),
        topOffset + labelSize.height + effectiveStackGap,
      );
      _stacked = stacked;
    }
    return constrained;
  }

  @override
  double computeMaxIntrinsicWidth(double height) {
    final kids = getChildrenAsList();
    if (kids.length != 2) return 0.0;
    final labelW = kids[0].getMaxIntrinsicWidth(height);
    final controlW = kids[1].getMaxIntrinsicWidth(height);
    if (_cfg.forceStacked == true) return math.max(labelW, controlW);
    final effectiveGap = (labelW > 0 && controlW > 0) ? _cfg.gap : 0.0;
    return labelW + effectiveGap + controlW;
  }
}
