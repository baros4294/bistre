import 'package:flutter/widgets.dart';

import '../layout/bistre_searchable_ledger.dart';
import '../layout/fuzzy_search.dart';
import '../motion/scroll_edge_fade.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_theme.dart';
import 'bistre_focus_ring.dart';
import 'bistre_interactive.dart';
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

/// Shared vertical option list switching lazily to `ListView.builder` for large lists.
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

/// Shared vertical option row rendered by dropdown menus (zero vertical left accent bars).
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
    final selectedFill = theme.activeSelectionFill(theme.bgElevated);
    return BistreInteractive(
      focusNode: focusNode,
      autofocus: autofocus,
      onTap: onTap,
      selected: selected,
      inMutuallyExclusiveGroup: true,
      semanticsLabel: semantics,
      onHoverChanged: onHoverChanged,
      showDefaultFocusRing: false,
      stateBuilder: (context, hovered, focused, pressed) {
        final isActive = highlighted || hovered || focused;
        final rowFill = selected
            ? (isActive || pressed
                  ? oklchSurfaceState(
                      selectedFill,
                      theme,
                      hovered: isActive,
                      pressed: pressed,
                    )
                  : selectedFill)
            : (isActive || pressed
                  ? hoverPressTint(theme, pressed: pressed)
                  : null);
        final labelWidget = searchQuery.isNotEmpty
            ? buildFuzzyHighlightedLabel(
                context: context,
                theme: theme,
                text: option.label,
                query: searchQuery,
                isSelected: selected,
                color: selected ? theme.accentBrass : theme.inkPrimary,
              )
            : InkText(
                option.label,
                role: selected
                    ? InkTextRole.labelStrong
                    : InkTextRole.bodyCompact,
                color: selected ? theme.accentBrass : theme.inkPrimary,
                singleLine: true,
              );
        final showBorder = useFocusBorder && focused && showKeyCue;
        final content = EaseDecoration(
          snap: pressed,
          decoration: BoxDecoration(
            color: rowFill,
            borderRadius: BistreRadius.chip,
            border: Border.all(
              color: showBorder
                  ? calibratedFocusRingColor(theme)
                  : (selected && theme.reducedEffects
                        ? theme.borderControl
                        : const Color(0x00000000)),
            ),
          ),
          child: BistreSpacing.xy(10, 8).pad(
            bistreRow(
              [
                if (option.leading != null) option.leading!,
                labelWidget.exp,
                if (hasBadge)
                  InkText.caption(
                    badge,
                    color: theme.inkMuted,
                    tabularFigures: true,
                    singleLine: true,
                  ),
                if (selected) BistreUiIcon.check.glyph(14, theme.accentBrass),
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

/// Searchable vertical listbox body rendered inside [BistreDropdown]'s popover,
/// backed by [BistreSearchableLedger].
class BistreSearchableDropdownBody<T> extends StatelessWidget {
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
  Widget build(BuildContext context) =>
      BistreSearchableLedger<BistreDropdownOption<T>>(
        items: options,
        labelOf: (o) => o.label,
        badgeOf: (o) => o.badge ?? '',
        leadingOf: (o, _) => o.leading ?? const SizedBox.shrink(),
        searchFieldsOf: dropdownOptionSearchFields,
        isSelected: (o) => o.value == selected,
        onSelected: onSelected,
        onDismiss: onDismiss,
        searchPlaceholder: searchPlaceholder ?? '',
        searchFieldKey:
            searchFieldKey ??
            const ValueKey<String>('bistre_dropdown_search_input'),
        showDividers: false,
        frameless: true,
        autofocus: true,
        compact: true,
        maxHeight: listMaxHeight,
        fadeColor: BistreTheme.of(context).bgElevated,
        itemBuilder: (_, opt, sel, highlighted, query, onTap, onHover) =>
            BistreDropdownOptionRow<T>(
              option: opt,
              selected: sel,
              highlighted: highlighted,
              showKeyCue: highlighted,
              includeBadgeInSemantics: true,
              searchQuery: query,
              onTap: onTap,
              onHoverChanged: onHover,
            ),
      );
}
