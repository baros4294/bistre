import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../motion/scroll_edge_fade.dart';
import '../overlays/popover_placement.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_decorations.dart';
import '../theme/bistre_theme.dart';
import 'bistre_interactive.dart';
import 'bistre_keyboard_listbox.dart';
import 'press_feedback.dart';

/// One choice inside a [BistreDropdown].
class BistreDropdownOption<T> {
  const BistreDropdownOption({
    required this.value,
    required this.label,
    this.leading,
  });

  final T value;
  final String label;
  final Widget? leading;
}

/// Compact vertical dropdown picker composed strictly from Bistre's Ink Primitives.
///
/// Renders a hairline-bordered trigger showing the selected value and a chevron; activating it
/// opens a vertical [FolioOverlay] menu with keyboard navigation (ArrowUp/ArrowDown/Home/End/
/// Enter/Space/Escape), RTL mirroring, viewport clamping, and Reduce-motion support.
class BistreDropdown<T> extends StatefulWidget {
  const BistreDropdown({
    super.key,
    required this.options,
    required this.selected,
    required this.onSelected,
    this.semanticsLabel,
    this.minMenuWidth = 136,
    this.alignStart = false,
    this.preferAbove = false,
    this.expand = false,
  });

  final List<BistreDropdownOption<T>> options;
  final T selected;
  final ValueChanged<T> onSelected;
  final String? semanticsLabel;
  final double minMenuWidth;

  /// Aligns the menu's start edge with the trigger's start edge when true, else aligns their
  /// trailing edges (ideal for trailing controls in `BistreSettingRow`).
  final bool alignStart;

  /// Opens upward above the trigger whenever there is room, so live previews placed directly
  /// below the control remain visible while picking.
  final bool preferAbove;

  /// Expands the trigger row to fill its parent width with the chevron pinned to the trailing edge.
  final bool expand;

  @override
  State<BistreDropdown<T>> createState() => _BistreDropdownState<T>();
}

class _BistreDropdownState<T> extends State<BistreDropdown<T>> {
  final FolioOverlayController _popover = FolioOverlayController();
  final LayerLink _link = LayerLink();
  final FocusNode _triggerFocus = FocusNode();
  final BistreRovingFocusList _roving = BistreRovingFocusList(
    debugLabelPrefix: 'bistre_dropdown_option',
  );

  bool _open = false;
  int _highlightedIndex = 0;
  bool _keyboardFocus = false;

  @override
  void initState() {
    super.initState();
    _roving.syncCount(widget.options.length);
  }

  @override
  void didUpdateWidget(covariant BistreDropdown<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    _roving.syncCount(widget.options.length);
  }

  @override
  void dispose() {
    _triggerFocus.dispose();
    _roving.dispose();
    super.dispose();
  }

  int _selectedIndex() {
    final idx = widget.options.indexWhere((o) => o.value == widget.selected);
    return idx >= 0 ? idx : 0;
  }

  void _openMenu({bool keyboard = false}) {
    if (widget.options.isEmpty) return;
    _roving.syncCount(widget.options.length);
    final initialIndex = _selectedIndex();
    setState(() {
      _open = true;
      _highlightedIndex = initialIndex;
      _keyboardFocus = keyboard;
    });
    _popover.show();
    _roving.focusAndReveal(context, initialIndex);
  }

  void _closeMenu({bool restoreFocus = false, bool immediate = false}) {
    if (_open) {
      setState(() => _open = false);
    }
    if (immediate) {
      _popover.hideNow();
    } else {
      _popover.hide();
    }
    if (restoreFocus && mounted) {
      _triggerFocus.requestFocus();
    }
  }

  void _toggleMenu() {
    if (_open) {
      _closeMenu(restoreFocus: true);
    } else {
      _openMenu(
        keyboard:
            _triggerFocus.hasFocus &&
            FocusManager.instance.highlightMode ==
                FocusHighlightMode.traditional,
      );
    }
  }

  void _selectOption(BistreDropdownOption<T> opt) {
    _closeMenu(restoreFocus: true, immediate: true);
    if (opt.value != widget.selected) {
      widget.onSelected(opt.value);
    }
  }

  double _measureMenuWidth(BuildContext context, BistreThemeData theme) {
    final dir = Directionality.of(context);
    final scaler = MediaQuery.textScalerOf(context);
    final style = BistreTypography.bodyCompact(
      theme.inkPrimary,
      config: theme.typography,
    );
    var widest = 0.0;
    for (final opt in widget.options) {
      final tp = TextPainter(
        text: TextSpan(text: opt.label, style: style),
        maxLines: 1,
        textDirection: dir,
        textScaler: scaler,
      );
      try {
        tp.layout();
        final leadingW = opt.leading != null ? 22.0 : 0.0;
        final rowW = tp.width + leadingW + 56.0;
        if (rowW > widest) widest = rowW;
      } finally {
        tp.dispose();
      }
    }
    final triggerBox = this.context.findRenderObject();
    final triggerW = triggerBox is RenderBox && triggerBox.hasSize
        ? triggerBox.size.width
        : 0.0;
    final preferred = math.max(widget.minMenuWidth, math.max(triggerW, widest));
    return PopoverPlacement.popoverWidthFor(context, math.min(preferred, 280));
  }

  KeyEventResult _handleMenuKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final count = widget.options.length;
    if (count == 0) return KeyEventResult.ignored;
    if (key == LogicalKeyboardKey.tab) return KeyEventResult.handled;
    if (key == LogicalKeyboardKey.escape) {
      _closeMenu(restoreFocus: true);
      return KeyEventResult.handled;
    }
    final next = BistreListboxStep.nextIndex(
      event,
      currentIndex: _highlightedIndex,
      itemCount: count,
      allowHomeEnd: true,
    );
    if (next != null) {
      setState(() {
        _highlightedIndex = next;
        _keyboardFocus = true;
      });
      _roving.focusAndReveal(context, next);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.space) {
      _selectOption(widget.options[_highlightedIndex.clamp(0, count - 1)]);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final current = widget.options.isEmpty
        ? null
        : widget.options[_selectedIndex()];
    final currentLabel = current?.label ?? '';

    return FolioOverlay(
      controller: _popover,
      overlayBuilder: _buildMenu,
      child: CompositedTransformTarget(
        link: _link,
        child: TapTargetExpander(
          minSize: minTapTarget,
          child: BistreInteractive(
            focusNode: _triggerFocus,
            semanticsLabel: widget.semanticsLabel ?? currentLabel,
            semanticsValue: currentLabel,
            expanded: _open,
            excludeSemantics: true,
            pressScale: 0.96,
            hoverScale: 1.012,
            showDefaultFocusRing: false,
            shortcuts: const <ShortcutActivator, Intent>{
              SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
              SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
              SingleActivator(LogicalKeyboardKey.arrowDown): ActivateIntent(),
            },
            onTap: _toggleMenu,
            builder: (context, hovered, focused) => EaseDecoration(
              decoration: BoxDecoration(
                color: _open || hovered ? theme.bgElevated : theme.bgSurface,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: focused || _open
                      ? theme.accentBrass
                      : theme.borderControl,
                  width: focused ? 2 : 1,
                ),
              ),
              child: Padding(
                padding: const EdgeInsetsDirectional.symmetric(
                  horizontal: 10,
                  vertical: 7,
                ),
                child: Row(
                  mainAxisSize: widget.expand
                      ? MainAxisSize.max
                      : MainAxisSize.min,
                  children: [
                    if (current?.leading != null) ...[
                      current!.leading!,
                      const SizedBox(width: 6),
                    ],
                    if (widget.expand)
                      Expanded(
                        child: InkText(
                          currentLabel,
                          role: InkTextRole.captionMeta,
                          color: theme.inkPrimary,
                          maxLines: 1,
                          softWrap: false,
                          overflow: TextOverflow.ellipsis,
                        ),
                      )
                    else
                      Flexible(
                        child: InkText(
                          currentLabel,
                          role: InkTextRole.captionMeta,
                          color: theme.inkPrimary,
                          maxLines: 1,
                          softWrap: false,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    const SizedBox(width: 6),
                    BistreIcon(
                      _open ? BistreUiIcon.chevronUp : BistreUiIcon.chevronDown,
                      size: 11,
                      color: theme.inkSecondary,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildMenu(BuildContext context) {
    final theme = BistreTheme.of(context);
    final width = _measureMenuWidth(context, theme);
    return BistreAnchoredPopover(
      anchorContext: this.context,
      link: _link,
      onDismiss: () => _closeMenu(restoreFocus: true),
      preferredWidth: width,
      minWidth: width,
      preferredMaxHeight: 320,
      alignStart: widget.alignStart,
      preferAbove: widget.preferAbove,
      preferBelow: !widget.preferAbove,
      surfaceKey: const ValueKey<String>('bistre_dropdown_menu'),
      padding: const EdgeInsetsDirectional.all(5),
      borderRadius: 10,
      verticalGap: 4,
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onKeyEvent: _handleMenuKey,
        child: ScrollEdgeFade(
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < widget.options.length; i++)
                  _DropdownOptionRow<T>(
                    key: _roving.keyFor(i),
                    focusNode: _roving.focusNodeFor(i),
                    autofocus: i == _highlightedIndex,
                    option: widget.options[i],
                    selected: widget.options[i].value == widget.selected,
                    highlighted: i == _highlightedIndex,
                    showFocusBorder: i == _highlightedIndex && _keyboardFocus,
                    onHover: (inside) {
                      if (inside && _highlightedIndex != i) {
                        setState(() => _highlightedIndex = i);
                      }
                    },
                    onTap: () => _selectOption(widget.options[i]),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _DropdownOptionRow<T> extends StatelessWidget {
  const _DropdownOptionRow({
    super.key,
    required this.focusNode,
    required this.autofocus,
    required this.option,
    required this.selected,
    required this.highlighted,
    required this.showFocusBorder,
    required this.onHover,
    required this.onTap,
  });

  final FocusNode focusNode;
  final bool autofocus;
  final BistreDropdownOption<T> option;
  final bool selected;
  final bool highlighted;
  final bool showFocusBorder;
  final ValueChanged<bool> onHover;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return BistreInteractive(
      focusNode: focusNode,
      autofocus: autofocus,
      onTap: onTap,
      selected: selected,
      inMutuallyExclusiveGroup: true,
      excludeSemantics: true,
      semanticsLabel: option.label,
      onHoverChanged: onHover,
      showDefaultFocusRing: false,
      builder: (_, _, focused) => ConstrainedBox(
        constraints: BoxConstraints(minHeight: minTapTarget),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: highlighted || selected ? theme.hoverTint : null,
            borderRadius: BorderRadius.circular(6),
            border: menuFocusBorder(theme, focused: showFocusBorder || focused),
          ),
          child: Padding(
            padding: const EdgeInsetsDirectional.symmetric(
              horizontal: 10,
              vertical: 8,
            ),
            child: Row(
              children: [
                if (option.leading != null) ...[
                  option.leading!,
                  const SizedBox(width: 8),
                ],
                Expanded(
                  child: InkText(
                    option.label,
                    role: selected
                        ? InkTextRole.labelStrong
                        : InkTextRole.bodyCompact,
                    color: theme.inkPrimary,
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (selected) ...[
                  const SizedBox(width: 8),
                  BistreIcon(
                    BistreUiIcon.check,
                    size: 13,
                    color: theme.accentBrass,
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
