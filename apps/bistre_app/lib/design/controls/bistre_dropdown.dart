import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../motion/bistre_motion_widgets.dart';
import '../overlays/popover_placement.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_theme.dart';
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

  @override
  State<BistreDropdown<T>> createState() => _BistreDropdownState<T>();
}

class _BistreDropdownState<T> extends State<BistreDropdown<T>> {
  final FolioOverlayController _popover = FolioOverlayController();
  final LayerLink _link = LayerLink();
  final FocusNode _triggerFocus = FocusNode();
  final FocusNode _menuFocus = FocusNode();

  bool _open = false;
  bool _hovered = false;
  bool _focused = false;
  int _highlightedIndex = 0;

  @override
  void dispose() {
    _triggerFocus.dispose();
    _menuFocus.dispose();
    super.dispose();
  }

  int _selectedIndex() {
    final idx = widget.options.indexWhere((o) => o.value == widget.selected);
    return idx >= 0 ? idx : 0;
  }

  void _openMenu() {
    if (widget.options.isEmpty) return;
    setState(() {
      _open = true;
      _highlightedIndex = _selectedIndex();
    });
    _popover.show();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _open) _menuFocus.requestFocus();
    });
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
      _openMenu();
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
      )..layout();
      final leadingW = opt.leading != null ? 22.0 : 0.0;
      final rowW = tp.width + leadingW + 56.0;
      if (rowW > widest) widest = rowW;
    }
    final triggerBox = this.context.findRenderObject();
    final triggerW = triggerBox is RenderBox && triggerBox.hasSize
        ? triggerBox.size.width
        : 0.0;
    final preferred = math.max(widget.minMenuWidth, math.max(triggerW, widest));
    return PopoverPlacement.popoverWidthFor(context, math.min(preferred, 280));
  }

  ({bool openBelow, double maxHeight}) _menuVerticalPlacement(
    BuildContext context,
  ) {
    final screenH = MediaQuery.sizeOf(context).height;
    final box = this.context.findRenderObject();
    if (box is! RenderBox || !box.hasSize || !box.attached) {
      return (openBelow: true, maxHeight: math.min(320.0, screenH * 0.5));
    }
    final topY = box.localToGlobal(Offset.zero).dy;
    final bottomY = topY + box.size.height;
    final spaceBelow = math.max(
      0.0,
      screenH - bottomY - PopoverPlacement.margin - 6,
    );
    final spaceAbove = math.max(0.0, topY - PopoverPlacement.margin - 6);
    final estimatedH = (widget.options.length * 40.0 + 16.0).clamp(56.0, 320.0);
    final openBelow = widget.preferAbove
        ? !(spaceAbove >= estimatedH || spaceAbove >= spaceBelow)
        : (spaceBelow >= estimatedH || spaceBelow >= spaceAbove);
    final avail = openBelow ? spaceBelow : spaceAbove;
    return (
      openBelow: openBelow,
      maxHeight: math.max(120.0, math.min(320.0, avail)),
    );
  }

  KeyEventResult _handleMenuKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final count = widget.options.length;
    if (count == 0) return KeyEventResult.ignored;
    if (key == LogicalKeyboardKey.escape) {
      _closeMenu(restoreFocus: true);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowDown) {
      setState(() => _highlightedIndex = (_highlightedIndex + 1) % count);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowUp) {
      setState(
        () => _highlightedIndex = (_highlightedIndex - 1 + count) % count,
      );
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.home) {
      setState(() => _highlightedIndex = 0);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.end) {
      setState(() => _highlightedIndex = count - 1);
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
          minSize: 40,
          child: Semantics(
            button: true,
            label: widget.semanticsLabel ?? currentLabel,
            value: currentLabel,
            expanded: _open,
            excludeSemantics: true,
            child: FocusableActionDetector(
              focusNode: _triggerFocus,
              mouseCursor: SystemMouseCursors.click,
              onShowHoverHighlight: (v) => setState(() => _hovered = v),
              onShowFocusHighlight: (v) => setState(() => _focused = v),
              shortcuts: const <ShortcutActivator, Intent>{
                SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
                SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
                SingleActivator(LogicalKeyboardKey.arrowDown): ActivateIntent(),
              },
              actions: <Type, Action<Intent>>{
                ActivateIntent: CallbackAction<ActivateIntent>(
                  onInvoke: (_) {
                    _toggleMenu();
                    return null;
                  },
                ),
              },
              child: PressFeedback(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: _toggleMenu,
                  child: EaseDecoration(
                    decoration: BoxDecoration(
                      color: _open || _hovered
                          ? theme.bgElevated
                          : theme.bgSurface,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: _focused || _open
                            ? theme.accentBrass
                            : theme.borderHairline,
                        width: _focused ? 2 : 1,
                      ),
                    ),
                    child: Padding(
                      padding: const EdgeInsetsDirectional.symmetric(
                        horizontal: 10,
                        vertical: 7,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (current?.leading != null) ...[
                            current!.leading!,
                            const SizedBox(width: 6),
                          ],
                          Flexible(
                            child: InkText(
                              currentLabel,
                              role: InkTextRole.captionMeta,
                              color: theme.inkPrimary,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          const SizedBox(width: 6),
                          BistreIcon(
                            _open
                                ? BistreUiIcon.chevronUp
                                : BistreUiIcon.chevronDown,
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
          ),
        ),
      ),
    );
  }

  Widget _buildMenu(BuildContext context) {
    final theme = BistreTheme.of(context);
    final dir = Directionality.of(context);
    final width = _measureMenuWidth(context, theme);
    final shift = PopoverPlacement.popoverShiftFor(
      this.context,
      width: width,
      alignStart: widget.alignStart,
    );
    final vertical = _menuVerticalPlacement(context);
    final anchorH = widget.alignStart
        ? (vertical.openBelow
              ? AlignmentDirectional.bottomStart
              : AlignmentDirectional.topStart)
        : (vertical.openBelow
              ? AlignmentDirectional.bottomEnd
              : AlignmentDirectional.topEnd);
    final followerH = widget.alignStart
        ? (vertical.openBelow
              ? AlignmentDirectional.topStart
              : AlignmentDirectional.bottomStart)
        : (vertical.openBelow
              ? AlignmentDirectional.topEnd
              : AlignmentDirectional.bottomEnd);

    return Stack(
      children: [
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onTap: () => _closeMenu(restoreFocus: true),
            onSecondaryTap: () => _closeMenu(restoreFocus: true),
            child: const SizedBox.expand(),
          ),
        ),
        CompositedTransformFollower(
          link: _link,
          showWhenUnlinked: false,
          targetAnchor: anchorH.resolve(dir),
          followerAnchor: followerH.resolve(dir),
          offset: Offset(shift, vertical.openBelow ? 4 : -4),
          child: SizedBox(
            width: width,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: vertical.maxHeight),
              child: FolioFadeSlide(
                beginOffset: Offset(0, vertical.openBelow ? -0.02 : 0.02),
                fade: false,
                child: FocusScope(
                  autofocus: true,
                  child: Focus(
                    focusNode: _menuFocus,
                    autofocus: true,
                    onKeyEvent: _handleMenuKey,
                    child: FolioSurface(
                      key: const ValueKey<String>('bistre_dropdown_menu'),
                      tone: FolioTone.elevated,
                      padding: const EdgeInsetsDirectional.all(5),
                      borderRadius: 10,
                      boxShadow: theme.floatingShadow,
                      child: SingleChildScrollView(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            for (var i = 0; i < widget.options.length; i++)
                              _DropdownOptionRow<T>(
                                option: widget.options[i],
                                selected:
                                    widget.options[i].value == widget.selected,
                                highlighted: i == _highlightedIndex,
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
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _DropdownOptionRow<T> extends StatelessWidget {
  const _DropdownOptionRow({
    required this.option,
    required this.selected,
    required this.highlighted,
    required this.onHover,
    required this.onTap,
  });

  final BistreDropdownOption<T> option;
  final bool selected;
  final bool highlighted;
  final ValueChanged<bool> onHover;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return Semantics(
      button: true,
      selected: selected,
      label: option.label,
      excludeSemantics: true,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => onHover(true),
        onExit: (_) => onHover(false),
        child: PressFeedback(
          pressScale: kRowPressScale,
          hoverScale: 1,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: highlighted || selected ? theme.hoverTint : null,
                borderRadius: BorderRadius.circular(6),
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
        ),
      ),
    );
  }
}
