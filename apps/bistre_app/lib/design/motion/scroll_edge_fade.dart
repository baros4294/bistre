import 'package:flutter/widgets.dart';

import '../theme/bistre_decorations.dart';
import '../theme/bistre_theme.dart';

/// Fades the leading or trailing edge of a scrolling [child] where more content lies beyond
/// it, using lightweight edge-gradient overlays (zero `ShaderMask` / `saveLayer` passes).
/// The overlays appear only when content extends beyond each edge; nothing moves or resizes.
class ScrollEdgeFade extends StatefulWidget {
  const ScrollEdgeFade({
    super.key,
    required this.child,
    this.axis = Axis.vertical,
    this.fadeColor,
    this.controller,
  });

  /// Wraps [child] in a `SingleChildScrollView` with matching [axis] and edge fades.
  factory ScrollEdgeFade.singleChild({
    Key? key,
    Axis axis = Axis.vertical,
    Color? fadeColor,
    ScrollController? controller,
    EdgeInsetsGeometry? padding,
    required Widget child,
  }) => ScrollEdgeFade(
    key: key,
    axis: axis,
    fadeColor: fadeColor,
    controller: controller,
    child: SingleChildScrollView(
      scrollDirection: axis,
      controller: controller,
      padding: padding,
      child: child,
    ),
  );

  final Widget child;
  final Axis axis;

  /// Background surface color that the edge fades into; defaults to `theme.bgSurface`.
  final Color? fadeColor;

  /// Optional controller used to seed edge-fade visibility when mounted after initial layout.
  final ScrollController? controller;

  @override
  State<ScrollEdgeFade> createState() => _ScrollEdgeFadeState();
}

class _ScrollEdgeFadeState extends State<ScrollEdgeFade> {
  /// How far into the view the fade reaches, in logical pixels.
  static const double _extentPx = 22;

  bool _moreBefore = false, _moreAfter = false;

  @override
  void initState() {
    super.initState();
    _syncFromController();
  }

  @override
  void didUpdateWidget(covariant ScrollEdgeFade oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller ||
        oldWidget.axis != widget.axis) {
      _syncFromController();
    }
  }

  void _syncFromController() {
    final c = widget.controller;
    if (c == null || !c.hasClients) return;
    final m = c.position;
    if (m.axis != widget.axis || !m.hasContentDimensions) return;
    _moreBefore = m.pixels > m.minScrollExtent + 0.5;
    _moreAfter = m.pixels < m.maxScrollExtent - 0.5;
  }

  bool _onMetrics(ScrollMetrics m) {
    if (m.axis != widget.axis) return false;
    final before = m.pixels > m.minScrollExtent + 0.5;
    final after = m.pixels < m.maxScrollExtent - 0.5;
    if (before != _moreBefore || after != _moreAfter) {
      // Metrics arrive during layout; the fade changes on the next frame.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        setState(() {
          _moreBefore = before;
          _moreAfter = after;
        });
      });
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final extent = (_extentPx * textScaleOf(context)).clamp(_extentPx, 48.0);
    final horizontal = widget.axis == Axis.horizontal;
    final solid = (widget.fadeColor ?? theme.bgSurface).withValues(alpha: 1);
    final clear = solid.withValues(alpha: 0);

    final listener = NotificationListener<ScrollMetricsNotification>(
      onNotification: (n) => n.depth == 0 && _onMetrics(n.metrics),
      child: NotificationListener<ScrollNotification>(
        onNotification: (n) => n.depth == 0 && _onMetrics(n.metrics),
        child: widget.child,
      ),
    );

    Widget fadeEdge({required bool before}) => PositionedDirectional(
      top: horizontal || before ? 0 : null,
      bottom: horizontal || !before ? 0 : null,
      start: !horizontal || before ? 0 : null,
      end: !horizontal || !before ? 0 : null,
      width: horizontal ? extent : null,
      height: horizontal ? null : extent,
      child: IgnorePointer(
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: horizontal
                  ? AlignmentDirectional.centerStart
                  : AlignmentDirectional.topCenter,
              end: horizontal
                  ? AlignmentDirectional.centerEnd
                  : AlignmentDirectional.bottomCenter,
              colors: before ? <Color>[solid, clear] : <Color>[clear, solid],
            ),
          ),
        ),
      ),
    );

    return Stack(
      fit: StackFit.passthrough,
      children: [
        listener,
        if (_moreBefore) fadeEdge(before: true),
        if (_moreAfter) fadeEdge(before: false),
      ],
    );
  }
}

/// Paints the horizontal [ScrollEdgeFade] gradients directly onto [canvas]
/// for custom `RenderBox` scroll surfaces without widget tree overhead.
void paintHorizontalScrollEdgeFade(
  Canvas canvas, {
  required double left,
  required double top,
  required double viewportWidth,
  required double height,
  required double scrollOffsetX,
  required double maxScrollExtentX,
  required double textScale,
  required Color fadeColor,
}) {
  final extent = (22.0 * textScale).clamp(22.0, 48.0);
  final solid = fadeColor.withValues(alpha: 1.0);
  final clear = solid.withValues(alpha: 0.0);
  if (scrollOffsetX > 0.5) {
    final w = extent < viewportWidth ? extent : viewportWidth;
    final rect = Rect.fromLTWH(left, top, w, height);
    final shader = LinearGradient(colors: <Color>[solid, clear])
        .createShader(rect);
    canvas.drawRect(rect, Paint()..shader = shader);
  }
  if (scrollOffsetX < maxScrollExtentX - 0.5) {
    final w = extent < viewportWidth ? extent : viewportWidth;
    final rect = Rect.fromLTWH(left + viewportWidth - w, top, w, height);
    final shader = LinearGradient(colors: <Color>[clear, solid])
        .createShader(rect);
    canvas.drawRect(rect, Paint()..shader = shader);
  }
}
