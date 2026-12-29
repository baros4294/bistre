import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../controls/bistre_keyboard_listbox.dart';
import '../controls/press_feedback.dart';
import '../motion/scroll_edge_fade.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/bistre_live_status.dart';
import '../primitives/ink_primitives.dart';
import '../primitives/ink_text_style.dart';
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

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final query = _searchCtrl.text.trim();
    final filtered = _filteredFor(query);
    final safeIdx = filtered.isEmpty
        ? 0
        : _highlightedIndex.clamp(0, filtered.length - 1);
    final fade =
        widget.fadeColor ??
        (widget.frameless ? theme.bgSurface : theme.bgElevated);
    final countText = query.isNotEmpty
        ? '${filtered.length} / ${widget.items.length}'
        : '${widget.items.length}';

    final listView = ListView.separated(
      controller: _scrollCtrl,
      shrinkWrap: !widget.fillHeight && filtered.length <= 8,
      padding: EdgeInsetsDirectional.zero,
      itemCount: filtered.length,
      separatorBuilder: (_, _) => const FolioDivider(),
      itemBuilder: (_, index) =>
          _buildItemRow(theme, filtered[index], index == safeIdx),
    );

    final Widget listContent;
    if (filtered.isEmpty) {
      listContent = BistreLiveStatus.text(
        l10n.t(L10nKey.commonNoMatches),
        padding: BistreSpacing.xy(8, 10),
        debounce: BistreLiveStatus.defaultDebounce,
      );
    } else {
      final fadedList = ScrollEdgeFade(
        key: widget.listKey,
        fadeColor: fade,
        child: listView,
      );
      listContent = widget.fillHeight
          ? fadedList.exp
          : fadedList.constrain(maxHeight: widget.maxHeight);
    }

    final searchRow = widget.showSearch
        ? bistreRow(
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
                leading: BistreUiIcon.search.glyph(13, theme.inkMuted),
                trailing: widget.items.isNotEmpty
                    ? Padding(
                        padding: BistreSpacing.only(e: 4),
                        child: Directionality(
                          textDirection: TextDirection.ltr,
                          child: InkText.caption(
                            countText,
                            color: theme.inkMuted,
                            tabularFigures: true,
                            singleLine: true,
                          ),
                        ),
                      )
                    : null,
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
          )
        : null;

    Widget buildColumn(bool boundedHeight) => bistreColumn([
      if (searchRow != null) ...[searchRow, const SizedBox(height: 6)],
      if (!widget.fillHeight && boundedHeight)
        listContent.flexible
      else
        listContent,
    ], max: widget.fillHeight);

    final content = widget.fillHeight
        ? buildColumn(true)
        : LayoutBuilder(
            builder: (_, constraints) =>
                buildColumn(constraints.hasBoundedHeight),
          );

    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) {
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
      },
      child: widget.frameless
          ? Padding(
              padding: const EdgeInsetsDirectional.all(BistreSpacing.s8),
              child: content,
            )
          : bistrePanel(
              theme.bgElevated,
              radius: BistreRadius.card,
              border: theme.borderHairline,
              padding: const EdgeInsetsDirectional.all(BistreSpacing.s8),
              child: content,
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
    final selectedFill = theme.reducedEffects
        ? theme.hoverTint
        : theme.accentWax.withValues(alpha: theme.isDark ? 0.14 : 0.09);
    return AdaptiveTapTarget(
      compact: true,
      child: PressableArea(
        label: subtitle.isNotEmpty ? '$label, $subtitle' : label,
        selected: selected,
        onPressed: () => widget.onSelected(item),
        child: DecoratedBox(
          decoration: bistreBox(
            color: selected
                ? selectedFill
                : (highlighted ? theme.hoverTint : null),
            radius: BistreRadius.chip,
            borderColor: highlighted
                ? theme.accentBrass
                : (selected
                      ? (theme.reducedEffects
                            ? theme.borderControl
                            : theme.borderHairline)
                      : null),
            borderWidth: highlighted ? 2 : 1,
          ),
          child: Padding(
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
        ),
      ),
    );
  }
}

/// Computes WCAG AA (`>= 4.5:1`) / High Contrast AAA (`>= 7.0:1`) highlight
/// foreground and background wash colors for fuzzy and search match spans
/// against [surfaceBg] (defaulting to `theme.bgElevated`).
({Color ink, Color wash}) fuzzyMatchHighlightColors(
  BistreThemeData theme, {
  Color? surfaceBg,
}) {
  final minRatio = theme.reducedEffects ? 7.0 : 4.5;
  final wash = theme.selectionFill;
  final effectiveBg = BistreHsv.blendOver(wash, surfaceBg ?? theme.bgElevated);
  if (BistreAccentOption.contrastRatio(theme.accentBrass, effectiveBg) >=
      minRatio) {
    return (ink: theme.accentBrass, wash: wash);
  }
  final okPrimary =
      BistreAccentOption.contrastRatio(theme.inkPrimary, effectiveBg) >=
      minRatio;
  return (
    ink: theme.inkPrimary,
    wash: okPrimary ? wash : theme.bgSurface.withValues(alpha: 0.35),
  );
}

/// Renders a row label with diacritic-tolerant fuzzy match highlight spans
/// (and underline emphasis under `theme.reducedEffects` / High Contrast).
Widget buildFuzzyHighlightedLabel({
  required BuildContext context,
  required BistreThemeData theme,
  required String text,
  required String query,
  required bool isSelected,
  bool singleLine = true,
  TextDirection? textDirection,
}) {
  final ranges = query.trim().isEmpty
      ? const <({int start, int end})>[]
      : findFuzzyHighlightRanges(text, query);
  final weight = isSelected ? FontWeight.w600 : FontWeight.w400;
  if (ranges.isEmpty) {
    return InkText.compact(
      text,
      color: theme.inkPrimary,
      fontWeight: weight,
      singleLine: singleLine,
      textDirection: textDirection,
    );
  }
  final base = resolveInkTextStyle(
    InkTextRole.bodyCompact,
    theme,
    color: theme.inkPrimary,
    boldText: MediaQuery.maybeBoldTextOf(context) ?? false,
    fontWeight: weight,
  );
  final hl = fuzzyMatchHighlightColors(theme);
  final matchStyle = base.copyWith(
    color: hl.ink,
    fontWeight: FontWeight.w600,
    backgroundColor: hl.wash,
    decoration: theme.reducedEffects ? TextDecoration.underline : null,
    decorationColor: theme.reducedEffects ? hl.ink : null,
    decorationThickness: theme.reducedEffects ? 1.75 : null,
  );
  final spans = <InlineSpan>[];
  var pos = 0;
  for (final r in ranges) {
    if (r.start > pos) {
      spans.add(TextSpan(text: text.substring(pos, r.start), style: base));
    }
    spans.add(
      TextSpan(text: text.substring(r.start, r.end), style: matchStyle),
    );
    pos = r.end;
  }
  if (pos < text.length) {
    spans.add(TextSpan(text: text.substring(pos), style: base));
  }
  return Text.rich(
    TextSpan(style: base, children: spans),
    maxLines: singleLine ? 1 : null,
    overflow: singleLine ? TextOverflow.ellipsis : null,
    textDirection: textDirection,
  );
}
