import 'package:flutter/widgets.dart';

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

  @override
  State<ScrollEdgeFade> createState() => _ScrollEdgeFadeState();
}

class _ScrollEdgeFadeState extends State<ScrollEdgeFade> {
  /// How far into the view the fade reaches, in logical pixels.
  static const double _extentPx = 22;

  bool _moreBefore = false;
  bool _moreAfter = false;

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

    return Stack(
      fit: StackFit.passthrough,
      children: [
        listener,
        if (_moreBefore)
          PositionedDirectional(
            top: 0,
            bottom: horizontal ? 0 : null,
            start: 0,
            end: horizontal ? null : 0,
            width: horizontal ? _extentPx : null,
            height: horizontal ? null : _extentPx,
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
                    colors: <Color>[solid, clear],
                  ),
                ),
              ),
            ),
          ),
        if (_moreAfter)
          PositionedDirectional(
            top: horizontal ? 0 : null,
            bottom: 0,
            start: horizontal ? null : 0,
            end: 0,
            width: horizontal ? _extentPx : null,
            height: horizontal ? null : _extentPx,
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
                    colors: <Color>[clear, solid],
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}
