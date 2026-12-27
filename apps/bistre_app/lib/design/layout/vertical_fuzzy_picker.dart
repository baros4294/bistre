import 'package:flutter/widgets.dart';

import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../controls/bistre_keyboard_listbox.dart';
import '../controls/press_feedback.dart';
import '../motion/scroll_edge_fade.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/bistre_live_status.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_theme.dart';
import 'fuzzy_search.dart';

/// Reusable vertical fuzzy-searchable list picker with Up/Down/Enter keyboard navigation.
class VerticalFuzzyPicker<T> extends StatefulWidget {
  const VerticalFuzzyPicker({
    super.key,
    required this.items,
    required this.labelOf,
    required this.searchFieldsOf,
    required this.isSelected,
    required this.onSelected,
    this.searchPlaceholder = '',
    this.showSearch = true,
    this.subtitleOf,
    this.leadingOf,
    this.trailingOf,
    this.labelDirection,
    this.maxHeight = 220,
    this.frameless = false,
    this.fillHeight = false,
    this.fadeColor,
    this.searchFieldKey,
    this.listKey,
    this.autofocus = false,
  });

  final List<T> items;
  final String Function(T item) labelOf;
  final String Function(T item)? subtitleOf;
  final Widget Function(T item, bool selected)? leadingOf;
  final Widget? Function(T item, bool selected)? trailingOf;
  final Iterable<String> Function(T item) searchFieldsOf;
  final bool Function(T item) isSelected;
  final ValueChanged<T> onSelected;
  final String searchPlaceholder;
  final bool showSearch, autofocus, frameless, fillHeight;
  final double maxHeight;
  final TextDirection? labelDirection;
  final Color? fadeColor;
  final Key? searchFieldKey, listKey;

  @override
  State<VerticalFuzzyPicker<T>> createState() => _VerticalFuzzyPickerState<T>();
}

class _VerticalFuzzyPickerState<T> extends State<VerticalFuzzyPicker<T>> {
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  final ScrollController _scrollCtrl = ScrollController();
  final Map<int, GlobalKey> _itemKeys = {};
  late FuzzySearchIndex<T> _index;
  int _highlightedIndex = 0;
  bool _searchHasFocus = false, _keyboardNavigated = false;

  FuzzySearchIndex<T> _buildIndex() => FuzzySearchIndex<T>(
    widget.items,
    fieldsOf: (item) => widget.searchFieldsOf(item).toList(growable: false),
  );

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
    _searchFocus.addListener(_onSearchFocusChanged);
    if (widget.autofocus && widget.showSearch) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _searchFocus.requestFocus();
      });
    }
  }

  @override
  void didUpdateWidget(covariant VerticalFuzzyPicker<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.items, widget.items)) {
      _index = _buildIndex();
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

  void _moveHighlight(int next) {
    setState(() {
      _highlightedIndex = next;
      _keyboardNavigated = true;
    });
    BistreListboxScroll.revealKeyedItem(context, _itemKeys[next]);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final filtered = _index.search(_searchCtrl.text);
    final safeIdx = filtered.isEmpty
        ? 0
        : _highlightedIndex.clamp(0, filtered.length - 1);
    final fade =
        widget.fadeColor ??
        (widget.frameless ? theme.bgSurface : theme.bgElevated);

    final listContent = filtered.isEmpty
        ? BistreLiveStatus.text(
            l10n.t(L10nKey.commonNoMatches),
            padding: BistreSpacing.xy(8, 10),
            debounce: BistreLiveStatus.defaultDebounce,
          )
        : widget.fillHeight
        ? ScrollEdgeFade(
            key: widget.listKey,
            fadeColor: fade,
            child: ListView.builder(
              controller: _scrollCtrl,
              padding: EdgeInsets.zero,
              itemCount: filtered.length,
              itemBuilder: (_, index) => Padding(
                key: _itemKeys.putIfAbsent(index, GlobalKey.new),
                padding: BistreSpacing.only(t: index == 0 ? 0 : 2),
                child: _buildItemRow(theme, filtered[index], index == safeIdx),
              ),
            ),
          ).exp
        : ScrollEdgeFade.singleChild(
            key: widget.listKey,
            controller: _scrollCtrl,
            fadeColor: fade,
            child: bistreColumn([
              for (var index = 0; index < filtered.length; index++)
                Padding(
                  key: _itemKeys.putIfAbsent(index, GlobalKey.new),
                  padding: BistreSpacing.only(t: index == 0 ? 0 : 2),
                  child: _buildItemRow(
                    theme,
                    filtered[index],
                    index == safeIdx,
                  ),
                ),
            ]),
          ).constrain(maxHeight: widget.maxHeight);

    final column = bistreColumn([
      if (widget.showSearch) ...[
        bistreRow(
          [
            QuillInput(
              key: widget.searchFieldKey,
              controller: _searchCtrl,
              focusNode: _searchFocus,
              placeholder: widget.searchPlaceholder,
              semanticsLabel: widget.searchPlaceholder.isNotEmpty
                  ? widget.searchPlaceholder
                  : l10n.t(L10nKey.settingsSearchPlaceholder),
              maxLines: 1,
              compact: true,
              submitOnEnter: false,
              onChanged: (_) => setState(() => _highlightedIndex = 0),
              onSubmitted: () {
                if (filtered.isNotEmpty) {
                  widget.onSelected(filtered[safeIdx]);
                }
              },
            ).exp,
            if (_searchCtrl.text.isNotEmpty)
              bistreCloseButton(
                l10n.t(L10nKey.settingsClearSearch),
                () => setState(() {
                  _searchCtrl.clear();
                  _highlightedIndex = 0;
                }),
                size: 12,
              ),
          ],
          spacing: 4,
          max: true,
        ),
        const SizedBox(height: 6),
      ],
      listContent,
    ], max: widget.fillHeight);

    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) {
        final next = BistreListboxStep.nextIndex(
          event,
          currentIndex: _highlightedIndex,
          itemCount: filtered.length,
          composingValue: _searchCtrl.value,
        );
        if (next == null) return KeyEventResult.ignored;
        _moveHighlight(next);
        return KeyEventResult.handled;
      },
      child: widget.frameless
          ? Padding(
              padding: const EdgeInsetsDirectional.all(BistreSpacing.s8),
              child: column,
            )
          : bistrePanel(
              theme.bgElevated,
              radius: BistreRadius.card,
              border: theme.borderHairline,
              padding: const EdgeInsetsDirectional.all(BistreSpacing.s8),
              child: column,
            ),
    );
  }

  Widget _buildItemRow(BistreThemeData theme, T item, bool isActive) {
    final selected = widget.isSelected(item);
    final highlighted =
        isActive &&
        (_searchHasFocus ||
            _keyboardNavigated ||
            _searchCtrl.text.trim().isNotEmpty);
    final label = widget.labelOf(item);
    final subtitle = widget.subtitleOf?.call(item) ?? '';
    final leading = widget.leadingOf?.call(item, selected);
    final trailing = widget.trailingOf?.call(item, selected);
    return PressableArea(
      label: subtitle.isNotEmpty ? '$label, $subtitle' : label,
      selected: selected,
      onPressed: () => widget.onSelected(item),
      child: bistrePanel(
        selected
            ? theme.accentWax.withValues(alpha: 0.12)
            : highlighted
            ? theme.hoverTint
            : null,
        radius: BistreRadius.chip,
        border: highlighted
            ? theme.accentBrass
            : selected
            ? theme.accentWax
            : null,
        borderWidth: highlighted ? 2 : 1,
        padding: BistreSpacing.xy(10, 7),
        child: bistreRow([
          if (leading != null) ...[leading, const SizedBox(width: 8)],
          bistreColumn([
            InkText(
              label,
              role: selected
                  ? InkTextRole.labelStrong
                  : InkTextRole.bodyCompact,
              color: selected ? theme.accentWax : theme.inkPrimary,
              singleLine: true,
              textDirection: widget.labelDirection,
            ),
            if (subtitle.isNotEmpty)
              InkText.caption(
                subtitle,
                singleLine: true,
                textDirection: widget.labelDirection,
              ),
          ], start: true).exp,
          if (trailing != null) ...[const SizedBox(width: 6), trailing],
          if (selected && trailing == null) ...[
            const SizedBox(width: 6),
            BistreUiIcon.check.glyph(13, theme.accentWax),
          ],
        ], max: true),
      ),
    );
  }
}
