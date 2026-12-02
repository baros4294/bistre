import 'dart:math' as math;

import 'package:flutter/widgets.dart';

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
}) {
  final pad = MediaQuery.paddingOf(context);
  final insets = MediaQuery.viewInsetsOf(context);
  final rtl = Directionality.of(context) == TextDirection.rtl;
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

/// Pure-widgets directional safe-area insetter that consumes the applied
/// system bar / keyboard insets from descendant [MediaQuery] scopes so nested
/// surfaces never double-pad while allowing outer surface backgrounds to bleed
/// edge-to-edge behind translucent Android 15/16 system bars.
class BistreSafeArea extends StatelessWidget {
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
  final bool top;
  final bool bottom;
  final bool start;
  final bool end;
  final bool includeKeyboard;

  @override
  Widget build(BuildContext context) {
    final padding = bistreDirectionalSafePadding(
      context,
      top: top,
      bottom: bottom,
      start: start,
      end: end,
      includeKeyboard: includeKeyboard,
    );
    final rtl = Directionality.of(context) == TextDirection.rtl;
    Widget inner = MediaQuery.removePadding(
      context: context,
      removeTop: top,
      removeBottom: bottom,
      removeLeft: rtl ? end : start,
      removeRight: rtl ? start : end,
      child: child,
    );
    if (bottom && includeKeyboard) {
      inner = MediaQuery.removeViewInsets(
        context: context,
        removeBottom: true,
        child: inner,
      );
    }
    if (padding == EdgeInsetsDirectional.zero) return inner;
    return Padding(padding: padding, child: inner);
  }
}
