import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../layout/label_control_layout.dart';
import '../motion/sliding_rubric_rail.dart';
import '../overlays/popover_placement.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_decorations.dart'
    show
        Folio3DBevelOverlay,
        FolioCarvedWell,
        folioCardPressedShadows,
        folioCardSurfaceGradient,
        folioKeycapShadows,
        folioRecessedFill;
import '../theme/bistre_theme.dart';
import 'bistre_dropdown_menu.dart';
import 'bistre_focus_ring.dart';
import 'bistre_interactive.dart';
import 'bistre_keyboard_listbox.dart';
import 'press_feedback.dart';

export 'bistre_dropdown_menu.dart' show BistreDropdownOption;

/// Compact vertical dropdown picker composed strictly from Bistre's Ink Primitives.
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
    this.carved = false,
    this.active = false,
    this.searchable = false,
    this.autoSearchThreshold,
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
  final int? autoSearchThreshold;
  final bool alignStart,
      preferAbove,
      expand,
      pill,
      quiet,
      formField,
      carved,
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
  final ScrollController _menuScroll = ScrollController();
  final BistreRovingFocusList _roving = BistreRovingFocusList(
    debugLabelPrefix: 'bistre_dropdown_option',
  );

  bool _open = false, _keyboardFocus = false;
  int _highlightedIndex = 0;

  void _onPopoverOpenChanged() {
    final next = _popover.openListenable.value;
    if (_open != next && mounted) setState(() => _open = next);
  }

  bool get _useSearch =>
      widget.searchable ||
      (widget.autoSearchThreshold != null &&
          widget.options.length >= widget.autoSearchThreshold!);

  void _syncRoving() =>
      _roving.syncCount(_useSearch ? 0 : widget.options.length);

  @override
  void initState() {
    super.initState();
    _popover.openListenable.addListener(_onPopoverOpenChanged);
    _syncRoving();
  }

  @override
  void didUpdateWidget(covariant BistreDropdown<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncRoving();
  }

  @override
  void dispose() {
    _popover.openListenable.removeListener(_onPopoverOpenChanged);
    _popover.dispose();
    _triggerFocus.dispose();
    _menuScroll.dispose();
    _roving.dispose();
    super.dispose();
  }

  int _selectedIndex() {
    final idx = widget.options.indexWhere((o) => o.value == widget.selected);
    return idx >= 0 ? idx : 0;
  }

  void _revealOption(int index) {
    if (widget.options.length > 20) {
      BistreListboxScroll.revealScrollIndex(
        context,
        _menuScroll,
        index: index,
        itemCount: widget.options.length,
        reduceMotionOverride: widget.reduceMotionOverride,
      );
    }
    _roving.focusAndReveal(
      context,
      index,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
  }

  void _openMenu({bool keyboard = false}) {
    if (widget.options.isEmpty) return;
    _syncRoving();
    final initialIndex = _selectedIndex();
    setState(() {
      _open = true;
      _highlightedIndex = initialIndex;
      _keyboardFocus = keyboard;
    });
    _popover.show();
    if (!_useSearch) _revealOption(initialIndex);
  }

  void _closeMenu({bool restoreFocus = false, bool immediate = false}) {
    if (_open) setState(() => _open = false);
    immediate ? _popover.hideNow() : _popover.hide();
    if (restoreFocus && mounted && _triggerFocus.canRequestFocus) {
      _triggerFocus.requestFocus();
    }
  }

  void _toggleMenu() => _open
      ? _closeMenu(restoreFocus: true)
      : _openMenu(
          keyboard: _triggerFocus.hasFocus && !BistreFocusModality.isSuppressed,
        );

  void _selectOption(BistreDropdownOption<T> opt) {
    _closeMenu(restoreFocus: true);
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
      final labelW = measureSingleLineWidth(
        opt.label,
        style,
        textDirection: dir,
        textScaler: scaler,
      );
      final leadingW = opt.leading != null ? 22.0 : 0.0;
      final badge = opt.badge;
      final badgeW = badge != null && badge.isNotEmpty
          ? measureSingleLineWidth(
                  badge,
                  badgeStyle,
                  textDirection: dir,
                  textScaler: scaler,
                ) +
                8.0
          : 0.0;
      final rowW = labelW + leadingW + badgeW + 56.0;
      if (rowW > widest) widest = rowW;
    }
    final triggerBox = this.context.findRenderObject();
    final triggerW = triggerBox is RenderBox && triggerBox.hasSize
        ? triggerBox.size.width
        : 0.0;
    final minW = _useSearch
        ? math.max(widget.minMenuWidth, 224.0)
        : widget.minMenuWidth;
    final preferred = math.max(
      minW,
      math.max(triggerW, math.min(widest, 420.0)),
    );
    return PopoverPlacement.popoverWidthFor(context, preferred);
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
      _revealOption(next);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.space) {
      _selectOption(widget.options[_highlightedIndex.clamp(0, count - 1)]);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Widget _buildTrigger(
    BistreThemeData theme,
    BistreDropdownOption<T>? current,
    String currentLabel,
    bool hovered,
    bool pressed,
  ) {
    final isForm = widget.formField;
    final isQuiet = widget.quiet;
    final radius = widget.pill
        ? BistreRadius.full
        : (isForm ? BistreRadius.card : BistreRadius.control);
    final activeBase = BistreHsv.blendOver(
      theme.accentWax.withValues(alpha: theme.isDark ? 0.16 : 0.09),
      theme.bgElevated,
    );
    final fill = widget.active
        ? oklchSurfaceState(
            activeBase,
            theme,
            hovered: hovered,
            pressed: pressed,
          )
        : isQuiet
        ? (_open || hovered || pressed
              ? hoverPressTint(theme, pressed: pressed)
              : null)
        : oklchSurfaceState(
            theme.bgElevated,
            theme,
            hovered: hovered,
            pressed: pressed,
          );
    final hoverBorder = Color(
      BistreContrast.resolveHoverBorder(
        inkPrimary: theme.inkPrimary.toARGB32(),
        inkSecondary: theme.inkSecondary.toARGB32(),
        isDark: theme.isDark,
        reducedEffects: theme.reducedEffects,
      ),
    );
    final restBorder = widget.active
        ? (isQuiet && !theme.reducedEffects
              ? theme.accentWax.withValues(alpha: theme.isDark ? 0.34 : 0.24)
              : theme.accentBrass)
        : isQuiet
        ? (theme.reducedEffects
              ? theme.borderControl
              : hovered || pressed
              ? theme.borderHairline
              : theme.borderHairline.withValues(alpha: 0))
        : (hovered || pressed
              ? hoverBorder
              : (theme.reducedEffects || isForm
                    ? theme.borderControl
                    : theme.borderHairline));
    final chevron = VSyncDisclosureChevron(
      open: _open,
      vertical: true,
      color: widget.active ? theme.accentBrass : theme.inkSecondary,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    final fillWidth = widget.expand;
    final pad = isForm
        ? BistreSpacing.steb(BistreSpacing.s12, 7, BistreSpacing.s4, 7)
        : BistreSpacing.xy(
            isQuiet ? 10 : (widget.pill ? 12 : 10),
            isQuiet ? 5 : (widget.pill ? 5 : 6),
          );
    final triggerBody = pad.pad(
      Row(
        mainAxisSize: fillWidth ? MainAxisSize.max : MainAxisSize.min,
        spacing: isForm ? BistreSpacing.s8 : 6,
        children: [
          if (current?.leading != null) current!.leading!,
          Flexible(
            fit: fillWidth ? FlexFit.tight : FlexFit.loose,
            child: (isForm ? InkText.compact : InkText.caption)(
              currentLabel,
              color: widget.active
                  ? theme.accentBrass
                  : (isQuiet ? theme.inkSecondary : theme.inkPrimary),
              fontWeight: widget.active ? FontWeight.w600 : null,
              singleLine: true,
            ),
          ),
          if (current?.badge case final badge? when badge.isNotEmpty)
            InkText.caption(
              badge,
              color: theme.inkSecondary,
              tabularFigures: true,
              singleLine: true,
            ),
          if (isForm)
            SizedBox.square(dimension: 24, child: chevron.centered)
          else
            chevron,
        ],
      ),
    );
    final triggerBorder = _open ? theme.accentBrass : restBorder;
    final useCarvedForm =
        (isForm || widget.carved) && !_open && !theme.reducedEffects;
    final isRaisedChip =
        !isQuiet && !isForm && !widget.carved && !theme.reducedEffects;
    final Widget box = useCarvedForm
        ? FolioCarvedWell(
            radius: radius,
            fill: hovered || pressed
                ? fill
                : folioRecessedFill(theme, host: theme.bgElevated),
            borderColor: triggerBorder,
            depth: widget.carved ? 0.85 : 1.0,
            child: triggerBody,
          )
        : EaseDecoration(
            snap: pressed,
            decoration: BoxDecoration(
              color: isRaisedChip ? null : fill,
              gradient: isRaisedChip
                  ? folioCardSurfaceGradient(theme, base: fill)
                  : null,
              borderRadius: radius,
              border: Border.all(color: triggerBorder),
              boxShadow: isRaisedChip
                  ? (pressed
                        ? folioCardPressedShadows(theme)
                        : folioKeycapShadows(theme))
                  : null,
            ),
            child: isRaisedChip
                ? ClipRRect(
                    borderRadius: radius,
                    child: Folio3DBevelOverlay(
                      radius: radius,
                      child: triggerBody,
                    ),
                  )
                : triggerBody,
          );
    final sized = isForm
        ? box.constrain(minHeight: 40)
        : (isQuiet ? box : box.constrain(minHeight: 32));
    final constrained = switch (widget.minTriggerWidth) {
      final minW? when !widget.expand => ConstrainedBox(
        constraints: BoxConstraints(minWidth: minW),
        child: sized,
      ),
      _ => sized,
    };
    return isForm
        ? constrained
        : Center(
            heightFactor: 1.0,
            widthFactor: widget.expand ? null : 1.0,
            child: constrained,
          );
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
          compact: !widget.formField,
          child: BistreInteractive(
            focusNode: _triggerFocus,
            semanticsLabel: widget.semanticsLabel ?? currentLabel,
            semanticsValue: currentLabel,
            expanded: _open,
            pressScale: 0.98,
            focusBorderRadius: widget.pill
                ? 999
                : (widget.formField ? BistreRadius.r10 : BistreRadius.r8),
            shortcuts: const <ShortcutActivator, Intent>{
              SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
              SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
              SingleActivator(LogicalKeyboardKey.arrowDown): ActivateIntent(),
            },
            onTap: _toggleMenu,
            stateBuilder: (context, hovered, _, pressed) =>
                _buildTrigger(theme, current, currentLabel, hovered, pressed),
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
      preferredMaxHeight: _useSearch ? 380 : 320,
      alignStart: widget.alignStart,
      preferAbove: widget.preferAbove,
      preferBelow: !widget.preferAbove,
      reduceMotionOverride: widget.reduceMotionOverride,
      restoreFocusOnlyIfUnclaimed: widget.restoreFocusOnlyIfUnclaimed,
      surfaceKey: const ValueKey<String>('bistre_dropdown_menu'),
      padding: const EdgeInsetsDirectional.all(5),
      borderRadius: BistreRadius.r10,
      verticalGap: 4,
      child: _useSearch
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
              child: BistreDropdownOptionList(
                itemCount: widget.options.length,
                fadeColor: theme.bgElevated,
                controller: _menuScroll,
                eagerLimit: 20,
                itemBuilder: (_, i) {
                  final opt = widget.options[i];
                  return BistreDropdownOptionRow<T>(
                    key: _roving.keyFor(i),
                    focusNode: _roving.focusNodeFor(i),
                    autofocus: i == _highlightedIndex,
                    option: opt,
                    selected: opt.value == widget.selected,
                    highlighted: i == _highlightedIndex,
                    showKeyCue: _keyboardFocus,
                    useFocusBorder: true,
                    onTap: () => _selectOption(opt),
                    onHoverChanged: (inside) {
                      if (inside && _highlightedIndex != i) {
                        setState(() => _highlightedIndex = i);
                      }
                    },
                  );
                },
              ),
            ),
    );
  }
}
