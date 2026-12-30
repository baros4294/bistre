import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../motion/bistre_motion_widgets.dart';
import '../motion/scroll_edge_fade.dart';
import '../primitives/folio_surfaces.dart' show BistreScaffoldBody;
import '../primitives/ink_primitives.dart';
import '../theme/bistre_decorations.dart';
import '../theme/bistre_theme.dart';
import 'hover_hint.dart';
import 'overlay_focus_trap.dart';
import 'popover_geometry.dart';

export '../primitives/folio_overlay.dart' show anchoredPopoverTrigger;
export 'overlay_focus_trap.dart';
export 'popover_geometry.dart';

part 'bistre_anchored_popover.dart';

/// Safely resolves the localized dismiss label (`shell.dismiss`) even in bare widget tests.
String? overlayDismissLabel(BuildContext context) => context
    .dependOnInheritedWidgetOfExactType<BistreLocalizations>()
    ?.notifier
    ?.t(L10nKey.shellDismiss);

/// Accessible full-bleed dismiss scrim paired with `BlockSemantics` across overlays.
Widget overlayDismissBackdrop(
  BuildContext context, {
  required VoidCallback? onDismiss,
  HitTestBehavior behavior = HitTestBehavior.opaque,
  bool dismissOnSecondaryTap = false,
  Color? color,
  Widget? child,
}) => Semantics(
  button: true,
  label: overlayDismissLabel(context),
  onTap: onDismiss,
  child: GestureDetector(
    behavior: behavior,
    onTap: onDismiss,
    onSecondaryTap: dismissOnSecondaryTap ? onDismiss : null,
    child:
        child ??
        (color == null ? const SizedBox.expand() : ColoredBox(color: color)),
  ),
);

/// Restores keyboard focus to [node] on the next frame if it is still mounted and focusable.
void restoreFocusNextFrame(FocusNode? node, {bool onlyIfUnclaimed = false}) {
  if (node == null) return;
  WidgetsBinding.instance.addPostFrameCallback((_) {
    final current = FocusManager.instance.primaryFocus;
    if (onlyIfUnclaimed &&
        current != null &&
        current != FocusManager.instance.rootScope) {
      return;
    }
    if (node.context?.mounted == true && node.canRequestFocus) {
      node.requestFocus();
    }
  });
}

/// Effectful shell over [PopoverGeometry] that reads `MediaQuery` and `RenderBox` bounds.
abstract final class PopoverPlacement {
  static const double margin = 12, headerClearance = 48;

  static RenderBox? mountedBoxOf(BuildContext? ctx) {
    final box = ctx != null && ctx.mounted ? ctx.findRenderObject() : null;
    return box is RenderBox && box.hasSize && box.attached && !box.size.isEmpty
        ? box
        : null;
  }

  static double popoverWidthFor(
    BuildContext context,
    double preferred, {
    bool scaleWithText = true,
  }) => PopoverGeometry.popoverWidth(
    preferredWidth: scaleWithText
        ? textScaledWidth(context, preferred)
        : preferred,
    viewportWidth: MediaQuery.sizeOf(context).width,
    margin: margin,
  );

  static double popoverShiftFor(
    BuildContext anchor, {
    required double width,
    required bool alignStart,
  }) {
    final box = mountedBoxOf(anchor);
    if (box == null) return 0;
    return PopoverGeometry.horizontalShift(
      anchorLeft: box.localToGlobal(Offset.zero).dx,
      anchorWidth: box.size.width,
      popoverWidth: width,
      viewportWidth: MediaQuery.sizeOf(anchor).width,
      margin: margin,
      alignStart: alignStart,
      rtl: Directionality.of(anchor) == TextDirection.rtl,
    );
  }

  static ({bool openBelow, double maxHeight}) verticalPlacementFor(
    BuildContext anchor, {
    BuildContext? verticalAnchor,
    double preferredMaxHeight = 460,
    double minAboveBeforeFlip = 360,
    bool preferAbove = false,
    bool preferBelow = false,
    double verticalGap = 8,
  }) {
    if (!anchor.mounted) {
      return (openBelow: preferBelow, maxHeight: preferredMaxHeight);
    }
    final padding = MediaQuery.paddingOf(anchor);
    final scale = math.max(1.0, textScaleOf(anchor));
    final headerReserve = scale >= kHeaderStackTextScale
        ? math.max(headerClearance * scale, 108.0)
        : headerClearance * scale;
    final bodyBounds = BistreScaffoldBody.boundsOf(anchor);
    final box = mountedBoxOf(anchor);
    final topY = box?.localToGlobal(Offset.zero).dy;
    final viewportBottom =
        MediaQuery.sizeOf(anchor).height -
        MediaQuery.viewInsetsOf(anchor).bottom -
        padding.bottom;
    return PopoverGeometry.verticalPlacement(
      usableTop: bodyBounds != null
          ? math.max(padding.top + margin, bodyBounds.top + margin)
          : padding.top + headerReserve + margin,
      usableBottom: bodyBounds != null
          ? math.min(viewportBottom, bodyBounds.bottom)
          : viewportBottom,
      anchorTop: topY,
      anchorBottom: topY != null ? topY + box!.size.height : null,
      verticalAnchorTop: mountedBoxOf(verticalAnchor)
          ?.localToGlobal(Offset.zero)
          .dy,
      preferredMaxHeight: preferredMaxHeight,
      minAboveBeforeFlip: minAboveBeforeFlip,
      preferAbove: preferAbove,
      preferBelow: preferBelow,
      verticalGap: verticalGap,
      margin: margin,
    );
  }

  static ({double width, double maxHeight, Offset offset}) sidePlacementFor(
    BuildContext context, {
    required BuildContext? anchorContext,
    required TextDirection dir,
    required double preferredWidth,
    required double minBesideWidth,
    required double preferredMaxHeight,
    required double gap,
  }) {
    final box = mountedBoxOf(anchorContext);
    return PopoverGeometry.sidePlacement(
      viewportSize: MediaQuery.sizeOf(context),
      viewportPadding: MediaQuery.paddingOf(context),
      keyboardInset: MediaQuery.viewInsetsOf(context).bottom,
      direction: dir,
      anchorRect: box == null
          ? null
          : box.localToGlobal(Offset.zero) & box.size,
      preferredWidth: preferredWidth,
      minBesideWidth: minBesideWidth,
      preferredMaxHeight: preferredMaxHeight,
      gap: gap,
      margin: margin,
    );
  }
}
