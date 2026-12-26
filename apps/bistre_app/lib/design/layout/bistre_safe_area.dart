import 'dart:math' as math;

import 'package:flutter/widgets.dart';

EdgeInsetsDirectional _resolveDirectionalSafePadding({
  required EdgeInsets pad,
  required EdgeInsets insets,
  required bool rtl,
  required bool top,
  required bool bottom,
  required bool start,
  required bool end,
  required bool includeKeyboard,
}) {
  final startPad = rtl ? pad.right : pad.left;
  final endPad = rtl ? pad.left : pad.right;
  final bottomPad = includeKeyboard
      ? math.max(pad.bottom, insets.bottom)
      : pad.bottom;
  return EdgeInsetsDirectional.fromSTEB(
    start ? startPad : 0,
    top ? pad.top : 0,
    end ? endPad : 0,
    bottom ? bottomPad : 0,
  );
}

/// Resolves directional safe-area padding from physical [MediaQuery.paddingOf]
/// (mirroring left/right display cutouts in RTL) and optionally avoids the
/// software keyboard via `max(pad.bottom, viewInsets.bottom)`.
EdgeInsetsDirectional bistreDirectionalSafePadding(
  BuildContext context, {
  bool top = true,
  bool bottom = true,
  bool start = true,
  bool end = true,
  bool includeKeyboard = false,
}) => _resolveDirectionalSafePadding(
  pad: MediaQuery.paddingOf(context),
  insets: MediaQuery.viewInsetsOf(context),
  rtl: Directionality.of(context) == TextDirection.rtl,
  top: top,
  bottom: bottom,
  start: start,
  end: end,
  includeKeyboard: includeKeyboard,
);

/// Pure-widgets directional safe-area insetter that consumes the applied
/// system bar / keyboard insets from descendant [MediaQuery] scopes so nested
/// surfaces never double-pad while allowing outer surface backgrounds to bleed
/// edge-to-edge behind translucent Android 15/16 system bars.
class BistreSafeArea extends StatefulWidget {
  const BistreSafeArea({
    super.key,
    required this.child,
    this.top = true,
    this.bottom = true,
    this.start = true,
    this.end = true,
    this.includeKeyboard = false,
  });

  final Widget child;
  final bool top, bottom, start, end, includeKeyboard;

  @override
  State<BistreSafeArea> createState() => _BistreSafeAreaState();
}

class _BistreSafeAreaState extends State<BistreSafeArea> {
  final GlobalKey _childKey = GlobalKey(debugLabel: 'bistre_safe_area_child');

  @override
  Widget build(BuildContext context) {
    final pad = MediaQuery.paddingOf(context);
    final insets = widget.includeKeyboard
        ? MediaQuery.viewInsetsOf(context)
        : EdgeInsets.zero;
    final rtl = Directionality.of(context) == TextDirection.rtl;
    final padding = _resolveDirectionalSafePadding(
      pad: pad,
      insets: insets,
      rtl: rtl,
      top: widget.top,
      bottom: widget.bottom,
      start: widget.start,
      end: widget.end,
      includeKeyboard: widget.includeKeyboard,
    );
    final keyedChild = KeyedSubtree(key: _childKey, child: widget.child);
    if (padding == EdgeInsetsDirectional.zero) {
      return Padding(padding: EdgeInsetsDirectional.zero, child: keyedChild);
    }
    final media = MediaQuery.of(context);
    var nextData = media.removePadding(
      removeTop: widget.top,
      removeBottom: widget.bottom,
      removeLeft: rtl ? widget.end : widget.start,
      removeRight: rtl ? widget.start : widget.end,
    );
    if (widget.bottom && widget.includeKeyboard) {
      nextData = nextData.removeViewInsets(removeBottom: true);
    }
    return Padding(
      padding: padding,
      child: MediaQuery(data: nextData, child: keyedChild),
    );
  }
}
