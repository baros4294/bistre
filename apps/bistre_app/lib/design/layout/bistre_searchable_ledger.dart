import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../controls/bistre_interactive.dart';
import '../controls/bistre_keyboard_listbox.dart';
import '../controls/bistre_search_field.dart';
import '../controls/press_feedback.dart';
import '../motion/scroll_edge_fade.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_theme.dart';
import 'fuzzy_search.dart';

export 'search_highlight_spans.dart'
    show buildFuzzyHighlightedLabel, fuzzyMatchHighlightColors;

/// Unified virtualized vertical fuzzy-searchable listbox with keyboard
/// Up/Down/Home/End/Enter/Escape navigation, fuzzy highlight spans, constant
/// `1 px` borders, and zero vertical left accent bars.
class BistreSearchableLedger<T> extends StatefulWidget {
  const BistreSearchableLedger({
    super.key,
    required this.items,
    required this.labelOf,
    required this.searchFieldsOf,
    required this.isSelected,
    required this.onSelected,
    this.subtitleOf,
    this.leadingOf,
    this.trailingOf,
    this.badgeOf,
    this.itemBuilder,
    this.onDismiss,
    this.searchPlaceholder = '',
    this.showSearch = true,
    this.showDividers = true,
    this.frameless = false,
    this.fillHeight = false,
    this.autofocus = false,
    this.compact = false,
    this.maxHeight = 240,
    this.labelDirection,
    this.fadeColor,
    this.searchFieldKey,
    this.listKey,
    this.emptyTitle,
  });

  final List<T> items;
  final String Function(T item) labelOf;
  final String Function(T item)? subtitleOf, badgeOf;
  final Widget Function(T item, bool selected)? leadingOf;
  final Widget? Function(T item, bool selected)? trailingOf;
  final Widget Function(
    BuildContext context,
    T item,
    bool selected,
    bool highlighted,
    String query,
    VoidCallback onSelect,
    ValueChanged<bool> onHoverChanged,
  )?
  itemBuilder;
  final Iterable<String> Function(T item) searchFieldsOf;
  final bool Function(T item) isSelected;
  final ValueChanged<T> onSelected;
  final VoidCallback? onDismiss;
  final String searchPlaceholder;
  final String? emptyTitle;
  final bool showSearch,
      showDividers,
      frameless,
      fillHeight,
      autofocus,
      compact;
  final double maxHeight;
  final TextDirection? labelDirection;
  final Color? fadeColor;
  final Key? searchFieldKey, listKey;

  @override
  State<BistreSearchableLedger<T>> createState() =>
      _BistreSearchableLedgerState<T>();
}

class _BistreSearchableLedgerState<T> extends State<BistreSearchableLedger<T>> {
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode(debugLabel: 'searchable_ledger');
  final ScrollController _scrollCtrl = ScrollController();

  late FuzzySearchIndex<T> _index;
  String? _cachedQuery;
  List<T>? _cachedFiltered;
  int _highlightedIndex = 0;
  bool _searchHasFocus = false, _keyboardNavigated = false;

  FuzzySearchIndex<T> _buildIndex() => FuzzySearchIndex<T>(
    widget.items,
    fieldsOf: (item) => widget.searchFieldsOf(item).toList(growable: false),
  );

  List<T> _filteredFor(String query) {
    if (_cachedFiltered != null && _cachedQuery == query) {
      return _cachedFiltered!;
    }
    _cachedQuery = query;
    return _cachedFiltered = _index.search(query);
  }

  void _onSearchFocusChanged() {
    final hasFocus = _searchFocus.hasFocus;
    if (_searchHasFocus != hasFocus || (!hasFocus && _keyboardNavigated)) {
      setState(() {
        _searchHasFocus = hasFocus;
        if (!hasFocus) _keyboardNavigated = false;
      });
    }
  }

  @override
  void initState() {
    super.initState();
    _index = _buildIndex();
    final selectedIdx = widget.items.indexWhere(widget.isSelected);
    _highlightedIndex = selectedIdx >= 0 ? selectedIdx : 0;
    _searchFocus.addListener(_onSearchFocusChanged);
    if (widget.autofocus && widget.showSearch) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _searchFocus.requestFocus();
        if (_highlightedIndex > 0) {
          BistreListboxScroll.revealScrollIndex(
            context,
            _scrollCtrl,
            index: _highlightedIndex,
            itemCount: widget.items.length,
            reduceMotionOverride: true,
          );
        }
      });
    }
  }

  @override
  void didUpdateWidget(covariant BistreSearchableLedger<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.items, widget.items)) {
      _index = _buildIndex();
      _cachedFiltered = null;
      _cachedQuery = null;
    }
  }

  @override
  void dispose() {
    _searchFocus.removeListener(_onSearchFocusChanged);
    _searchCtrl.dispose();
    _searchFocus.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  void _moveHighlight(int next, int count) {
    setState(() {
      _highlightedIndex = next;
      _keyboardNavigated = true;
    });
    BistreListboxScroll.revealScrollIndex(
      context,
      _scrollCtrl,
      index: next,
      itemCount: count,
    );
  }

  KeyEventResult _handleKey(KeyEvent event, List<T> filtered, int safeIdx) {
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.escape &&
        !isImeComposing(_searchCtrl.value)) {
      if (_searchCtrl.text.isNotEmpty) {
        _searchCtrl.clear();
        setState(() => _highlightedIndex = 0);
        return KeyEventResult.handled;
      }
      if (widget.onDismiss case final dismiss?) {
        dismiss();
        return KeyEventResult.handled;
      }
    }
    if (!widget.showSearch &&
        event is KeyDownEvent &&
        (event.logicalKey == LogicalKeyboardKey.enter ||
            event.logicalKey == LogicalKeyboardKey.numpadEnter) &&
        filtered.isNotEmpty) {
      widget.onSelected(filtered[safeIdx]);
      return KeyEventResult.handled;
    }
    final next = BistreListboxStep.nextIndex(
      event,
      currentIndex: _highlightedIndex,
      itemCount: filtered.length,
      allowHomeEnd: !widget.showSearch || _searchCtrl.text.isEmpty,
      allowRepeat: true,
      composingValue: _searchCtrl.value,
    );
    if (next == null) return KeyEventResult.ignored;
    _moveHighlight(next, filtered.length);
    return KeyEventResult.handled;
  }

  Widget _buildDefaultRow(
    BuildContext context,
    BistreThemeData theme,
    T item,
    bool selected,
    bool highlighted,
    String query,
    VoidCallback onSelect,
    ValueChanged<bool> onHoverChanged,
  ) {
    final label = widget.labelOf(item);
    final subtitle = widget.subtitleOf?.call(item) ?? '';
    final badge = widget.badgeOf?.call(item) ?? '';
    final leading = widget.leadingOf?.call(item, selected);
    final trailing = widget.trailingOf?.call(item, selected);
    final activeFill = theme.activeSelectionFill(theme.bgElevated);
    final showKeyCue =
        highlighted &&
        (_searchHasFocus || _keyboardNavigated || query.isNotEmpty);
    return AdaptiveTapTarget(
      compact: true,
      child: BistreInteractive(
        onTap: onSelect,
        selected: selected,
        inMutuallyExclusiveGroup: true,
        semanticsLabel: subtitle.isNotEmpty ? '$label, $subtitle' : label,
        onHoverChanged: onHoverChanged,
        insetFocusRing: true,
        focusBorderRadius: BistreRadius.r6,
        stateBuilder: (ctx, hovered, focused, pressed) {
          final isHot = showKeyCue || hovered || focused;
          final bg = selected
              ? (isHot || pressed
                    ? oklchSurfaceState(
                        activeFill,
                        theme,
                        hovered: isHot,
                        pressed: pressed,
                      )
                    : activeFill)
              : (isHot || pressed
                    ? hoverPressTint(theme, pressed: pressed)
                    : null);
          final border = showKeyCue
              ? (theme.reducedEffects ? theme.borderControl : theme.accentBrass)
              : (selected && theme.reducedEffects ? theme.borderControl : null);
          return EaseDecoration(
            snap: pressed,
            decoration: bistreBox(
              color: bg,
              radius: BistreRadius.chip,
              borderColor: border,
            ),
            child: Padding(
              padding: BistreSpacing.xy(10, widget.compact ? 6 : 7),
              child: bistreRow([
                if (leading != null) ...[leading, const SizedBox(width: 8)],
                bistreColumn([
                  buildFuzzyHighlightedLabel(
                    context: ctx,
                    theme: theme,
                    text: label,
                    query: query,
                    isSelected: selected,
                    textDirection: widget.labelDirection,
                    color: selected ? theme.accentBrass : theme.inkPrimary,
                  ),
                  if (subtitle.isNotEmpty)
                    InkText.caption(
                      subtitle,
                      singleLine: true,
                      textDirection: widget.labelDirection,
                    ),
                ], start: true).exp,
                if (badge.isNotEmpty) ...[
                  const SizedBox(width: 8),
                  InkText.caption(
                    badge,
                    color: theme.inkMuted,
                    tabularFigures: true,
                    singleLine: true,
                  ),
                ],
                if (trailing != null) ...[const SizedBox(width: 6), trailing],
                if (selected && trailing == null) ...[
                  const SizedBox(width: 6),
                  BistreUiIcon.check.glyph(14, theme.accentBrass),
                ],
              ], max: true),
            ),
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = context
        .dependOnInheritedWidgetOfExactType<BistreLocalizations>()
        ?.notifier;
    final query = _searchCtrl.text.trim();
    final filtered = _filteredFor(query);
    final safeIdx = filtered.isEmpty
        ? 0
        : _highlightedIndex.clamp(0, filtered.length - 1);
    final fade =
        widget.fadeColor ??
        (widget.frameless ? theme.bgSurface : theme.bgElevated);
    final placeholder = widget.searchPlaceholder.isNotEmpty
        ? widget.searchPlaceholder
        : l10n?.t(L10nKey.settingsSearchPlaceholder) ?? 'Search...';

    final listView = ListView.separated(
      controller: _scrollCtrl,
      shrinkWrap: !widget.fillHeight && filtered.length <= 8,
      padding: EdgeInsetsDirectional.zero,
      itemCount: filtered.length,
      separatorBuilder: (_, _) => widget.showDividers
          ? const FolioDivider()
          : const SizedBox(height: 2),
      itemBuilder: (ctx, i) {
        final item = filtered[i];
        final selected = widget.isSelected(item);
        final highlighted = i == safeIdx;
        void onSelect() => widget.onSelected(item);
        void onHover(bool inside) {
          if (inside && _highlightedIndex != i) {
            setState(() {
              _highlightedIndex = i;
              _keyboardNavigated = false;
            });
          }
        }

        if (widget.itemBuilder case final custom?) {
          return custom(
            ctx,
            item,
            selected,
            highlighted,
            query,
            onSelect,
            onHover,
          );
        }
        return _buildDefaultRow(
          ctx,
          theme,
          item,
          selected,
          highlighted,
          query,
          onSelect,
          onHover,
        );
      },
    );

    final Widget listContent;
    if (filtered.isEmpty) {
      listContent = FolioEmptyState.compact(
        icon: BistreUiIcon.search,
        title:
            widget.emptyTitle ??
            l10n?.t(L10nKey.commonNoMatches) ??
            'No matches',
        announce: true,
        padding: BistreSpacing.xy(10, 10),
      );
    } else {
      final faded = ScrollEdgeFade(
        key: widget.listKey,
        fadeColor: fade,
        child: listView,
      );
      listContent = widget.fillHeight
          ? faded.exp
          : faded.constrain(maxHeight: widget.maxHeight);
    }

    final searchField = widget.showSearch
        ? BistreSearchField(
            controller: _searchCtrl,
            focusNode: _searchFocus,
            placeholder: placeholder,
            inputKey: widget.searchFieldKey,
            visibleCount: filtered.length,
            totalCount: widget.items.length,
            compact: true,
            canvasBase: widget.frameless,
            clearOnEscape: false,
            onChanged: (_) => setState(() {
              _highlightedIndex = 0;
              _keyboardNavigated = true;
            }),
            onClear: () {
              _searchCtrl.clear();
              setState(() => _highlightedIndex = 0);
              _searchFocus.requestFocus();
            },
            onSubmitted: () {
              if (filtered.isNotEmpty) widget.onSelected(filtered[safeIdx]);
            },
          )
        : null;

    Widget buildColumn(bool boundedHeight) => bistreColumn([
      if (searchField != null) ...[
        searchField,
        const SizedBox(height: 6),
        if (widget.showDividers) ...[
          const FolioDivider(),
          const SizedBox(height: 4),
        ],
      ],
      if (!widget.fillHeight && boundedHeight)
        listContent.flexible
      else
        listContent,
    ], max: widget.fillHeight);

    final body = widget.fillHeight
        ? buildColumn(true)
        : LayoutBuilder(builder: (_, c) => buildColumn(c.hasBoundedHeight));

    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, e) => _handleKey(e, filtered, safeIdx),
      child: widget.frameless
          ? Padding(
              padding: const EdgeInsetsDirectional.all(BistreSpacing.s8),
              child: body,
            )
          : bistrePanel(
              theme.bgElevated,
              radius: BistreRadius.card,
              border: theme.reducedEffects
                  ? theme.borderControl
                  : theme.borderHairline,
              padding: const EdgeInsetsDirectional.all(BistreSpacing.s8),
              child: body,
            ),
    );
  }
}
