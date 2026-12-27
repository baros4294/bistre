import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../layout/fuzzy_search.dart';
import '../motion/scroll_edge_fade.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_theme.dart';
import 'bistre_dropdown.dart';
import 'bistre_focus_ring.dart';
import 'bistre_interactive.dart';
import 'bistre_keyboard_listbox.dart';
import 'press_feedback.dart';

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
      if (mounted) _searchFocus.requestFocus();
    });
  }

  @override
  void didUpdateWidget(covariant BistreSearchableDropdownBody<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.options, widget.options)) {
      _index = _buildIndex();
    }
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

  String _resolvePlaceholder(BistreLocalizationController? l10n) {
    if (widget.searchPlaceholder case final custom? when custom.isNotEmpty) {
      return custom;
    }
    return l10n?.t(L10nKey.settingsSearchPlaceholder) ?? 'Search...';
  }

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
    final noMatchesText = l10n?.t(L10nKey.commonNoMatches) ?? 'No matches';
    final clearLabel = l10n?.t(L10nKey.settingsClearSearch) ?? 'Clear search';
    final countText = query.isNotEmpty
        ? '${filtered.length} / ${widget.options.length}'
        : '${widget.options.length}';

    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (node, event) => _handleKey(node, event, filtered),
      child: bistreColumn([
        Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(2, 2, 2, 6),
          child: QuillInput(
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
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 4,
              children: [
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
                  bistreCloseButton(clearLabel, () {
                    setState(() {
                      _searchCtrl.clear();
                      _highlightedIndex = 0;
                    });
                    _searchFocus.requestFocus();
                  }, size: 12),
              ],
            ),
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
            title: noMatchesText,
            announce: true,
            padding: BistreSpacing.xy(10, 10),
          )
        else
          Flexible(
            child: ScrollEdgeFade(
              fadeColor: theme.bgElevated,
              child: filtered.length <= 16
                  ? SingleChildScrollView(
                      controller: _scrollCtrl,
                      child: bistreColumn([
                        for (var i = 0; i < filtered.length; i++) ...[
                          if (i > 0) const FolioDivider(),
                          _buildOptionRow(theme, filtered[i], i, safeIdx),
                        ],
                      ]),
                    )
                  : ListView.separated(
                      controller: _scrollCtrl,
                      padding: EdgeInsetsDirectional.zero,
                      itemCount: filtered.length,
                      separatorBuilder: (_, _) => const FolioDivider(),
                      itemBuilder: (_, i) =>
                          _buildOptionRow(theme, filtered[i], i, safeIdx),
                    ),
            ).constrain(maxHeight: widget.listMaxHeight),
          ),
      ]),
    );
  }

  Widget _buildOptionRow(
    BistreThemeData theme,
    BistreDropdownOption<T> option,
    int index,
    int safeIdx,
  ) {
    final selected = option.value == widget.selected;
    final highlighted = index == safeIdx;
    final showKeyCue =
        highlighted && (_keyboardFocus || _searchCtrl.text.trim().isNotEmpty);
    final semantics = option.badge != null && option.badge!.isNotEmpty
        ? '${option.label} (${option.badge})'
        : option.label;
    final selectedFill = theme.reducedEffects
        ? theme.hoverTint
        : theme.accentBrass.withValues(alpha: theme.isDark ? 0.14 : 0.08);
    final railColor = selected
        ? theme.accentBrass
        : showKeyCue
        ? theme.accentBrass.withValues(alpha: theme.isDark ? 0.55 : 0.45)
        : const Color(0x00000000);
    return BistreInteractive(
      onTap: () => widget.onSelected(option),
      selected: selected,
      inMutuallyExclusiveGroup: true,
      semanticsLabel: semantics,
      onHoverChanged: (inside) {
        if (inside && _highlightedIndex != index) {
          setState(() {
            _highlightedIndex = index;
            _keyboardFocus = false;
          });
        }
      },
      showDefaultFocusRing: false,
      builder: (_, hovered, focused) => BistreFocusWithinRing(
        hasFocusWithin: focused || showKeyCue,
        borderRadius: BistreRadius.chip,
        child: EaseDecoration(
          decoration: BoxDecoration(
            color: selected
                ? selectedFill
                : (highlighted || hovered || focused ? theme.hoverTint : null),
            border: BorderDirectional(
              start: BorderSide(color: railColor, width: 2.5),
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
        ).constrain(minHeight: minTapTargetFor(context)),
      ),
    );
  }
}
