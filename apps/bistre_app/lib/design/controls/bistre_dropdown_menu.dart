import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../layout/fuzzy_search.dart';
import '../motion/scroll_edge_fade.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/bistre_live_status.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_decorations.dart';
import '../theme/bistre_theme.dart';
import 'bistre_dropdown.dart';
import 'bistre_interactive.dart';
import 'bistre_keyboard_listbox.dart';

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
  final Map<int, GlobalKey> _itemKeys = <int, GlobalKey>{};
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
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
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
      composingValue: _searchCtrl.value,
    );
    if (next == null) return KeyEventResult.ignored;
    setState(() {
      _highlightedIndex = next;
      _keyboardFocus = true;
    });
    BistreListboxScroll.revealKeyedItem(context, _itemKeys[next]);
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
    final filtered = _index.search(_searchCtrl.text);
    final safeIdx = filtered.isEmpty
        ? 0
        : _highlightedIndex.clamp(0, filtered.length - 1);
    final placeholder = _resolvePlaceholder(l10n);
    final noMatchesText = l10n?.t(L10nKey.commonNoMatches) ?? 'No matches';
    final clearLabel = l10n?.t(L10nKey.settingsClearSearch) ?? 'Clear search';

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
            trailing: _searchCtrl.text.isEmpty
                ? null
                : bistreCloseButton(clearLabel, () {
                    setState(() {
                      _searchCtrl.clear();
                      _highlightedIndex = 0;
                    });
                    _searchFocus.requestFocus();
                  }, size: 12),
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
        const SizedBox(height: 4),
        if (filtered.isEmpty)
          BistreLiveStatus.text(
            noMatchesText,
            padding: BistreSpacing.xy(10, 12),
            debounce: BistreLiveStatus.defaultDebounce,
          )
        else
          Flexible(
            child: ScrollEdgeFade.singleChild(
              controller: _scrollCtrl,
              child: bistreColumn([
                for (var i = 0; i < filtered.length; i++)
                  _buildOptionRow(theme, filtered[i], i, safeIdx),
              ]),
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
    final showFocusBorder =
        highlighted && (_keyboardFocus || _searchCtrl.text.trim().isNotEmpty);
    final semantics = option.badge != null && option.badge!.isNotEmpty
        ? '${option.label} (${option.badge})'
        : option.label;
    return KeyedSubtree(
      key: _itemKeys.putIfAbsent(index, GlobalKey.new),
      child: BistreInteractive(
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
        builder: (_, _, focused) => DecoratedBox(
          decoration: BoxDecoration(
            color: highlighted || selected ? theme.hoverTint : null,
            borderRadius: BistreRadius.chip,
            border: menuFocusBorder(theme, focused: showFocusBorder || focused),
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
                  color: theme.inkPrimary,
                  singleLine: true,
                ).exp,
                if (option.badge case final badge? when badge.isNotEmpty)
                  InkText.caption(
                    badge,
                    color: theme.inkSecondary,
                    singleLine: true,
                  ),
                if (selected) BistreUiIcon.check.glyph(13, theme.accentBrass),
              ],
              spacing: 8,
              max: true,
            ),
          ),
        ).constrain(minHeight: minTapTarget),
      ),
    );
  }
}
