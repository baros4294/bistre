import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_focus_ring.dart'
    show calibratedFocusRingColor, calibratedFocusRingShadows;
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/sliding_rubric_rail.dart';
import '../../../design/overlays/hover_hint.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';

/// One vertical scope option inside [ApproveSplitButton]'s popover menu.
class ApproveScopeItem {
  const ApproveScopeItem({
    required this.key,
    required this.label,
    required this.onSelect,
    this.icon,
    this.shortcutHint,
  });

  final Key key;
  final String label;
  final BistreUiIcon? icon;
  final String? shortcutHint;
  final VoidCallback onSelect;
}

/// Primary Approve split button: clicking the main segment approves once, while
/// the attached caret opens a compact vertical [FolioOverlay] scope menu for
/// chat-wide or prefix allowlisting.
class ApproveSplitButton extends StatefulWidget {
  const ApproveSplitButton({
    super.key,
    required this.label,
    required this.scopeMenuLabel,
    required this.busy,
    required this.scopeItems,
    required this.onPrimary,
    this.hint,
    this.reduceMotionOverride = false,
  });

  final String label, scopeMenuLabel;
  final String? hint;
  final bool busy, reduceMotionOverride;
  final List<ApproveScopeItem> scopeItems;
  final VoidCallback onPrimary;

  @override
  State<ApproveSplitButton> createState() => _ApproveSplitButtonState();
}

class _ApproveSplitButtonState extends State<ApproveSplitButton> {
  final FolioOverlayController _popover = FolioOverlayController();
  final LayerLink _link = LayerLink();
  final FocusNode _caretFocus = FocusNode(debugLabel: 'approve_scope_caret');
  final FocusNode _menuFocus = FocusNode(debugLabel: 'approve_scope_menu');
  bool _open = false;
  bool _hovered = false;
  bool _pressed = false;
  int _highlightedIndex = 0;

  @override
  void dispose() {
    _popover.dispose();
    _caretFocus.dispose();
    _menuFocus.dispose();
    super.dispose();
  }

  void _openMenu() {
    if (widget.busy || widget.scopeItems.isEmpty) return;
    setState(() {
      _open = true;
      _highlightedIndex = 0;
    });
    _popover.show();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _open) _menuFocus.requestFocus();
    });
  }

  void _closeMenu({bool restoreFocus = false, bool immediate = false}) {
    if (_open) setState(() => _open = false);
    immediate ? _popover.hideNow() : _popover.hide();
    if (restoreFocus && mounted) _caretFocus.requestFocus();
  }

  void _selectItem(ApproveScopeItem item) {
    _closeMenu(immediate: true);
    item.onSelect();
  }

  KeyEventResult _handleMenuKey(FocusNode _, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final items = widget.scopeItems;
    if (items.isEmpty) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      _closeMenu(restoreFocus: true);
      return KeyEventResult.handled;
    }
    final next = BistreListboxStep.nextIndex(
      event,
      currentIndex: _highlightedIndex,
      itemCount: items.length,
      allowHomeEnd: true,
    );
    if (next != null) {
      setState(() => _highlightedIndex = next);
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.enter ||
        event.logicalKey == LogicalKeyboardKey.space) {
      _selectItem(items[_highlightedIndex.clamp(0, items.length - 1)]);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    if (widget.scopeItems.isEmpty) {
      final btn = EngravedButton(
        key: const Key('tool_approval_primary_btn'),
        label: widget.label,
        icon: BistreUiIcon.check,
        primary: true,
        compact: true,
        onPressed: widget.busy ? null : widget.onPrimary,
      );
      if (widget.hint == null) return btn;
      return HoverHint(
        message: widget.label,
        shortcut: widget.hint,
        child: btn,
      );
    }

    final enabled = !widget.busy;
    final baseFill = widget.busy
        ? BistreHsv.blendOver(
            theme.accentWax.withValues(alpha: 0.45),
            theme.bgSurface,
          )
        : theme.accentWax;
    final fg = theme.onAccentWax;
    final isSculpted = enabled && !theme.reducedEffects;
    final primaryRim = isSculpted
        ? Color.lerp(
            baseFill,
            theme.isDark ? const Color(0xFFFFF4E0) : const Color(0xFF3A1C06),
            0.34,
          )!
        : theme.borderControl;
    final primarySeg = _buildPrimarySegment(theme, baseFill, fg, isSculpted);
    final wrappedPrimary = widget.hint == null
        ? primarySeg
        : HoverHint(
            message: widget.label,
            shortcut: widget.hint,
            child: primarySeg,
          );

    final buttonHeight = math.max(34.0, 14.0 + 18.0 * textScaleOf(context));
    final divider = isSculpted
        ? Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 1.0,
                height: buttonHeight,
                child: ColoredBox(
                  color: const Color(0xFF281104).withValues(alpha: 0.34),
                ),
              ),
              SizedBox(
                width: 0.85,
                height: buttonHeight,
                child: ColoredBox(
                  color: const Color(0xFFFFF4DE).withValues(alpha: 0.24),
                ),
              ),
            ],
          )
        : SizedBox(
            width: 1,
            height: buttonHeight,
            child: ColoredBox(color: fg.withValues(alpha: 0.28)),
          );
    final splitRow = SizedBox(
      height: buttonHeight,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Flexible(child: wrappedPrimary),
          divider,
          _buildCaretSegment(theme, baseFill, fg, isSculpted),
        ],
      ),
    );
    final shell = MouseRegion(
      opaque: false,
      onEnter: (_) =>
          _hovered || !enabled ? null : setState(() => _hovered = true),
      onExit: (_) => !_hovered ? null : setState(() => _hovered = false),
      child: Listener(
        onPointerDown: (_) =>
            _pressed || !enabled ? null : setState(() => _pressed = true),
        onPointerUp: (_) => !_pressed ? null : setState(() => _pressed = false),
        onPointerCancel: (_) =>
            !_pressed ? null : setState(() => _pressed = false),
        child: PressFeedback(
          enabled: enabled,
          hovered: _hovered || _open,
          pressed: _pressed,
          pressScale: 0.978,
          hoverScale: 1.008,
          child: EaseDecoration(
            snap: _pressed,
            decoration: BoxDecoration(
              color: isSculpted ? null : baseFill,
              gradient: isSculpted
                  ? satinBronzeGradient(
                      theme,
                      baseColor: baseFill,
                      hovered: _hovered || _open,
                      pressed: _pressed,
                    )
                  : null,
              borderRadius: BistreRadius.control,
              border: Border.all(color: primaryRim),
              boxShadow: isSculpted
                  ? (_pressed
                        ? satinBronzePressedShadows(theme, baseColor: baseFill)
                        : satinBronzeShadows(theme, baseColor: baseFill))
                  : null,
            ),
            child: ClipRRect(
              borderRadius: BistreRadius.control,
              child: isSculpted
                  ? FolioMetallicBevelOverlay(child: splitRow)
                  : splitRow,
            ),
          ),
        ),
      ),
    );

    return FolioOverlay(
      controller: _popover,
      scaleChild: false,
      overlayBuilder: _buildMenu,
      child: CompositedTransformTarget(link: _link, child: shell),
    );
  }

  Widget _buildPrimarySegment(
    BistreThemeData theme,
    Color baseFill,
    Color fg,
    bool isSculpted,
  ) => BistreInteractive(
    key: const Key('tool_approval_primary_btn'),
    onTap: widget.busy ? null : widget.onPrimary,
    semanticsLabel: widget.label,
    showDefaultFocusRing: false,
    pressScale: 1.0,
    builder: (_, hovered, focused) {
      final fill = isSculpted
          ? (hovered && !widget.busy
                ? const Color(0xFFFFF4DC).withValues(alpha: 0.11)
                : const Color(0x00000000))
          : (hovered && !widget.busy
                ? opaqueStateFill(theme.accentWax, onFill: fg, amount: 0.08)
                : baseFill);
      return DecoratedBox(
        decoration: BoxDecoration(
          color: fill,
          borderRadius: const BorderRadiusDirectional.horizontal(
            start: Radius.circular(BistreRadius.r8),
          ),
          border: focused
              ? Border.all(color: calibratedFocusRingColor(theme), width: 1.5)
              : null,
          boxShadow: focused ? calibratedFocusRingShadows(theme) : null,
        ),
        child: Center(
          widthFactor: 1.0,
          child: BistreSpacing.xy(12, 0).pad(
            bistreRow([
              BistreUiIcon.check.glyph(13, fg),
              InkText.label(widget.label, color: fg, singleLine: true).flexible,
            ], spacing: 6),
          ),
        ),
      );
    },
  );

  Widget _buildCaretSegment(
    BistreThemeData theme,
    Color baseFill,
    Color fg,
    bool isSculpted,
  ) => BistreInteractive(
    key: const Key('tool_approval_scope_trigger'),
    focusNode: _caretFocus,
    onTap: widget.busy
        ? null
        : () => _open ? _closeMenu(restoreFocus: true) : _openMenu(),
    semanticsLabel: widget.scopeMenuLabel,
    expanded: _open,
    showDefaultFocusRing: false,
    pressScale: 1.0,
    shortcuts: const <ShortcutActivator, Intent>{
      SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
      SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
      SingleActivator(LogicalKeyboardKey.arrowDown): ActivateIntent(),
    },
    builder: (_, hovered, focused) {
      final fill = isSculpted
          ? ((hovered || _open) && !widget.busy
                ? const Color(0xFFFFF4DC).withValues(alpha: 0.14)
                : const Color(0x00000000))
          : ((hovered || _open) && !widget.busy
                ? opaqueStateFill(theme.accentWax, onFill: fg, amount: 0.12)
                : baseFill);
      return DecoratedBox(
        decoration: BoxDecoration(
          color: fill,
          borderRadius: const BorderRadiusDirectional.horizontal(
            end: Radius.circular(BistreRadius.r8),
          ),
          border: focused
              ? Border.all(color: calibratedFocusRingColor(theme), width: 1.5)
              : null,
          boxShadow: focused ? calibratedFocusRingShadows(theme) : null,
        ),
        child: Center(
          widthFactor: 1.0,
          child: BistreSpacing.xy(9, 0).pad(
            VSyncDisclosureChevron(
              open: _open,
              vertical: true,
              size: 13,
              color: fg,
              reduceMotionOverride: widget.reduceMotionOverride,
            ),
          ),
        ),
      );
    },
  );

  Widget _buildMenu(BuildContext context) {
    final items = widget.scopeItems;
    final safeIdx = items.isEmpty
        ? 0
        : _highlightedIndex.clamp(0, items.length - 1);
    final menuW = PopoverPlacement.popoverWidthFor(context, 260);
    return BistreAnchoredPopover(
      anchorContext: this.context,
      link: _link,
      onDismiss: () => _closeMenu(restoreFocus: true),
      preferredWidth: menuW,
      minWidth: menuW,
      preferredMaxHeight: 160,
      surfaceKey: const Key('tool_approval_scope_menu'),
      padding: const EdgeInsetsDirectional.all(4),
      borderRadius: BistreRadius.r10,
      verticalGap: 4,
      child: Focus(
        focusNode: _menuFocus,
        onKeyEvent: _handleMenuKey,
        child: bistreColumn([
          for (var i = 0; i < items.length; i++) ...[
            if (i > 0) const FolioDivider(),
            _ApproveScopeMenuRow(
              item: items[i],
              highlighted: i == safeIdx,
              onSelect: () => _selectItem(items[i]),
              onHover: () {
                if (_highlightedIndex != i) {
                  setState(() => _highlightedIndex = i);
                }
              },
            ),
          ],
        ]),
      ),
    );
  }
}

class _ApproveScopeMenuRow extends StatelessWidget {
  const _ApproveScopeMenuRow({
    required this.item,
    required this.highlighted,
    required this.onSelect,
    required this.onHover,
  });

  final ApproveScopeItem item;
  final bool highlighted;
  final VoidCallback onSelect, onHover;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final activeIconColor = BistreAccentOption.readableInk(
      theme.accentBrass,
      <Color>[theme.bgElevated],
      theme.inkPrimary,
      minRatio: theme.reducedEffects ? 7.0 : 4.5,
    );
    return AdaptiveTapTarget(
      compact: true,
      child: BistreInteractive(
        key: item.key,
        onTap: onSelect,
        semanticsLabel: item.label,
        showDefaultFocusRing: false,
        onHoverChanged: (inside) {
          if (inside) onHover();
        },
        builder: (_, _, focused) => DecoratedBox(
          decoration: BoxDecoration(
            color: highlighted ? theme.hoverTint : null,
            borderRadius: BistreRadius.chip,
            border: menuFocusBorder(theme, focused: highlighted || focused),
          ),
          child: BistreSpacing.steb(10, 8, 10, 8).pad(
            bistreRow(
              [
                if (item.icon case final icon?)
                  icon.glyph(
                    13,
                    highlighted ? activeIconColor : theme.inkMuted,
                  ),
                InkText.compact(
                  item.label,
                  color: theme.inkPrimary,
                  singleLine: true,
                ).exp,
                if (item.shortcutHint case final hint?)
                  InkText.caption(
                    hint,
                    color: theme.inkMuted,
                    singleLine: true,
                    textDirection: TextDirection.ltr,
                  ),
              ],
              spacing: BistreSpacing.s8,
              max: true,
            ),
          ),
        ),
      ),
    );
  }
}
