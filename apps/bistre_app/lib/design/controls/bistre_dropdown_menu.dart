import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../layout/fuzzy_search.dart';
import '../motion/scroll_edge_fade.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_theme.dart';
import 'bistre_focus_ring.dart';
import 'bistre_interactive.dart';
import 'bistre_keyboard_listbox.dart';
import 'press_feedback.dart';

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

/// Search fields indexed for a [BistreDropdownOption] during fuzzy filtering.
List<String> dropdownOptionSearchFields<T>(BistreDropdownOption<T> option) =>
    <String>[
      option.label,
      if (option.badge case final badge? when badge.isNotEmpty) badge,
      ...option.searchTerms,
      option.value.toString(),
    ];

/// Filters [options] by [query] using diacritic-tolerant fuzzy subsequence matching.
List<BistreDropdownOption<T>> filterDropdownOptions<T>(
  List<BistreDropdownOption<T>> options,
  String query,
) {
  if (query.trim().isEmpty) return options;
  return FuzzySearchIndex<BistreDropdownOption<T>>(
    options,
    fieldsOf: dropdownOptionSearchFields,
  ).search(query);
}

/// Shared vertical option list that switches lazily to `ListView.builder` for large lists.
class BistreDropdownOptionList extends StatelessWidget {
  const BistreDropdownOptionList({
    super.key,
    required this.itemCount,
    required this.itemBuilder,
    required this.fadeColor,
    this.controller,
    this.eagerLimit = 16,
  });

  final int itemCount;
  final IndexedWidgetBuilder itemBuilder;
  final Color fadeColor;
  final ScrollController? controller;
  final int eagerLimit;

  @override
  Widget build(BuildContext context) => ScrollEdgeFade(
    fadeColor: fadeColor,
    child: itemCount <= eagerLimit
        ? SingleChildScrollView(
            controller: controller,
            child: bistreColumn([
              for (var i = 0; i < itemCount; i++) itemBuilder(context, i),
            ], spacing: 2),
          )
        : ListView.builder(
            controller: controller,
            padding: EdgeInsetsDirectional.zero,
            itemCount: itemCount,
            itemBuilder: (context, i) =>
                BistreSpacing.only(t: i > 0 ? 2 : 0)
                    .pad(itemBuilder(context, i)),
          ),
  );
}

/// Shared vertical option row rendered by both searchable and non-searchable dropdowns.
class BistreDropdownOptionRow<T> extends StatelessWidget {
  const BistreDropdownOptionRow({
    super.key,
    required this.option,
    required this.selected,
    required this.highlighted,
    required this.onTap,
    required this.onHoverChanged,
    this.focusNode,
    this.autofocus = false,
    this.showKeyCue = false,
    this.useFocusBorder = false,
    this.includeBadgeInSemantics = false,
    this.searchQuery = '',
  });

  final BistreDropdownOption<T> option;
  final bool selected,
      highlighted,
      autofocus,
      showKeyCue,
      useFocusBorder,
      includeBadgeInSemantics;
  final String searchQuery;
  final VoidCallback onTap;
  final ValueChanged<bool> onHoverChanged;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final badge = option.badge;
    final hasBadge = badge != null && badge.isNotEmpty;
    final semantics = includeBadgeInSemantics && hasBadge
        ? '${option.label} ($badge)'
        : option.label;
    final selectedFill = theme.reducedEffects
        ? theme.hoverTint
        : BistreHsv.blendOver(
            theme.accentBrass.withValues(alpha: theme.isDark ? 0.16 : 0.09),
            theme.bgElevated,
          );
    return BistreInteractive(
      focusNode: focusNode,
      autofocus: autofocus,
      onTap: onTap,
      selected: selected,
      inMutuallyExclusiveGroup: true,
      semanticsLabel: semantics,
      onHoverChanged: onHoverChanged,
      showDefaultFocusRing: false,
      builder: (context, hovered, focused) {
        final isActive = highlighted || hovered || focused;
        final rowFill = selected
            ? (isActive
                  ? oklchSurfaceState(selectedFill, theme, hovered: true)
                  : selectedFill)
            : (isActive ? theme.hoverTint : null);
        final indicatorColor = selected
            ? theme.accentBrass
            : (isActive
                  ? (theme.reducedEffects
                        ? theme.borderControl
                        : theme.borderControl.withValues(
                            alpha: theme.isDark ? 0.72 : 0.62,
                          ))
                  : const Color(0x00000000));
        final labelWidget = searchQuery.isNotEmpty
            ? buildFuzzyHighlightedLabel(
                context: context,
                theme: theme,
                text: option.label,
                query: searchQuery,
                isSelected: selected,
              )
            : InkText(
                option.label,
                role: selected
                    ? InkTextRole.labelStrong
                    : InkTextRole.bodyCompact,
                color: selected ? theme.accentBrass : theme.inkPrimary,
                singleLine: true,
              );
        final content = EaseDecoration(
          decoration: BoxDecoration(
            color: rowFill,
            borderRadius: BistreRadius.chip,
            border: useFocusBorder
                ? Border.all(
                    color: focused && showKeyCue
                        ? calibratedFocusRingColor(theme)
                        : const Color(0x00000000),
                    width: 2,
                  )
                : null,
          ),
          child: BistreSpacing.steb(6, 8, 10, 8).pad(
            bistreRow(
              [
                SizedBox(
                  width: 2.5,
                  height: 14,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: indicatorColor,
                      borderRadius: BistreRadius.full,
                    ),
                  ),
                ),
                if (option.leading != null) option.leading!,
                labelWidget.exp,
                if (hasBadge)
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
        ).constrain(minHeight: minTapTargetFor(context));
        return useFocusBorder
            ? content
            : BistreFocusWithinRing(
                hasFocusWithin: focused || showKeyCue,
                borderRadius: BistreRadius.chip,
                child: content,
              );
      },
    );
  }
}

/// Searchable vertical listbox body rendered inside [BistreDropdown]'s popover.
class BistreSearchableDropdownBody<T> extends StatefulWidget {
  const BistreSearchableDropdownBody({
    super.key,
    required this.options,
    required this.selected,
    required this.onSelected,
    required this.onDismiss,
    this.searchPlaceholder,
    this.searchFieldKey,
    this.listMaxHeight = 250,
  });

  final List<BistreDropdownOption<T>> options;
  final T selected;
  final ValueChanged<BistreDropdownOption<T>> onSelected;
  final VoidCallback onDismiss;
  final String? searchPlaceholder;
  final Key? searchFieldKey;
  final double listMaxHeight;

  @override
  State<BistreSearchableDropdownBody<T>> createState() =>
      _BistreSearchableDropdownBodyState<T>();
}

class _BistreSearchableDropdownBodyState<T>
    extends State<BistreSearchableDropdownBody<T>> {
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode(
    debugLabel: 'bistre_dropdown_search',
  );
  final ScrollController _scrollCtrl = ScrollController();
  late FuzzySearchIndex<BistreDropdownOption<T>> _index;
  int _highlightedIndex = 0;
  bool _keyboardFocus = false;

  @override
  void initState() {
    super.initState();
    _index = _buildIndex();
    final idx = widget.options.indexWhere((o) => o.value == widget.selected);
    _highlightedIndex = idx >= 0 ? idx : 0;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _searchFocus.requestFocus();
      if (_highlightedIndex > 0) {
        BistreListboxScroll.revealScrollIndex(
          context,
          _scrollCtrl,
          index: _highlightedIndex,
          itemCount: widget.options.length,
          reduceMotionOverride: true,
        );
      }
    });
  }

  @override
  void didUpdateWidget(covariant BistreSearchableDropdownBody<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.options, widget.options)) _index = _buildIndex();
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    _searchFocus.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  FuzzySearchIndex<BistreDropdownOption<T>> _buildIndex() =>
      FuzzySearchIndex<BistreDropdownOption<T>>(
        widget.options,
        fieldsOf: dropdownOptionSearchFields,
      );

  KeyEventResult _handleKey(
    FocusNode _,
    KeyEvent event,
    List<BistreDropdownOption<T>> filtered,
  ) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      widget.onDismiss();
      return KeyEventResult.handled;
    }
    if (filtered.isEmpty) return KeyEventResult.ignored;
    final next = BistreListboxStep.nextIndex(
      event,
      currentIndex: _highlightedIndex,
      itemCount: filtered.length,
      allowHomeEnd: _searchCtrl.text.isEmpty,
      allowRepeat: true,
      composingValue: _searchCtrl.value,
    );
    if (next == null) return KeyEventResult.ignored;
    setState(() {
      _highlightedIndex = next;
      _keyboardFocus = true;
    });
    BistreListboxScroll.revealScrollIndex(
      context,
      _scrollCtrl,
      index: next,
      itemCount: filtered.length,
    );
    return KeyEventResult.handled;
  }

  String _resolvePlaceholder(BistreLocalizationController? l10n) =>
      widget.searchPlaceholder != null && widget.searchPlaceholder!.isNotEmpty
      ? widget.searchPlaceholder!
      : l10n?.t(L10nKey.settingsSearchPlaceholder) ?? 'Search...';

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = context
        .dependOnInheritedWidgetOfExactType<BistreLocalizations>()
        ?.notifier;
    final query = _searchCtrl.text.trim();
    final filtered = _index.search(query);
    final safeIdx = filtered.isEmpty
        ? 0
        : _highlightedIndex.clamp(0, filtered.length - 1);
    final placeholder = _resolvePlaceholder(l10n);
    final countText = query.isNotEmpty
        ? '${filtered.length} / ${widget.options.length}'
        : '${widget.options.length}';

    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (node, event) => _handleKey(node, event, filtered),
      child: bistreColumn([
        BistreSpacing.steb(2, 2, 2, 6).pad(
          QuillInput(
            key:
                widget.searchFieldKey ??
                const ValueKey<String>('bistre_dropdown_search_input'),
            controller: _searchCtrl,
            focusNode: _searchFocus,
            placeholder: placeholder,
            semanticsLabel: placeholder,
            maxLines: 1,
            compact: true,
            leading: BistreUiIcon.search.glyph(13, theme.inkSecondary),
            trailing: bistreRow([
              if (widget.options.isNotEmpty)
                Directionality(
                  textDirection: TextDirection.ltr,
                  child: InkText.caption(
                    countText,
                    color: theme.inkMuted,
                    tabularFigures: true,
                    singleLine: true,
                  ),
                ),
              if (_searchCtrl.text.isNotEmpty)
                bistreCloseButton(
                  l10n?.t(L10nKey.settingsClearSearch) ?? 'Clear search',
                  () {
                    setState(() {
                      _searchCtrl.clear();
                      _highlightedIndex = 0;
                    });
                    _searchFocus.requestFocus();
                  },
                  size: 12,
                ),
            ], spacing: 4),
            onChanged: (_) => setState(() {
              _highlightedIndex = 0;
              _keyboardFocus = true;
            }),
            onSubmitted: () {
              if (filtered.isNotEmpty) widget.onSelected(filtered[safeIdx]);
            },
          ),
        ),
        const FolioDivider(),
        if (filtered.isEmpty)
          FolioEmptyState.compact(
            icon: BistreUiIcon.search,
            title: l10n?.t(L10nKey.commonNoMatches) ?? 'No matches',
            announce: true,
            padding: BistreSpacing.xy(10, 10),
          )
        else
          Flexible(
            child: BistreDropdownOptionList(
              itemCount: filtered.length,
              fadeColor: theme.bgElevated,
              controller: _scrollCtrl,
              itemBuilder: (_, i) {
                final opt = filtered[i];
                final highlighted = i == safeIdx;
                return BistreDropdownOptionRow<T>(
                  option: opt,
                  selected: opt.value == widget.selected,
                  highlighted: highlighted,
                  showKeyCue:
                      highlighted && (_keyboardFocus || query.isNotEmpty),
                  includeBadgeInSemantics: true,
                  searchQuery: query,
                  onTap: () => widget.onSelected(opt),
                  onHoverChanged: (inside) {
                    if (inside && _highlightedIndex != i) {
                      setState(() {
                        _highlightedIndex = i;
                        _keyboardFocus = false;
                      });
                    }
                  },
                );
              },
            ).constrain(maxHeight: widget.listMaxHeight),
          ),
      ]),
    );
  }
}
