import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../motion/scroll_edge_fade.dart';
import '../motion/sliding_rubric_rail.dart';
import '../overlays/popover_placement.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_decorations.dart';
import '../theme/bistre_theme.dart';
import 'bistre_dropdown_menu.dart';
import 'bistre_focus_ring.dart';
import 'bistre_interactive.dart';
import 'bistre_keyboard_listbox.dart';
import 'press_feedback.dart';

export 'bistre_dropdown_menu.dart' show filterDropdownOptions;

/// One choice inside a [BistreDropdown].
class BistreDropdownOption<T> {
  const BistreDropdownOption({
    required this.value,
    required this.label,
    this.leading,
    this.badge,
    this.searchTerms = const <String>[],
  });

  final T value;
  final String label;
  final Widget? leading;
  final String? badge;
  final List<String> searchTerms;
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
    this.minTriggerWidth,
    this.alignStart = false,
    this.preferAbove = false,
    this.expand = false,
    this.pill = false,
    this.quiet = false,
    this.formField = false,
    this.active = false,
    this.searchable = false,
    this.searchPlaceholder,
    this.searchFieldKey,
    this.reduceMotionOverride = false,
    this.restoreFocusOnlyIfUnclaimed = false,
  });

  final List<BistreDropdownOption<T>> options;
  final T selected;
  final ValueChanged<T> onSelected;
  final String? semanticsLabel, searchPlaceholder;
  final Key? searchFieldKey;
  final double minMenuWidth;
  final double? minTriggerWidth;

  final bool alignStart,
      preferAbove,
      expand,
      pill,
      quiet,
      formField,
      active,
      searchable,
      reduceMotionOverride,
      restoreFocusOnlyIfUnclaimed;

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

  bool _open = false, _keyboardFocus = false;
  int _highlightedIndex = 0;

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
    if (!widget.searchable) _roving.focusAndReveal(context, initialIndex);
  }

  void _closeMenu({bool restoreFocus = false, bool immediate = false}) {
    if (_open) setState(() => _open = false);
    immediate ? _popover.hideNow() : _popover.hide();
    if (restoreFocus && mounted) _triggerFocus.requestFocus();
  }

  void _toggleMenu() => _open
      ? _closeMenu(restoreFocus: true)
      : _openMenu(
          keyboard: _triggerFocus.hasFocus && !BistreFocusModality.isSuppressed,
        );

  void _selectOption(BistreDropdownOption<T> opt) {
    _closeMenu(restoreFocus: true, immediate: true);
    if (opt.value != widget.selected) widget.onSelected(opt.value);
  }

  double _measureMenuWidth(BuildContext context, BistreThemeData theme) {
    final dir = Directionality.of(context);
    final isRtl = dir == TextDirection.rtl;
    final scaler = MediaQuery.textScalerOf(context);
    final style = BistreTypography.bodyCompact(
      theme.inkPrimary,
      config: theme.typography,
      isRtl: isRtl,
    );
    final badgeStyle = BistreTypography.captionMeta(
      theme.inkMuted,
      config: theme.typography,
      isRtl: isRtl,
    );
    var widest = 0.0;
    final sampleCount = math.min(widget.options.length, 64);
    for (var i = 0; i < sampleCount; i++) {
      final opt = widget.options[i];
      final tp = TextPainter(
        text: TextSpan(text: opt.label, style: style),
        maxLines: 1,
        textDirection: dir,
        textScaler: scaler,
      );
      try {
        tp.layout();
        final leadingW = opt.leading != null ? 22.0 : 0.0;
        var badgeW = 0.0;
        if (opt.badge case final badge? when badge.isNotEmpty) {
          final bp = TextPainter(
            text: TextSpan(text: badge, style: badgeStyle),
            maxLines: 1,
            textDirection: dir,
            textScaler: scaler,
          );
          try {
            bp.layout();
            badgeW = bp.width + 8.0;
          } finally {
            bp.dispose();
          }
        }
        final rowW = tp.width + leadingW + badgeW + 56.0;
        if (rowW > widest) widest = rowW;
      } finally {
        tp.dispose();
      }
    }
    final triggerBox = this.context.findRenderObject();
    final triggerW = triggerBox is RenderBox && triggerBox.hasSize
        ? triggerBox.size.width
        : 0.0;
    final minW = widget.searchable
        ? math.max(widget.minMenuWidth, 224.0)
        : widget.minMenuWidth;
    final preferred = math.max(minW, math.max(triggerW, widest));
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
      reduceMotionOverride: widget.reduceMotionOverride,
      scaleChild: false,
      overlayBuilder: _buildMenu,
      child: CompositedTransformTarget(
        link: _link,
        child: AdaptiveTapTarget(
          child: BistreInteractive(
            focusNode: _triggerFocus,
            semanticsLabel: widget.semanticsLabel ?? currentLabel,
            semanticsValue: currentLabel,
            expanded: _open,
            pressScale: 0.96,
            hoverScale: 1.012,
            focusBorderRadius: widget.pill
                ? 999
                : (widget.formField ? BistreRadius.r10 : BistreRadius.r8),
            shortcuts: const <ShortcutActivator, Intent>{
              SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
              SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
              SingleActivator(LogicalKeyboardKey.arrowDown): ActivateIntent(),
            },
            onTap: _toggleMenu,
            builder: (context, hovered, focused) {
              final isForm = widget.formField;
              final isQuiet = widget.quiet;
              final radius = widget.pill
                  ? BistreRadius.full
                  : (isForm ? BistreRadius.card : BistreRadius.control);
              final fill = widget.active
                  ? BistreHsv.blendOver(
                      theme.accentWax.withValues(
                        alpha: theme.isDark ? 0.16 : 0.09,
                      ),
                      theme.bgElevated,
                    )
                  : isQuiet
                  ? (_open || hovered ? theme.hoverTint : null)
                  : (isForm || _open || hovered
                        ? theme.bgElevated
                        : theme.bgSurface);
              final restBorder = widget.active
                  ? (isQuiet && !theme.reducedEffects
                        ? theme.accentWax.withValues(
                            alpha: theme.isDark ? 0.34 : 0.24,
                          )
                        : theme.accentBrass)
                  : isQuiet
                  ? (theme.reducedEffects
                        ? theme.borderControl
                        : theme.borderHairline.withValues(alpha: 0))
                  : (widget.pill && !theme.reducedEffects
                        ? theme.borderHairline
                        : theme.borderControl);
              final chevron = VSyncDisclosureChevron(
                open: _open,
                vertical: true,
                size: isForm ? 13 : 11,
                color: widget.active ? theme.accentBrass : theme.inkSecondary,
                reduceMotionOverride: widget.reduceMotionOverride,
              );
              final fillWidth = widget.expand || widget.minTriggerWidth != null;
              final box = EaseDecoration(
                decoration: bistreBox(
                  color: fill,
                  radius: radius,
                  borderColor: _open ? theme.accentBrass : restBorder,
                ),
                child:
                    (isForm
                            ? BistreSpacing.only(
                                s: BistreSpacing.s12,
                                e: BistreSpacing.s4,
                                t: 7,
                                b: 7,
                              )
                            : BistreSpacing.xy(
                                isQuiet ? 10 : (widget.pill ? 12 : 10),
                                isQuiet ? 5 : (widget.pill ? 6 : 7),
                              ))
                        .pad(
                          Row(
                            mainAxisSize: fillWidth
                                ? MainAxisSize.max
                                : MainAxisSize.min,
                            spacing: isForm ? BistreSpacing.s8 : 6,
                            children: [
                              if (current?.leading != null) current!.leading!,
                              Flexible(
                                fit: fillWidth ? FlexFit.tight : FlexFit.loose,
                                child:
                                    (isForm
                                    ? InkText.compact
                                    : InkText.caption)(
                                      currentLabel,
                                      color: widget.active
                                          ? theme.accentBrass
                                          : (isQuiet
                                                ? theme.inkSecondary
                                                : theme.inkPrimary),
                                      fontWeight: widget.active
                                          ? FontWeight.w600
                                          : null,
                                      singleLine: true,
                                    ),
                              ),
                              if (current?.badge case final badge?
                                  when badge.isNotEmpty)
                                InkText.caption(
                                  badge,
                                  color: theme.inkSecondary,
                                  singleLine: true,
                                ),
                              if (isForm)
                                SizedBox(
                                  width: 24,
                                  height: 24,
                                  child: Center(child: chevron),
                                )
                              else
                                chevron,
                            ],
                          ),
                        ),
              );
              final sized = isForm
                  ? box.constrain(minHeight: 40)
                  : (isQuiet ? box : box.constrain(minHeight: 32));
              if (widget.minTriggerWidth case final minW? when !widget.expand) {
                return SizedBox(width: minW, child: sized);
              }
              return sized;
            },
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
      reduceMotionOverride: widget.reduceMotionOverride,
      restoreFocusOnlyIfUnclaimed: widget.restoreFocusOnlyIfUnclaimed,
      surfaceKey: const ValueKey<String>('bistre_dropdown_menu'),
      padding: const EdgeInsetsDirectional.all(5),
      borderRadius: BistreRadius.r10,
      verticalGap: 4,
      child: widget.searchable
          ? BistreSearchableDropdownBody<T>(
              options: widget.options,
              selected: widget.selected,
              onSelected: _selectOption,
              onDismiss: () => _closeMenu(restoreFocus: true),
              searchPlaceholder: widget.searchPlaceholder,
              searchFieldKey: widget.searchFieldKey,
            )
          : Focus(
              canRequestFocus: false,
              skipTraversal: true,
              onKeyEvent: _handleMenuKey,
              child: ScrollEdgeFade(
                fadeColor: theme.bgElevated,
                child: widget.options.length <= 20
                    ? SingleChildScrollView(
                        child: bistreColumn([
                          for (var i = 0; i < widget.options.length; i++) ...[
                            if (i > 0) const FolioDivider(),
                            _buildOptionRow(theme, i),
                          ],
                        ]),
                      )
                    : ListView.separated(
                        padding: EdgeInsetsDirectional.zero,
                        itemCount: widget.options.length,
                        separatorBuilder: (_, _) => const FolioDivider(),
                        itemBuilder: (_, i) => _buildOptionRow(theme, i),
                      ),
              ),
            ),
    );
  }

  Widget _buildOptionRow(BistreThemeData theme, int i) {
    final option = widget.options[i];
    final selected = option.value == widget.selected;
    final highlighted = i == _highlightedIndex;
    final selectedFill = theme.reducedEffects
        ? theme.hoverTint
        : theme.accentBrass.withValues(alpha: theme.isDark ? 0.14 : 0.08);
    return BistreInteractive(
      key: _roving.keyFor(i),
      focusNode: _roving.focusNodeFor(i),
      autofocus: highlighted,
      onTap: () => _selectOption(option),
      selected: selected,
      inMutuallyExclusiveGroup: true,
      semanticsLabel: option.label,
      onHoverChanged: (inside) {
        if (inside && _highlightedIndex != i) {
          setState(() => _highlightedIndex = i);
        }
      },
      showDefaultFocusRing: false,
      builder: (_, hovered, focused) {
        final showFocusBorder = focused && _keyboardFocus;
        return DecoratedBox(
          decoration: BoxDecoration(
            border: BorderDirectional(
              start: BorderSide(
                color: selected ? theme.accentBrass : const Color(0x00000000),
                width: 2.5,
              ),
            ),
          ),
          child: EaseDecoration(
            decoration: BoxDecoration(
              color: selected
                  ? selectedFill
                  : (highlighted || hovered || focused
                        ? theme.hoverTint
                        : null),
              border: Border.all(
                color: showFocusBorder
                    ? focusRingColor(theme)
                    : const Color(0x00000000),
                width: 2,
              ),
            ),
            child: BistreSpacing.xy(10, 8).pad(
              bistreRow(
                [
                  if (option.leading != null) option.leading!,
                  InkText(
                    option.label,
                    role: selected
                        ? InkTextRole.labelStrong
                        : InkTextRole.bodyCompact,
                    color: selected ? theme.accentBrass : theme.inkPrimary,
                    singleLine: true,
                  ).exp,
                  if (option.badge case final badge? when badge.isNotEmpty)
                    InkText.caption(
                      badge,
                      color: theme.inkMuted,
                      tabularFigures: true,
                      singleLine: true,
                    ),
                  if (selected) BistreUiIcon.check.glyph(13, theme.accentBrass),
                ],
                spacing: 8,
                max: true,
              ),
            ),
          ),
        ).constrain(minHeight: minTapTargetFor(context));
      },
    );
  }
}
