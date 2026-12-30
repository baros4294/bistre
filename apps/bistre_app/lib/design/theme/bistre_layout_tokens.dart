import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Canonical corner radii for Bistre surfaces, cards, controls, chips, and pills.
abstract final class BistreRadius {
  static const double r4 = 4, r6 = 6, r8 = 8, r10 = 10;
  static const double r12 = 12, r14 = 14, r16 = 16, pill = 999;

  static const BorderRadius tiny = BorderRadius.all(Radius.circular(r4)),
      chip = BorderRadius.all(Radius.circular(r6)),
      control = BorderRadius.all(Radius.circular(r8)),
      card = BorderRadius.all(Radius.circular(r10)),
      surface = BorderRadius.all(Radius.circular(r12)),
      modal = BorderRadius.all(Radius.circular(r14)),
      sheet = BorderRadius.all(Radius.circular(r16)),
      full = BorderRadius.all(Radius.circular(pill));

  /// Derives a uniform [BorderRadius] from a canonical [BistreRadius] token.
  static BorderRadius circular(double r) =>
      BorderRadius.all(Radius.circular(r));

  /// Computes a concentric inner [BorderRadius] inset inside a bordered surface.
  static BorderRadius concentric(double outer, double inset) =>
      circular((outer - inset).clamp(0.0, double.infinity));
}

/// 8pt spacing scale and layout geometry constants.
class BistreSpacing {
  const BistreSpacing._();

  static const double s4 = 4, s8 = 8, s12 = 12, s16 = 16, s24 = 24, s32 = 32;
  static const double topBarHeight = 52;
  static const double sidebarWidth = 260,
      sidebarExpandedWidth = 248,
      sidebarMinWidth = 220,
      sidebarMaxWidth = 320;
  static const double inspectorWidth = 312,
      workbenchWidth = 320,
      workbenchMinWidth = 260,
      workbenchMaxWidth = 520;
  static const double subagentDockedWidth = 360,
      subagentDockedMinWidth = 280,
      subagentDockedMaxWidth = 520;
  static const double settingsNavMinWidth = 220, settingsNavMaxWidth = 400;

  /// Canonical prose/composer, code breakout, split-compare breakout, and Settings rails.
  static const double readingWidthMin = 600,
      readingWidthDefault = 720,
      readingWidthMax = 1120,
      codeRailMaxWidth = 800,
      compareRailMaxWidth = 960,
      settingsRailMaxWidth = 720;

  /// Returns MD3 canonical sidebar width (`248 dp` on Expanded `840-1199 dp`, `260 dp` otherwise).
  static double sidebarDefaultWidthFor(double viewportWidth) =>
      viewportWidth >= 840.0 && viewportWidth < 1200.0
      ? sidebarExpandedWidth
      : sidebarWidth;

  /// Clamps a breakout rail (prose `720`, code `800`, split compare `960`) inside [viewportWidth].
  static double railWidthFor(
    double viewportWidth, {
    double maxWidth = readingWidthDefault,
    double horizontalGutter = 48.0,
  }) => math.min(maxWidth, math.max(0.0, viewportWidth - horizontalGutter));

  static EdgeInsetsDirectional sym(double h, [double v = 0]) =>
      EdgeInsetsDirectional.symmetric(horizontal: h, vertical: v);
  static EdgeInsetsDirectional symV(double v) =>
      EdgeInsetsDirectional.symmetric(vertical: v);
  static EdgeInsetsDirectional xy(double h, double v) =>
      EdgeInsetsDirectional.symmetric(horizontal: h, vertical: v);
  static EdgeInsetsDirectional steb(double s, double t, double e, double b) =>
      EdgeInsetsDirectional.fromSTEB(s, t, e, b);
  static EdgeInsetsDirectional only({
    double s = 0,
    double t = 0,
    double e = 0,
    double b = 0,
  }) => EdgeInsetsDirectional.only(start: s, top: t, end: e, bottom: b);
}

/// Shorthand for wrapping a widget in [Padding] without nesting boilerplate.
extension BistreEdgeInsetsPad on EdgeInsetsGeometry {
  Widget pad(Widget child) => Padding(padding: this, child: child);
}

/// Shorthand layout wrappers for [Expanded], [Flexible], and [ConstrainedBox].
extension BistreWidgetLayout on Widget {
  Widget get exp => Expanded(child: this);
  Widget get flexible => Flexible(child: this);
  Widget get centered => Center(child: this);
  Widget align(AlignmentGeometry alignment) =>
      Align(alignment: alignment, child: this);

  /// Centers [this] inside a responsive rail bounded by [maxWidth] (`720` prose, `800` code, `960` compare).
  Widget rail({
    double maxWidth = BistreSpacing.readingWidthDefault,
    AlignmentGeometry alignment = AlignmentDirectional.topCenter,
  }) => Align(
    alignment: alignment,
    child: ConstrainedBox(
      constraints: BoxConstraints(maxWidth: maxWidth),
      child: this,
    ),
  );

  Widget constrain({
    double minWidth = 0,
    double maxWidth = double.infinity,
    double minHeight = 0,
    double maxHeight = double.infinity,
  }) => ConstrainedBox(
    constraints: BoxConstraints(
      minWidth: minWidth,
      maxWidth: maxWidth,
      minHeight: minHeight,
      maxHeight: maxHeight,
    ),
    child: this,
  );
}

Border? _optBorder(Color? color, double width) =>
    color == null ? null : Border.all(color: color, width: width);

/// Rounded surface decoration with optional border and shadow.
BoxDecoration bistreBox({
  Color? color,
  Color? borderColor,
  double borderWidth = 1,
  BorderRadius? radius,
  List<BoxShadow>? boxShadow,
}) => BoxDecoration(
  color: color,
  borderRadius: radius ?? BistreRadius.control,
  border: _optBorder(borderColor, borderWidth),
  boxShadow: boxShadow,
);

/// Shorthand for a [DecoratedBox] with optional color, radius, border, shadow, and padding.
Widget bistrePanel(
  Color? color, {
  Key? key,
  BorderRadiusGeometry? radius,
  Color? border,
  double borderWidth = 1,
  List<BoxShadow>? boxShadow,
  EdgeInsetsGeometry? padding,
  Widget? child,
}) => DecoratedBox(
  key: key,
  decoration: BoxDecoration(
    color: color,
    borderRadius: radius,
    border: _optBorder(border, borderWidth),
    boxShadow: boxShadow,
  ),
  child: padding != null && child != null ? padding.pad(child) : child,
);

/// Circular dot or swatch with optional border and shadow.
Widget bistreDot(
  Color color,
  double size, {
  Color? border,
  double borderWidth = 1,
  List<BoxShadow>? boxShadow,
}) => SizedBox.square(
  dimension: size,
  child: DecoratedBox(
    decoration: BoxDecoration(
      color: color,
      shape: BoxShape.circle,
      border: _optBorder(border, borderWidth),
      boxShadow: boxShadow,
    ),
  ),
);

/// Shorthand for a [Column] (`MainAxisSize.min` by default), stretched or start-aligned.
Widget bistreColumn(
  List<Widget> children, {
  double spacing = 0,
  bool max = false,
  bool start = false,
}) => Column(
  mainAxisSize: max ? MainAxisSize.max : MainAxisSize.min,
  crossAxisAlignment: start
      ? CrossAxisAlignment.start
      : CrossAxisAlignment.stretch,
  spacing: spacing,
  children: children,
);

/// Shorthand for a tight [Row] (`MainAxisSize.min` by default).
Widget bistreRow(
  List<Widget> children, {
  double spacing = 0,
  bool max = false,
  CrossAxisAlignment crossAxisAlignment = CrossAxisAlignment.center,
}) => Row(
  mainAxisSize: max ? MainAxisSize.max : MainAxisSize.min,
  crossAxisAlignment: crossAxisAlignment,
  spacing: spacing,
  children: children,
);

/// Shared vertical list helper for growable collections that must stack vertically.
Widget bistreVerticalList(
  List<Widget> children, {
  Key? key,
  double spacing = BistreSpacing.s4,
  bool stretch = false,
  EdgeInsetsGeometry? padding,
}) {
  final list = Column(
    key: key,
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: stretch
        ? CrossAxisAlignment.stretch
        : CrossAxisAlignment.start,
    spacing: spacing,
    children: children,
  );
  return padding == null ? list : padding.pad(list);
}

/// Shorthand for a [Wrap] whose default `runSpacing` matches `spacing`.
Widget bistreWrap(
  List<Widget> children, {
  double spacing = 0,
  double? runSpacing,
  WrapAlignment alignment = WrapAlignment.start,
  bool center = false,
  WrapCrossAlignment? crossAxisAlignment,
}) => Wrap(
  spacing: spacing,
  runSpacing: runSpacing ?? spacing,
  alignment: alignment,
  crossAxisAlignment:
      crossAxisAlignment ??
      (center ? WrapCrossAlignment.center : WrapCrossAlignment.start),
  children: children,
);

/// Supplies explicit intrinsic size hints for controls whose child uses [LayoutBuilder].
class BistreIntrinsicHintBox extends SingleChildRenderObjectWidget {
  const BistreIntrinsicHintBox({
    super.key,
    required this.intrinsicSize,
    required super.child,
  });

  final Size intrinsicSize;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderIntrinsicHintBox(intrinsicSize);

  @override
  void updateRenderObject(BuildContext _, covariant RenderObject r) =>
      (r as _RenderIntrinsicHintBox).intrinsicSize = intrinsicSize;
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
