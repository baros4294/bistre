import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../motion/bistre_motion_widgets.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_theme.dart';
import 'hover_hint.dart';

/// Shared LIFO registry of currently open anchored popovers so Android Back and Escape
/// dismiss the topmost popover before closing panels or exiting the app.
abstract final class AnchoredPopoverRegistry {
  static final List<VoidCallback> _stack = <VoidCallback>[];

  /// Registers [onDismiss] as the topmost active popover.
  static void register(VoidCallback onDismiss) {
    _stack.remove(onDismiss);
    _stack.add(onDismiss);
  }

  /// Removes [onDismiss] when a popover closes or disposes.
  static void unregister(VoidCallback onDismiss) {
    _stack.remove(onDismiss);
  }

  /// Whether at least one anchored popover is currently open.
  static bool get hasOpen => _stack.isNotEmpty;

  /// Dismisses any active hover hint or the topmost open popover and returns `true`.
  static bool dismissTop() {
    if (HoverHint.dismissActive()) return true;
    if (_stack.isEmpty) return false;
    final top = _stack.removeLast();
    top();
    return true;
  }
}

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
void restoreFocusNextFrame(FocusNode? node) {
  if (node == null) return;
  WidgetsBinding.instance.addPostFrameCallback((_) {
    final ctx = node.context;
    if (ctx != null && ctx.mounted && node.canRequestFocus) {
      node.requestFocus();
    }
  });
}

/// Keeps an anchored popover on screen: a popover that starts (or ends) at its trigger can run
/// past the window edge on a phone. [popoverWidthFor] caps the width to the window, and
/// [popoverShiftFor] returns the horizontal offset that moves the popover back inside.
abstract final class PopoverPlacement {
  /// Space kept between a popover and the window edge.
  static const double margin = 12;

  /// [preferred] capped to the window width less the margins.
  static double popoverWidthFor(BuildContext context, double preferred) =>
      math.max(
        0,
        math.min(preferred, MediaQuery.sizeOf(context).width - 2 * margin),
      );

  /// Horizontal offset for a popover of [width] whose start ([alignStart]) or end edge is
  /// aligned with the same edge of the trigger owning [anchor], so it stays fully on screen.
  /// Zero until the trigger has been laid out.
  static double popoverShiftFor(
    BuildContext anchor, {
    required double width,
    required bool alignStart,
  }) {
    final box = anchor.findRenderObject();
    if (box is! RenderBox || !box.hasSize || !box.attached) return 0;
    final screen = MediaQuery.sizeOf(anchor).width;
    final rtl = Directionality.of(anchor) == TextDirection.rtl;
    final left = box.localToGlobal(Offset.zero).dx;
    final right = left + box.size.width;
    // The popover's left edge as anchored.
    final atLeft = alignStart != rtl;
    final placed = atLeft ? left : right - width;
    final maxLeft = math.max(margin, screen - margin - width);
    final clamped = placed.clamp(margin, maxLeft);
    return clamped - placed;
  }

  /// Vertical placement for a popover anchored to [anchor]: opens above by default, or
  /// flips below when the trigger sits near the middle/top of the window (e.g. centered
  /// empty-chat composer) with more room underneath, and caps height to stay clear of the
  /// soft keyboard (`viewInsets.bottom`) and status bar (`padding.top`).
  static ({bool openBelow, double maxHeight}) verticalPlacementFor(
    BuildContext anchor, {
    double preferredMaxHeight = 460,
    double minAboveBeforeFlip = 360,
    bool preferAbove = false,
    bool preferBelow = false,
  }) {
    final mq = MediaQuery.of(anchor);
    final screenH = mq.size.height;
    final usableBottom = screenH - mq.viewInsets.bottom - mq.padding.bottom;
    final usableTop = mq.padding.top + margin;
    final box = anchor.findRenderObject();
    if (box is! RenderBox || !box.hasSize || !box.attached) {
      return (
        openBelow: preferBelow,
        maxHeight: math.min(
          preferredMaxHeight,
          math.max(0.0, (usableBottom - usableTop) * 0.7),
        ),
      );
    }
    final topY = box.localToGlobal(Offset.zero).dy;
    final bottomY = topY + box.size.height;
    final spaceAbove = math.max(0.0, topY - usableTop - 8);
    final spaceBelow = math.max(0.0, usableBottom - bottomY - margin - 8);
    final openBelow = preferBelow
        ? (spaceBelow >= math.min(preferredMaxHeight, 220.0) ||
              spaceBelow >= spaceAbove)
        : preferAbove
        ? spaceAbove < 140 && spaceBelow > spaceAbove
        : spaceAbove < minAboveBeforeFlip && spaceBelow > spaceAbove;
    final avail = openBelow ? spaceBelow : spaceAbove;
    return (
      openBelow: openBelow,
      maxHeight: math.min(preferredMaxHeight, math.max(0.0, avail)),
    );
  }

  /// Places a popover beside a vertical rail anchor ([anchorContext]), clamped to safe viewport bounds.
  static ({double width, double maxHeight, Offset offset}) sidePlacementFor(
    BuildContext context, {
    required BuildContext? anchorContext,
    required TextDirection dir,
    required double preferredWidth,
    required double minBesideWidth,
    required double preferredMaxHeight,
    required double gap,
  }) {
    final mq = MediaQuery.of(context);
    final rtl = dir == TextDirection.rtl;
    final minX = math.max(margin, mq.padding.left + margin);
    final maxX = math.max(
      minX,
      mq.size.width - math.max(margin, mq.padding.right + margin),
    );
    final fullW = math.max(0.0, maxX - minX);
    final minY = mq.padding.top + margin;
    final maxY = math.max(
      minY,
      mq.size.height -
          math.max(mq.padding.bottom, mq.viewInsets.bottom) -
          margin,
    );
    final maxH = math.min(preferredMaxHeight, math.max(0.0, maxY - minY));
    final baseDx = rtl ? gap : -gap;
    final box = anchorContext?.findRenderObject();
    if (box is! RenderBox || !box.hasSize || !box.attached) {
      return (
        width: math.min(preferredWidth, fullW),
        maxHeight: maxH,
        offset: Offset(baseDx, 0),
      );
    }
    final origin = box.localToGlobal(Offset.zero);
    final railEnd = origin.dx + box.size.width;
    final beside = rtl ? maxX - (railEnd + gap) : origin.dx - gap - minX;
    final width = math.min(
      preferredWidth,
      beside >= minBesideWidth ? beside : fullW,
    );
    final placedX = rtl ? railEnd + gap : origin.dx - gap - width;
    final clampedX = placedX.clamp(minX, math.max(minX, maxX - width));
    final centerY = origin.dy + box.size.height / 2;
    final clampedY = maxY - minY >= maxH
        ? centerY.clamp(minY + maxH / 2, maxY - maxH / 2)
        : (minY + maxY) / 2;
    return (
      width: width,
      maxHeight: maxH,
      offset: Offset(baseDx + clampedX - placedX, clampedY - centerY),
    );
  }
}

/// Reusable anchored popover shell owning `LayerLink`, accessible dismiss scrim, placement math,
/// `AnchoredPopoverRegistry`, `FocusScope` trap + focus restore, `BlockSemantics`, and chrome.
class BistreAnchoredPopover extends StatefulWidget {
  const BistreAnchoredPopover({
    super.key,
    required this.anchorContext,
    required this.link,
    required this.onDismiss,
    required this.preferredWidth,
    required this.child,
    this.minWidth,
    this.preferredMaxHeight = 460,
    this.minAboveBeforeFlip = 360,
    this.alignStart = true,
    this.preferAbove = false,
    this.preferBelow = false,
    this.reduceMotionOverride = false,
    this.padding = defaultPadding,
    this.surfaceKey,
    this.borderRadius = BistreRadius.r12,
    this.verticalGap = 8,
    this.autofocus = true,
    this.onSurfaceHoverChanged,
  });

  static const EdgeInsetsDirectional defaultPadding =
      EdgeInsetsDirectional.fromSTEB(14, 12, 14, 12);

  final BuildContext anchorContext;
  final LayerLink link;
  final VoidCallback onDismiss;
  final double preferredWidth;
  final double? minWidth;
  final double preferredMaxHeight;
  final double minAboveBeforeFlip;
  final bool alignStart;
  final bool preferAbove;
  final bool preferBelow;
  final bool reduceMotionOverride;
  final EdgeInsetsGeometry padding;
  final Key? surfaceKey;
  final double borderRadius;
  final double verticalGap;
  final bool autofocus;
  final ValueChanged<bool>? onSurfaceHoverChanged;
  final Widget child;

  @override
  State<BistreAnchoredPopover> createState() => _BistreAnchoredPopoverState();
}

class _BistreAnchoredPopoverState extends State<BistreAnchoredPopover> {
  final FocusScopeNode _scope = FocusScopeNode(
    debugLabel: 'bistre_anchored_popover',
  );
  FocusNode? _returnFocus;
  bool _restored = false;
  bool _keyHandlerRegistered = false;

  @override
  void initState() {
    super.initState();
    if (widget.autofocus) {
      _returnFocus = FocusManager.instance.primaryFocus;
    } else {
      _setHardwareKeyHandler(true);
    }
    AnchoredPopoverRegistry.register(_dismiss);
  }

  @override
  void didUpdateWidget(BistreAnchoredPopover oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.autofocus && widget.autofocus) {
      _setHardwareKeyHandler(false);
      _returnFocus ??= FocusManager.instance.primaryFocus;
      _scope.requestFocus();
    } else if (oldWidget.autofocus && !widget.autofocus) {
      _setHardwareKeyHandler(true);
    }
  }

  void _setHardwareKeyHandler(bool active) {
    if (active == _keyHandlerRegistered) return;
    _keyHandlerRegistered = active;
    if (active) {
      HardwareKeyboard.instance.addHandler(_handleHardwareKey);
    } else {
      HardwareKeyboard.instance.removeHandler(_handleHardwareKey);
    }
  }

  bool _handleHardwareKey(KeyEvent event) {
    if (event is! KeyDownEvent || isPrimaryFocusImeComposing()) return false;
    if (event.logicalKey != LogicalKeyboardKey.escape) return false;
    _dismiss();
    return true;
  }

  void _restoreFocus() {
    if (_restored) return;
    _restored = true;
    final back = _returnFocus;
    _returnFocus = null;
    if (back != null) restoreFocusNextFrame(back);
  }

  void _dismiss() {
    _setHardwareKeyHandler(false);
    AnchoredPopoverRegistry.unregister(_dismiss);
    _restoreFocus();
    widget.onDismiss();
  }

  @override
  void dispose() {
    _setHardwareKeyHandler(false);
    AnchoredPopoverRegistry.unregister(_dismiss);
    _restoreFocus();
    _scope.dispose();
    super.dispose();
  }

  void _cycleScopedFocus(bool backward) {
    final nodes = _scope.traversalDescendants
        .where((n) => n.canRequestFocus && !n.skipTraversal)
        .toList(growable: false);
    if (nodes.isEmpty) return;
    final cur = FocusManager.instance.primaryFocus;
    final idx = cur == null ? -1 : nodes.indexOf(cur);
    final step = backward ? -1 : 1;
    final next = idx < 0
        ? (backward ? nodes.length - 1 : 0)
        : (idx + step + nodes.length) % nodes.length;
    nodes[next].requestFocus();
  }

  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent || isPrimaryFocusImeComposing()) {
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      _dismiss();
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.tab) {
      _cycleScopedFocus(HardwareKeyboard.instance.isShiftPressed);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Widget _buildBackdrop(BistreThemeData theme, bool phone) => Positioned.fill(
    child: overlayDismissBackdrop(
      context,
      onDismiss: _dismiss,
      dismissOnSecondaryTap: true,
      color: phone ? theme.scrim.withValues(alpha: 0.45) : null,
    ),
  );

  AlignmentDirectional _anchorEdge(bool below, bool target) {
    final bottom = target ? below : !below;
    if (widget.alignStart) {
      return bottom
          ? AlignmentDirectional.bottomStart
          : AlignmentDirectional.topStart;
    }
    return bottom
        ? AlignmentDirectional.bottomEnd
        : AlignmentDirectional.topEnd;
  }

  Widget _wrapSurface(Widget surface) {
    final onHover = widget.onSurfaceHoverChanged;
    if (onHover == null) return surface;
    return MouseRegion(
      opaque: false,
      onEnter: (_) => onHover(true),
      onExit: (_) => onHover(false),
      child: surface,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final dir = Directionality.of(context);
    final maxW = PopoverPlacement.popoverWidthFor(
      context,
      widget.preferredWidth,
    );
    final minW = widget.minWidth == null
        ? maxW
        : math.min(maxW, widget.minWidth!);
    final shift = PopoverPlacement.popoverShiftFor(
      widget.anchorContext,
      width: maxW,
      alignStart: widget.alignStart,
    );
    final v = PopoverPlacement.verticalPlacementFor(
      widget.anchorContext,
      preferredMaxHeight: widget.preferredMaxHeight,
      minAboveBeforeFlip: widget.minAboveBeforeFlip,
      preferAbove: widget.preferAbove,
      preferBelow: widget.preferBelow,
    );
    final follower = CompositedTransformFollower(
      link: widget.link,
      showWhenUnlinked: false,
      targetAnchor: _anchorEdge(v.openBelow, true).resolve(dir),
      followerAnchor: _anchorEdge(v.openBelow, false).resolve(dir),
      offset: Offset(
        shift,
        v.openBelow ? widget.verticalGap : -widget.verticalGap,
      ),
      child: FolioFadeSlide(
        beginOffset: Offset(0, v.openBelow ? -0.05 : 0.05),
        fade: false,
        reduceMotionOverride: widget.reduceMotionOverride,
        child: FocusScope(
          node: _scope,
          autofocus: widget.autofocus,
          child: FocusTraversalGroup(
            policy: OrderedTraversalPolicy(),
            child: Focus(
              autofocus: widget.autofocus,
              skipTraversal: true,
              onKeyEvent: _handleKey,
              child: _wrapSurface(
                ConstrainedBox(
                  constraints: BoxConstraints(
                    minWidth: minW,
                    maxWidth: maxW,
                    maxHeight: v.maxHeight,
                  ),
                  child: FolioSurface(
                    key: widget.surfaceKey,
                    tone: FolioTone.elevated,
                    borderRadius: widget.borderRadius,
                    padding: widget.padding,
                    boxShadow: theme.floatingShadow,
                    child: widget.child,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    if (!widget.autofocus) {
      return Stack(children: [follower]);
    }
    return BlockSemantics(
      child: Semantics(
        scopesRoute: true,
        explicitChildNodes: true,
        child: Stack(
          children: [_buildBackdrop(theme, isPhoneWidth(context)), follower],
        ),
      ),
    );
  }
}
