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
}) {
  return _resolveDirectionalSafePadding(
    pad: MediaQuery.paddingOf(context),
    insets: MediaQuery.viewInsetsOf(context),
    rtl: Directionality.of(context) == TextDirection.rtl,
    top: top,
    bottom: bottom,
    start: start,
    end: end,
    includeKeyboard: includeKeyboard,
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
    final media = MediaQuery.of(context);
    final rtl = Directionality.of(context) == TextDirection.rtl;
    final padding = _resolveDirectionalSafePadding(
      pad: media.padding,
      insets: media.viewInsets,
      rtl: rtl,
      top: top,
      bottom: bottom,
      start: start,
      end: end,
      includeKeyboard: includeKeyboard,
    );
    var nextData = media.removePadding(
      removeTop: top,
      removeBottom: bottom,
      removeLeft: rtl ? end : start,
      removeRight: rtl ? start : end,
    );
    if (bottom && includeKeyboard) {
      nextData = nextData.removeViewInsets(removeBottom: true);
    }
    // Keep Padding -> MediaQuery stable in the element tree regardless of inset values;
    // omitting Padding when insets are zero swaps element types when the soft keyboard
    // opens or closes, unmounting descendants and resetting focus and scroll offset.
    return Padding(
      padding: padding,
      child: MediaQuery(data: nextData, child: child),
    );
  }
}
