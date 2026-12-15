import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../controls/press_feedback.dart';
import '../motion/smooth_scroll.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_theme.dart';
import 'fuzzy_search_scoring.dart';

export 'fuzzy_search_scoring.dart'
    show
        IndexedFuzzyItem,
        getArabicStems,
        isDamerauLevenshtein1,
        normalizeFuzzyText;

/// Pre-indexed catalog with optional 1st-char + 2-gram prefilter (>1000 items)
/// delivering <2 ms interactive latency on mobile across EN/VI/AR, typos, and acronyms.
final class FuzzySearchIndex<T> {
  FuzzySearchIndex(
    List<T> items, {
    required List<String> Function(T item) fieldsOf,
    this.prefilterThreshold = 1000,
  }) : _items = <IndexedFuzzyItem<T>>[
         for (var i = 0; i < items.length; i++)
           IndexedFuzzyItem<T>(
             value: items[i],
             idx: i,
             rawFields: fieldsOf(items[i]),
           ),
       ] {
    if (_items.length > prefilterThreshold) {
      _buildPrefilterPostings();
    }
  }

  final int prefilterThreshold;
  final List<IndexedFuzzyItem<T>> _items;
  final Map<int, List<int>> _firstCharPostings = <int, List<int>>{};
  final Map<String, List<int>> _bigramPostings = <String, List<int>>{};

  void _buildPrefilterPostings() {
    for (var i = 0; i < _items.length; i++) {
      final it = _items[i];
      final seenChars = <int>{};
      final seenBigrams = <String>{};

      void indexWord(String s) {
        if (s.isEmpty) return;
        seenChars.add(s.codeUnitAt(0));
        for (var k = 0; k + 1 < s.length; k++) {
          seenBigrams.add(s.substring(k, k + 2));
        }
      }

      indexWord(it.primaryNorm);
      indexWord(it.primaryCompact);
      indexWord(it.filenameNorm);
      indexWord(it.stemNorm);
      indexWord(it.stemInitials);
      indexWord(it.meaningfulInitials);
      indexWord(it.primaryInitials);
      for (final ar in it.primaryArStems) {
        indexWord(ar);
      }
      for (final subs in it.fieldsSubtokensNorm) {
        for (final w in subs) {
          indexWord(w);
        }
      }
      for (var fi = 1; fi < it.fieldsNorm.length; fi++) {
        indexWord(it.fieldsNorm[fi]);
      }

      for (final cu in seenChars) {
        (_firstCharPostings[cu] ??= <int>[]).add(i);
      }
      for (final bg in seenBigrams) {
        (_bigramPostings[bg] ??= <int>[]).add(i);
      }
    }
  }

  Iterable<IndexedFuzzyItem<T>> _candidatesFor(List<String> subNorm) {
    if (_items.length <= prefilterThreshold) return _items;
    Set<int>? intersection;
    final unionFallback = <int>{};

    for (final tok in subNorm) {
      if (tok.isEmpty) continue;
      final tokHits = <int>{};
      void collectToken(String t) {
        if (t.isEmpty) return;
        final p0 = _firstCharPostings[t.codeUnitAt(0)];
        if (p0 != null) tokHits.addAll(p0);
        if (t.length >= 4) {
          final p1 = _firstCharPostings[t.codeUnitAt(1)];
          if (p1 != null) tokHits.addAll(p1);
        }
        for (var k = 0; k + 1 < t.length; k++) {
          final pb = _bigramPostings[t.substring(k, k + 2)];
          if (pb != null) tokHits.addAll(pb);
        }
      }

      collectToken(tok);
      for (final stem in getArabicStems(tok)) {
        collectToken(stem);
      }
      unionFallback.addAll(tokHits);
      intersection = intersection == null
          ? tokHits
          : intersection.intersection(tokHits);
    }

    final selected = (intersection != null && intersection.length >= 32)
        ? intersection
        : unionFallback;
    return [for (final i in selected) _items[i]];
  }

  /// Returns up to [limit] ranked items matching [rawQuery].
  List<T> search(String rawQuery, {int? limit}) {
    final trimmed = rawQuery.trim();
    if (trimmed.isEmpty) {
      final slice = limit == null ? _items : _items.take(limit);
      return [for (final it in slice) it.value];
    }
    final qRaw = trimmed.toLowerCase();
    final qNorm = normalizeFuzzyText(trimmed);
    if (qNorm.isEmpty) return const <Never>[];

    final extractedRaw = extractFuzzySubtokens(trimmed);
    var subRaw = <String>[];
    var subNorm = <String>[];
    for (final w in extractedRaw) {
      final wn = normalizeFuzzyText(w);
      if (wn.isNotEmpty) {
        subRaw.add(w.toLowerCase());
        subNorm.add(wn);
      }
    }
    if (subNorm.isEmpty) {
      subRaw = [
        for (final w in qRaw.split(RegExp(r'\s+')))
          if (w.isNotEmpty) w,
      ];
      subNorm = [
        for (final w in qNorm.split(RegExp(r'\s+')))
          if (w.isNotEmpty) w,
      ];
      if (subNorm.isEmpty) return const <Never>[];
    }

    final isSingle = subNorm.length == 1;
    final isShort = qRaw.length <= 3 && isSingle;
    final pool = _candidatesFor(subNorm);
    final scored = <(int, int, int, int, T)>[];

    if (isSingle) {
      final tRaw = subRaw.isNotEmpty ? subRaw.first : qRaw;
      final tNorm = subNorm.isNotEmpty ? subNorm.first : qNorm;
      for (final item in pool) {
        final s = scoreSingleFuzzyToken(tRaw, tNorm, item, isShort);
        if (s != null) {
          scored.add((
            -s,
            item.stemRaw.length,
            item.primaryRaw.length,
            item.idx,
            item.value,
          ));
        }
      }
    } else {
      for (final item in pool) {
        final s = scoreMultiFuzzyTokens(qRaw, qNorm, subRaw, subNorm, item);
        if (s != null) {
          scored.add((
            -s,
            item.stemRaw.length,
            item.primaryRaw.length,
            item.idx,
            item.value,
          ));
        }
      }
    }

    scored.sort((a, b) {
      final c0 = a.$1.compareTo(b.$1);
      if (c0 != 0) return c0;
      final c1 = a.$2.compareTo(b.$2);
      if (c1 != 0) return c1;
      final c2 = a.$3.compareTo(b.$3);
      if (c2 != 0) return c2;
      return a.$4.compareTo(b.$4);
    });
    final out = limit == null ? scored : scored.take(limit);
    return [for (final r in out) r.$5];
  }
}

/// Scores how well [query] matches [candidate] via the multilingual fuzzy ranker.
///
/// Returns `0` for an empty query, `null` when [candidate] does not match, or a positive score.
int? fuzzyMatchScore(String query, String candidate) {
  final trimmed = query.trim();
  if (trimmed.isEmpty) return 0;
  if (candidate.trim().isEmpty) return null;
  final qRaw = trimmed.toLowerCase();
  final qNorm = normalizeFuzzyText(trimmed);
  if (qNorm.isEmpty) return null;
  final extracted = extractFuzzySubtokens(trimmed);
  final subRaw = <String>[];
  final subNorm = <String>[];
  for (final w in extracted) {
    final wn = normalizeFuzzyText(w);
    if (wn.isNotEmpty) {
      subRaw.add(w.toLowerCase());
      subNorm.add(wn);
    }
  }
  if (subNorm.isEmpty) return null;
  final item = IndexedFuzzyItem<String>(
    value: candidate,
    idx: 0,
    rawFields: <String>[candidate],
  );
  if (subNorm.length == 1) {
    return scoreSingleFuzzyToken(
      subRaw.first,
      subNorm.first,
      item,
      qRaw.length <= 3,
    );
  }
  return scoreMultiFuzzyTokens(qRaw, qNorm, subRaw, subNorm, item);
}

/// Filters and ranks [items] across [fields] using [FuzzySearchIndex].
///
/// Empty queries return [items] in their original order; score ties preserve original order.
List<T> fuzzyFilter<T>(
  Iterable<T> items,
  String query,
  Iterable<String> Function(T item) fields,
) {
  final list = items is List<T> ? items : items.toList(growable: false);
  final trimmed = query.trim();
  if (trimmed.isEmpty) return list;
  final index = FuzzySearchIndex<T>(
    list,
    fieldsOf: (item) => fields(item).toList(growable: false),
  );
  return index.search(trimmed);
}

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
  late FuzzySearchIndex<T> _index;
  int _highlightedIndex = 0;

  FuzzySearchIndex<T> _buildIndex() => FuzzySearchIndex<T>(
    widget.items,
    fieldsOf: (item) => widget.searchFieldsOf(item).toList(growable: false),
  );

  @override
  void initState() {
    super.initState();
    _index = _buildIndex();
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
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _moveHighlight(int delta, int count) {
    if (count <= 0) return;
    setState(() {
      _highlightedIndex = (_highlightedIndex + delta).clamp(0, count - 1);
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

    return FocusableActionDetector(
      shortcuts: const <ShortcutActivator, Intent>{
        SingleActivator(LogicalKeyboardKey.arrowDown): _PickerNavIntent(1),
        SingleActivator(LogicalKeyboardKey.arrowUp): _PickerNavIntent(-1),
      },
      actions: <Type, Action<Intent>>{
        _PickerNavIntent: CallbackAction<_PickerNavIntent>(
          onInvoke: (intent) {
            _moveHighlight(intent.delta, filtered.length);
            return null;
          },
        ),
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
                Padding(
                  padding: const EdgeInsetsDirectional.symmetric(
                    horizontal: 8,
                    vertical: 10,
                  ),
                  child: InkText(
                    l10n.t(L10nKey.commonNoMatches),
                    role: InkTextRole.captionMeta,
                    color: theme.inkMuted,
                  ),
                )
              else
                ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: widget.maxHeight),
                  child: SmoothScrollable(
                    builder: (_, scroll) => ListView.separated(
                      controller: scroll,
                      shrinkWrap: true,
                      itemCount: filtered.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 2),
                      itemBuilder: (_, index) {
                        final item = filtered[index];
                        final selected = widget.isSelected(item);
                        final highlighted =
                            _searchCtrl.text.trim().isNotEmpty &&
                            index == safeIdx;
                        final label = widget.labelOf(item);
                        final subtitle = widget.subtitleOf?.call(item) ?? '';
                        final leading = widget.leadingOf?.call(item, selected);
                        return PressableArea(
                          label: label,
                          onPressed: () => widget.onSelected(item),
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              color: selected
                                  ? theme.accentWax.withValues(alpha: 0.12)
                                  : highlighted
                                  ? theme.hoverTint
                                  : null,
                              borderRadius: BorderRadius.circular(7),
                              border: selected
                                  ? Border.all(
                                      color: theme.accentWax.withValues(
                                        alpha: 0.35,
                                      ),
                                    )
                                  : null,
                            ),
                            child: Padding(
                              padding: const EdgeInsetsDirectional.symmetric(
                                horizontal: 10,
                                vertical: 7,
                              ),
                              child: Row(
                                children: [
                                  if (leading != null) ...[
                                    leading,
                                    const SizedBox(width: 8),
                                  ],
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        InkText(
                                          label,
                                          role: selected
                                              ? InkTextRole.labelStrong
                                              : InkTextRole.bodyCompact,
                                          color: selected
                                              ? theme.accentWax
                                              : theme.inkPrimary,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                        if (subtitle.isNotEmpty)
                                          InkText(
                                            subtitle,
                                            role: InkTextRole.captionMeta,
                                            color: theme.inkMuted,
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
                      },
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PickerNavIntent extends Intent {
  const _PickerNavIntent(this.delta);
  final int delta;
}
