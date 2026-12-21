import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../controls/bistre_haptics.dart';
import '../controls/bistre_interactive.dart';
import '../controls/press_feedback.dart';
import '../motion/bistre_motion_widgets.dart';
import '../motion/scroll_edge_fade.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_decorations.dart';
import '../theme/bistre_theme.dart';
import 'popover_placement.dart';

/// One row of a [ContextMenuRegion] menu.
class ContextMenuEntry {
  const ContextMenuEntry({
    required this.label,
    required this.icon,
    required this.onSelected,
    this.destructive = false,
  });

  final String label;
  final BistreUiIcon icon;
  final VoidCallback? onSelected;
  final bool destructive;
}

/// Right-click menu for a region (touch keeps the visible action bar instead: a long-press is
/// text selection there).
/// `PlatformContextMenu`. It opens at the pointer, stays inside the window, fades out on
/// close, and dismisses on Escape, an outside tap, or a choice. The entries repeat actions
/// that also exist as visible or hover controls, so nothing is reachable only from here.
class ContextMenuRegion extends StatefulWidget {
  const ContextMenuRegion({
    super.key,
    required this.entries,
    required this.child,
  });

  final List<ContextMenuEntry> entries;
  final Widget child;

  @override
  State<ContextMenuRegion> createState() => _ContextMenuRegionState();
}

class _ContextMenuRegionState extends State<ContextMenuRegion> {
  static const double _menuMinWidth = 220;
  static const double _menuMaxWidth = 320;

  final FolioOverlayController _menu = FolioOverlayController();
  final FocusScopeNode _menuScope = FocusScopeNode();
  Offset _at = Offset.zero;
  bool _openedByKeyboard = false;
  FocusNode? _returnFocus;

  void _open(Offset global, {bool byKeyboard = false}) {
    if (widget.entries.isEmpty) return;
    _returnFocus = FocusManager.instance.primaryFocus;
    AnchoredPopoverRegistry.register(_dismiss);
    setState(() {
      _at = global;
      _openedByKeyboard = byKeyboard;
    });
    _menu.show();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _menu.isShowing && !_menuScope.hasFocus) {
        _menuScope.requestFocus();
      }
    });
  }

  void _dismiss() {
    AnchoredPopoverRegistry.unregister(_dismiss);
    _menu.hide();
    final prev = _returnFocus;
    _returnFocus = null;
    restoreFocusNextFrame(prev);
  }

  @override
  void dispose() {
    AnchoredPopoverRegistry.unregister(_dismiss);
    _menuScope.dispose();
    super.dispose();
  }

  Offset _keyboardAnchorOffset() {
    final obj = (FocusManager.instance.primaryFocus?.context ?? context)
        .findRenderObject();
    if (obj is RenderBox && obj.hasSize && obj.attached) {
      return obj.localToGlobal(Offset(obj.size.width / 2, obj.size.height));
    }
    return Offset.zero;
  }

  KeyEventResult _handleRegionKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent ||
        _menu.isShowing ||
        widget.entries.isEmpty ||
        isPrimaryFocusImeComposing()) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    final kb = HardwareKeyboard.instance;
    final trigger =
        key == LogicalKeyboardKey.contextMenu ||
        (key == LogicalKeyboardKey.f10 &&
            kb.isShiftPressed &&
            !kb.isControlPressed &&
            !kb.isAltPressed &&
            !kb.isMetaPressed);
    if (!trigger) return KeyEventResult.ignored;
    _open(_keyboardAnchorOffset(), byKeyboard: true);
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    return FolioOverlay(
      controller: _menu,
      overlayBuilder: _buildMenu,
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onKeyEvent: _handleRegionKey,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onSecondaryTapUp: (d) => _open(d.globalPosition),
          child: widget.child,
        ),
      ),
    );
  }

  void _chooseEntry(ContextMenuEntry entry) {
    final action = entry.onSelected;
    if (action == null) return;
    if (entry.destructive) BistreHaptics.destructive();
    AnchoredPopoverRegistry.unregister(_dismiss);
    final prev = _returnFocus;
    _returnFocus = null;
    _menu.hideNow();
    action();
    restoreFocusNextFrame(prev, onlyIfUnclaimed: true);
  }

  KeyEventResult _handleMenuArrowKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent || isPrimaryFocusImeComposing()) {
      return KeyEventResult.ignored;
    }
    final items = _menuScope.traversalDescendants;
    if (items.isEmpty) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
      items.first.requestFocus();
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
      items.last.requestFocus();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Widget _buildMenuSurface(BistreThemeData theme, double maxH) =>
      ConstrainedBox(
        constraints: BoxConstraints(
          minWidth: _menuMinWidth,
          maxWidth: _menuMaxWidth,
          maxHeight: maxH,
        ),
        child: IntrinsicWidth(
          child: FolioFadeSlide(
            beginOffset: const Offset(0, -0.02),
            fade: false,
            child: Focus(
              canRequestFocus: false,
              skipTraversal: true,
              onKeyEvent: _handleMenuArrowKey,
              child: BistreOverlayFocusTrap(
                focusScopeNode: _menuScope,
                debugLabel: 'context_menu',
                onDismiss: _dismiss,
                restoreFocus: false,
                child: FolioSurface(
                  tone: FolioTone.elevated,
                  padding: const EdgeInsetsDirectional.all(6),
                  borderRadius: 10,
                  boxShadow: theme.floatingShadow,
                  child: ScrollEdgeFade(
                    child: contextMenuEntryList(
                      widget.entries,
                      _chooseEntry,
                      autofocusFirst: _openedByKeyboard,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

  Widget _buildMenu(BuildContext context) {
    final theme = BistreTheme.of(context);
    final height = MediaQuery.sizeOf(context).height;
    final padV = MediaQuery.paddingOf(context).vertical;
    final insetB = MediaQuery.viewInsetsOf(context).bottom;
    final maxH = math.max(0.0, height - padV - insetB - 16);
    return modalRouteSemantics(
      child: Stack(
        children: [
          Positioned.fill(
            child: overlayDismissBackdrop(
              context,
              onDismiss: _dismiss,
              behavior: HitTestBehavior.translucent,
              dismissOnSecondaryTap: true,
            ),
          ),
          // Window coordinates are physical by nature: the menu opens where the pointer is,
          // measured, so rows can grow with the text and it still stays inside the window.
          CustomSingleChildLayout(
            delegate: _MenuAt(_at),
            child: _buildMenuSurface(theme, maxH),
          ),
        ],
      ),
    );
  }
}

/// Opens the menu at [at], moved inside the window by its measured size.
class _MenuAt extends SingleChildLayoutDelegate {
  const _MenuAt(this.at);

  final Offset at;

  static const double _margin = 8;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      BoxConstraints.loose(constraints.biggest)
          .deflate(const EdgeInsets.all(_margin));

  @override
  Offset getPositionForChild(Size size, Size childSize) => Offset(
    at.dx.clamp(
      _margin,
      math.max(_margin, size.width - childSize.width - _margin),
    ),
    at.dy.clamp(
      _margin,
      math.max(_margin, size.height - childSize.height - _margin),
    ),
  );

  @override
  bool shouldRelayout(_MenuAt oldDelegate) => oldDelegate.at != at;
}

/// Reusable keyboard-navigable menu row shared by context menus and anchored action popovers.
class ContextMenuRow extends StatelessWidget {
  const ContextMenuRow({
    super.key,
    required this.icon,
    required this.label,
    required this.onSelected,
    this.shortcut = '',
    this.active = false,
    this.destructive = false,
    this.autofocus = false,
  });

  final BistreUiIcon icon;
  final String label;
  final VoidCallback? onSelected;
  final String shortcut;
  final bool active;
  final bool destructive;
  final bool autofocus;

  static const Map<ShortcutActivator, Intent> _shortcuts =
      <ShortcutActivator, Intent>{
        SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.arrowDown): NextFocusIntent(),
        SingleActivator(LogicalKeyboardKey.arrowUp): PreviousFocusIntent(),
      };

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final enabled = onSelected != null;
    final base = destructive
        ? theme.statusErr
        : active
        ? theme.accentBrass
        : theme.inkPrimary;
    final color = enabled ? base : base.withValues(alpha: base.a * 0.40);
    return BistreInteractive(
      onTap: onSelected,
      enabled: enabled,
      autofocus: autofocus,
      excludeSemantics: true,
      semanticsLabel: label,
      shortcuts: _shortcuts,
      focusBorderRadius: 6,
      builder: (_, hovered, focused) => EaseDecoration(
        decoration: BoxDecoration(
          color: enabled && (hovered || focused)
              ? theme.hoverTint
              : theme.hoverTint.withValues(alpha: 0),
          borderRadius: BorderRadius.circular(6),
          border: menuFocusBorder(theme, focused: focused),
        ),
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: minTapTarget),
          child: Padding(
            padding: const EdgeInsetsDirectional.symmetric(
              horizontal: 10,
              vertical: 4,
            ),
            child: Row(
              children: [
                BistreIcon(icon, size: 14, color: color),
                const SizedBox(width: 10),
                Expanded(
                  child: InkText(
                    label,
                    role: InkTextRole.bodyCompact,
                    color: color,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (shortcut.isNotEmpty) ...[
                  const SizedBox(width: 8),
                  InkText(
                    shortcut,
                    role: InkTextRole.captionMeta,
                    color: theme.inkMuted,
                    maxLines: 1,
                    softWrap: false,
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Builds a scrollable column of [ContextMenuRow] items from [ContextMenuEntry] records.
Widget contextMenuEntryList(
  List<ContextMenuEntry> entries,
  ValueChanged<ContextMenuEntry> onSelect, {
  bool autofocusFirst = false,
}) {
  var autofocused = false;
  return SingleChildScrollView(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final e in entries)
          ContextMenuRow(
            icon: e.icon,
            label: e.label,
            destructive: e.destructive,
            autofocus:
                autofocusFirst &&
                !autofocused &&
                e.onSelected != null &&
                (autofocused = true),
            onSelected: e.onSelected == null ? null : () => onSelect(e),
          ),
      ],
    ),
  );
}

/// Three-dot trigger opening a [BistreAnchoredPopover] with keyboard focus restoration.
class BistreOverflowMenuButton extends StatefulWidget {
  const BistreOverflowMenuButton({
    super.key,
    required this.semanticsLabel,
    required this.menuBuilder,
    this.tooltip,
    this.dimension = 24,
    this.preferredWidth = 224,
    this.idleColor,
    this.reduceMotionOverride = false,
    this.controller,
    this.onDismiss,
  });

  final String semanticsLabel;
  final Widget Function(
    BuildContext context,
    void Function({bool immediate}) close,
  )
  menuBuilder;
  final String? tooltip;
  final double dimension;
  final double preferredWidth;
  final Color? idleColor;
  final bool reduceMotionOverride;
  final FolioOverlayController? controller;
  final VoidCallback? onDismiss;

  @override
  State<BistreOverflowMenuButton> createState() =>
      _BistreOverflowMenuButtonState();
}

class _BistreOverflowMenuButtonState extends State<BistreOverflowMenuButton> {
  FolioOverlayController? _ownCtrl;
  final LayerLink _link = LayerLink();

  FolioOverlayController get _ctrl =>
      widget.controller ?? (_ownCtrl ??= FolioOverlayController());

  @override
  Widget build(BuildContext context) {
    final scale = iconScaleOf(context);
    final large = widget.dimension >= 30;
    return anchoredPopoverTrigger(
      controller: _ctrl,
      link: _link,
      overlayBuilder: (ctx) => BistreAnchoredPopover(
        anchorContext: context,
        link: _link,
        onDismiss: () {
          widget.onDismiss?.call();
          _ctrl.hide();
        },
        preferredWidth: widget.preferredWidth,
        alignStart: false,
        preferBelow: true,
        reduceMotionOverride: widget.reduceMotionOverride,
        padding: const EdgeInsetsDirectional.all(6),
        child: widget.menuBuilder(
          ctx,
          ({bool immediate = false}) =>
              immediate ? _ctrl.hideNow() : _ctrl.hide(),
        ),
      ),
      builder: (_, open) => BistreIconButton(
        semanticsLabel: widget.semanticsLabel,
        tooltip: widget.tooltip,
        dimension: widget.dimension,
        color: open ? null : widget.idleColor,
        active: open,
        expanded: open,
        onPressed: _ctrl.toggle,
        iconBuilder: (fg) {
          final dot = DecoratedBox(
            decoration: BoxDecoration(color: fg, shape: BoxShape.circle),
            child: SizedBox.square(dimension: (large ? 2.4 : 2.2) * scale),
          );
          return Row(
            mainAxisSize: MainAxisSize.min,
            spacing: (large ? 2.6 : 2.2) * scale,
            children: [dot, dot, dot],
          );
        },
      ),
    );
  }
}
