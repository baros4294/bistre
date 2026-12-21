import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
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
    this.maxHeight = 220,
    this.searchFieldKey,
    this.autofocus = false,
  });

  final List<T> items;
  final String Function(T item) labelOf;
  final String Function(T item)? subtitleOf;
  final Widget Function(T item, bool selected)? leadingOf;
  final Iterable<String> Function(T item) searchFieldsOf;
  final bool Function(T item) isSelected;
  final ValueChanged<T> onSelected;
  final String searchPlaceholder;
  final bool showSearch;
  final double maxHeight;
  final Key? searchFieldKey;
  final bool autofocus;

  @override
  State<VerticalFuzzyPicker<T>> createState() => _VerticalFuzzyPickerState<T>();
}

class _VerticalFuzzyPickerState<T> extends State<VerticalFuzzyPicker<T>> {
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  final ScrollController _scrollCtrl = ScrollController();
  final Map<int, GlobalKey> _itemKeys = <int, GlobalKey>{};
  late FuzzySearchIndex<T> _index;
  int _highlightedIndex = 0;
  bool _searchHasFocus = false;
  bool _keyboardNavigated = false;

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

  bool get _isComposing => isImeComposing(_searchCtrl.value);

  void _moveHighlight(int delta, int count) {
    if (count <= 0 || _isComposing) return;
    final next = (_highlightedIndex + delta).clamp(0, count - 1);
    setState(() {
      _highlightedIndex = next;
      _keyboardNavigated = true;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final ctx = _itemKeys[next]?.currentContext;
      if (ctx != null) {
        Scrollable.ensureVisible(
          ctx,
          duration: BistreMotion.shouldReduceMotion(context)
              ? Duration.zero
              : BistreMotion.leaving,
          alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
        );
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final filtered = _index.search(_searchCtrl.text);
    final safeIdx = filtered.isEmpty
        ? 0
        : _highlightedIndex.clamp(0, filtered.length - 1);

    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) {
        if (event is! KeyDownEvent || _isComposing) {
          return KeyEventResult.ignored;
        }
        if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
          _moveHighlight(1, filtered.length);
          return KeyEventResult.handled;
        }
        if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
          _moveHighlight(-1, filtered.length);
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: theme.bgElevated,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: theme.borderHairline),
        ),
        child: Padding(
          padding: const EdgeInsetsDirectional.all(BistreSpacing.s8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (widget.showSearch) ...[
                Row(
                  children: [
                    Expanded(
                      child: QuillInput(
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
                      ),
                    ),
                    if (_searchCtrl.text.isNotEmpty) ...[
                      const SizedBox(width: 4),
                      BistreIconButton(
                        icon: BistreUiIcon.close,
                        size: 12,
                        dimension: 28,
                        semanticsLabel: l10n.t(L10nKey.settingsClearSearch),
                        onPressed: () => setState(() {
                          _searchCtrl.clear();
                          _highlightedIndex = 0;
                        }),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 6),
              ],
              if (filtered.isEmpty)
                BistreLiveStatus.text(
                  l10n.t(L10nKey.commonNoMatches),
                  padding: const EdgeInsetsDirectional.symmetric(
                    horizontal: 8,
                    vertical: 10,
                  ),
                  debounce: BistreLiveStatus.defaultDebounce,
                )
              else
                ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: widget.maxHeight),
                  child: ScrollEdgeFade.singleChild(
                    controller: _scrollCtrl,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (var index = 0; index < filtered.length; index++)
                          Padding(
                            key: _itemKeys.putIfAbsent(index, GlobalKey.new),
                            padding: EdgeInsetsDirectional.only(
                              top: index == 0 ? 0 : 2,
                            ),
                            child: _buildItemRow(
                              theme,
                              filtered[index],
                              index == safeIdx,
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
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
    return PressableArea(
      label: label,
      selected: selected,
      onPressed: () => widget.onSelected(item),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: selected
              ? theme.accentWax.withValues(alpha: 0.12)
              : highlighted
              ? theme.hoverTint
              : null,
          borderRadius: BorderRadius.circular(7),
          border: highlighted
              ? Border.all(color: theme.accentBrass, width: 2)
              : selected
              ? Border.all(color: theme.accentWax)
              : null,
        ),
        child: Padding(
          padding: const EdgeInsetsDirectional.symmetric(
            horizontal: 10,
            vertical: 7,
          ),
          child: Row(
            children: [
              if (leading != null) ...[leading, const SizedBox(width: 8)],
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    InkText(
                      label,
                      role: selected
                          ? InkTextRole.labelStrong
                          : InkTextRole.bodyCompact,
                      color: selected ? theme.accentWax : theme.inkPrimary,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    if (subtitle.isNotEmpty)
                      InkText(
                        subtitle,
                        role: InkTextRole.captionMeta,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                  ],
                ),
              ),
              if (selected) ...[
                const SizedBox(width: 6),
                BistreIcon(
                  BistreUiIcon.check,
                  size: 13,
                  color: theme.accentWax,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
