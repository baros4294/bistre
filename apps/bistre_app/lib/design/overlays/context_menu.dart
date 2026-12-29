import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../controls/bistre_haptics.dart';
import '../controls/bistre_interactive.dart';
import '../controls/press_feedback.dart';
import '../motion/scroll_edge_fade.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_theme.dart';
import 'popover_placement.dart';

export 'overflow_menu_button.dart';

/// One row of a [ContextMenuRegion] menu.
class ContextMenuEntry {
  const ContextMenuEntry({
    required this.label,
    required this.icon,
    required this.onSelected,
    this.destructive = false,
    this.dividerBefore = false,
  });

  final String label;
  final BistreUiIcon icon;
  final VoidCallback? onSelected;
  final bool destructive;
  final bool dividerBefore;
}

/// Right-click menu for a region. Opens at the pointer, clamps inside the window
/// via [PopoverGeometry.contextMenuPosition], fades smoothly on open/close, and
/// dismisses on Escape, outside tap, or selection.
class ContextMenuRegion extends StatefulWidget {
  const ContextMenuRegion({
    super.key,
    required this.entriesBuilder,
    required this.child,
  });

  final List<ContextMenuEntry> Function() entriesBuilder;
  final Widget child;

  @override
  State<ContextMenuRegion> createState() => _ContextMenuRegionState();
}

class _ContextMenuRegionState extends State<ContextMenuRegion> {
  static const double _menuMinWidth = 220, _menuMaxWidth = 320;

  FolioOverlayController? _menu;
  FocusScopeNode? _menuScope;
  List<ContextMenuEntry> _activeEntries = const <ContextMenuEntry>[];
  Offset _at = Offset.zero;
  bool _openedByKeyboard = false;
  FocusNode? _returnFocus;

  void _open(Offset global, {bool byKeyboard = false}) {
    final entries = widget.entriesBuilder();
    if (entries.isEmpty) return;
    final menu = _menu ??= FolioOverlayController();
    final scope = _menuScope ??= FocusScopeNode();
    _returnFocus = FocusManager.instance.primaryFocus;
    AnchoredPopoverRegistry.register(_dismiss);
    setState(() {
      _activeEntries = entries;
      _at = global;
      _openedByKeyboard = byKeyboard;
    });
    menu.show();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && menu.isShowing && !scope.hasFocus) scope.requestFocus();
    });
  }

  void _dismiss() {
    AnchoredPopoverRegistry.unregister(_dismiss);
    _menu?.hide();
    final prev = _returnFocus;
    _returnFocus = null;
    restoreFocusNextFrame(prev);
  }

  @override
  void dispose() {
    if (_menu != null) AnchoredPopoverRegistry.unregister(_dismiss);
    _menuScope?.dispose();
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
        (_menu?.isShowing ?? false) ||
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
    return (_menu?.isShowing ?? false)
        ? KeyEventResult.handled
        : KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final region = Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: _handleRegionKey,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onSecondaryTapUp: (d) => _open(d.globalPosition),
        child: widget.child,
      ),
    );
    final menu = _menu;
    if (menu == null) return region;
    return FolioOverlay(
      controller: menu,
      scaleChild: false,
      overlayBuilder: _buildMenu,
      child: region,
    );
  }

  void _chooseEntry(ContextMenuEntry entry) {
    final action = entry.onSelected;
    if (action == null) return;
    if (entry.destructive) BistreHaptics.destructive();
    AnchoredPopoverRegistry.unregister(_dismiss);
    final prev = _returnFocus;
    _returnFocus = null;
    _menu?.hideNow();
    action();
    restoreFocusNextFrame(prev, onlyIfUnclaimed: true);
  }

  KeyEventResult _handleMenuArrowKey(FocusNode node, KeyEvent event) {
    final scope = _menuScope;
    if (scope == null ||
        event is! KeyDownEvent ||
        isPrimaryFocusImeComposing()) {
      return KeyEventResult.ignored;
    }
    final items = scope.traversalDescendants;
    if (items.isEmpty) return KeyEventResult.ignored;
    final target = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowDown || LogicalKeyboardKey.home => items.first,
      LogicalKeyboardKey.arrowUp || LogicalKeyboardKey.end => items.last,
      _ => null,
    };
    if (target == null) return KeyEventResult.ignored;
    target.requestFocus();
    return KeyEventResult.handled;
  }

  Widget _buildMenuSurface(
    BuildContext context,
    BistreThemeData theme,
    double maxH,
  ) {
    final dir = Directionality.of(context);
    final reduced = BistreMotion.shouldReduceMotion(context);
    final parentAnim = FolioOverlayFade.maybeAnimationOf(context);
    final Widget surface = Focus(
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
          padding: const EdgeInsetsDirectional.all(4),
          boxShadow: theme.floatingShadow,
          child: ScrollEdgeFade(
            child: contextMenuEntryList(
              _activeEntries,
              _chooseEntry,
              autofocusFirst: _openedByKeyboard,
            ),
          ),
        ),
      ),
    );
    final Widget animated = reduced || parentAnim == null
        ? surface
        : RepaintBoundary(
            child: AnimatedBuilder(
              animation: parentAnim,
              child: surface,
              builder: (_, child) {
                final t = parentAnim.value;
                final s = 0.96 + 0.04 * t;
                return FractionalTranslation(
                  translation: Offset(0, -0.02 * (1.0 - t)),
                  child: Transform(
                    alignment: AlignmentDirectional.topStart.resolve(dir),
                    transform: s == 1.0
                        ? Matrix4.identity()
                        : (Matrix4.identity()..scaleByDouble(s, s, 1, 1)),
                    child: child,
                  ),
                );
              },
            ),
          );
    return IntrinsicWidth(child: animated).constrain(
      minWidth: _menuMinWidth,
      maxWidth: _menuMaxWidth,
      maxHeight: maxH,
    );
  }

  Widget _buildMenu(BuildContext context) {
    final maxH = math.max(
      0.0,
      MediaQuery.sizeOf(context).height -
          MediaQuery.paddingOf(context).vertical -
          MediaQuery.viewInsetsOf(context).bottom -
          16,
    );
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
          CustomSingleChildLayout(
            delegate: _MenuAt(_at, Directionality.of(context)),
            child: _buildMenuSurface(context, BistreTheme.of(context), maxH),
          ),
        ],
      ),
    );
  }
}

class _MenuAt extends SingleChildLayoutDelegate {
  const _MenuAt(this.at, this.textDirection);

  final Offset at;
  final TextDirection textDirection;
  static const double _margin = 8;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      BoxConstraints.loose(constraints.biggest)
          .deflate(BistreSpacing.xy(_margin, _margin).resolve(textDirection));

  @override
  Offset getPositionForChild(Size size, Size childSize) =>
      PopoverGeometry.contextMenuPosition(
        pointer: at,
        viewportSize: size,
        menuSize: childSize,
        direction: textDirection,
      );

  @override
  bool shouldRelayout(_MenuAt oldDelegate) =>
      oldDelegate.at != at || oldDelegate.textDirection != textDirection;
}

/// Reusable keyboard-navigable menu row shared by context menus and anchored action popovers.
class ContextMenuRow extends StatelessWidget {
  const ContextMenuRow({
    super.key,
    required this.icon,
    required this.label,
    required this.onSelected,
    this.shortcut = '',
    this.trailing,
    this.active = false,
    this.destructive = false,
    this.autofocus = false,
    this.ledger = false,
  });

  final BistreUiIcon icon;
  final String label, shortcut;
  final Widget? trailing;
  final VoidCallback? onSelected;
  final bool active, destructive, autofocus, ledger;

  static const Map<ShortcutActivator, Intent> _shortcuts = {
    SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
    SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
    SingleActivator(LogicalKeyboardKey.arrowDown): NextFocusIntent(),
    SingleActivator(LogicalKeyboardKey.arrowUp): PreviousFocusIntent(),
  };

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final enabled = onSelected != null;
    final rawBase = destructive
        ? theme.statusErr
        : active
        ? theme.accentBrass
        : theme.inkPrimary;
    final base = destructive || active
        ? BistreAccentOption.readableInk(rawBase, <Color>[
            theme.bgElevated,
          ], theme.inkPrimary)
        : rawBase;
    final color = enabled ? base : base.withValues(alpha: base.a * 0.40);
    final compactTouch = ledger || isTouchPlatform || isTouchViewport(context);
    final showShortcut =
        !ledger && shortcut.isNotEmpty && !isPhoneWidth(context);
    final rowPadding = ledger
        ? BistreSpacing.xy(16, 12)
        : BistreSpacing.xy(10, compactTouch ? 10 : 4);
    return BistreInteractive(
      onTap: onSelected,
      enabled: enabled,
      autofocus: autofocus,
      semanticsLabel: label,
      shortcuts: _shortcuts,
      focusBorderRadius: ledger ? 0 : 6,
      insetFocusRing: true,
      builder: (_, hovered, focused) {
        final highlight = enabled && (hovered || focused);
        final activeWash = ledger && active && !theme.reducedEffects
            ? theme.hoverTint.withValues(alpha: theme.hoverTint.a * 0.55)
            : theme.hoverTint.withValues(alpha: 0);
        final row = EaseDecoration(
          decoration: BoxDecoration(
            color: highlight ? theme.hoverTint : activeWash,
            borderRadius: ledger ? BorderRadius.zero : BistreRadius.chip,
          ),
          child: rowPadding
              .pad(
                bistreRow([
                  BistreIcon(icon, size: ledger ? 15 : 14, color: color),
                  SizedBox(width: ledger ? 12 : 10),
                  InkText.compact(
                    label,
                    color: color,
                    fontWeight: ledger && active ? FontWeight.w600 : null,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                  ).exp,
                  if (trailing != null) ...[
                    const SizedBox(width: 8),
                    trailing!,
                  ],
                  if (showShortcut) ...[
                    const SizedBox(width: 8),
                    BistreKeycapGroup(combo: shortcut),
                  ],
                ], max: true),
              )
              .constrain(
                minHeight: compactTouch ? math.max(minTapTarget, 48.0) : 32.0,
              ),
        );
        if (!ledger || !active) return row;
        return Stack(
          children: [
            row,
            PositionedDirectional(
              start: 0,
              top: 0,
              bottom: 0,
              width: 2.5,
              child: ColoredBox(
                key: const Key('context_menu_row_active_rail'),
                color: theme.reducedEffects
                    ? theme.borderControl
                    : theme.accentBrass,
              ),
            ),
          ],
        );
      },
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
    child: bistreColumn([
      for (var i = 0; i < entries.length; i++) ...[
        if (i > 0 && entries[i].dividerBefore)
          BistreSpacing.xy(8, 4).pad(const FolioDivider()),
        ContextMenuRow(
          icon: entries[i].icon,
          label: entries[i].label,
          destructive: entries[i].destructive,
          autofocus:
              autofocusFirst &&
              !autofocused &&
              entries[i].onSelected != null &&
              (autofocused = true),
          onSelected: entries[i].onSelected == null
              ? null
              : () => onSelect(entries[i]),
        ),
      ],
    ]),
  );
}
