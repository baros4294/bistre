import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../l10n/bistre_localizations.dart';
import '../l10n/l10n_keys.g.dart';
import 'bistre_icons.dart';
import 'bistre_theme.dart';
import 'ink_primitives.dart';
import 'press_feedback.dart';
import 'smooth_scroll.dart';

/// Scores how well [query] matches [candidate] via case-insensitive ordered subsequence.
///
/// Returns `0` for an empty query, `null` when [candidate] does not match, or a positive
/// score favoring exact prefix, word-boundary hits, consecutive runs, and shorter candidates.
int? fuzzyMatchScore(String query, String candidate) {
  final q = query.trim().toLowerCase();
  if (q.isEmpty) return 0;
  final c = candidate.toLowerCase();
  if (c.isEmpty) return null;

  final tokens = q.split(RegExp(r'\s+')).where((t) => t.isNotEmpty);
  var total = 0;
  for (final token in tokens) {
    final s = _scoreSingleToken(token, c);
    if (s == null) return null;
    total += s;
  }
  return total;
}

int? _scoreSingleToken(String token, String candidate) {
  if (token.isEmpty) return 0;
  if (candidate.length < token.length) return null;

  var score = 1000;
  if (candidate.startsWith(token)) {
    score += 20;
  }
  var ci = 0;
  var prevMatch = -2;
  for (var qi = 0; qi < token.length; qi++) {
    final ch = token.codeUnitAt(qi);
    var found = -1;
    while (ci < candidate.length) {
      if (candidate.codeUnitAt(ci) == ch) {
        found = ci;
        ci++;
        break;
      }
      ci++;
    }
    if (found < 0) return null;
    score += 2;
    if (found == prevMatch + 1) {
      score += 6;
    }
    if (found == 0 || _isBoundaryChar(candidate.codeUnitAt(found - 1))) {
      score += 8;
    }
    prevMatch = found;
  }
  score -= (candidate.length - token.length).clamp(0, 200);
  return score;
}

bool _isBoundaryChar(int codeUnit) =>
    codeUnit == 0x20 || // space
    codeUnit == 0x2D || // -
    codeUnit == 0x5F || // _
    codeUnit == 0x2F || // /
    codeUnit == 0x2E || // .
    codeUnit == 0x3A; // :

/// Filters and ranks [items] by their best fuzzy match across [fields].
///
/// Empty queries return [items] in their original order; score ties preserve original order.
List<T> fuzzyFilter<T>(
  Iterable<T> items,
  String query,
  Iterable<String> Function(T item) fields,
) {
  final trimmed = query.trim();
  if (trimmed.isEmpty) return items.toList(growable: false);

  final scored = <(T item, int score, int index)>[];
  var idx = 0;
  for (final item in items) {
    int? best;
    for (final field in fields(item)) {
      final s = fuzzyMatchScore(trimmed, field);
      if (s != null && (best == null || s > best)) {
        best = s;
      }
    }
    if (best != null) {
      scored.add((item, best, idx));
    }
    idx++;
  }
  scored.sort((a, b) {
    final cmp = b.$2.compareTo(a.$2);
    return cmp != 0 ? cmp : a.$3.compareTo(b.$3);
  });
  return <T>[for (final entry in scored) entry.$1];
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
  int _highlightedIndex = 0;

  @override
  void initState() {
    super.initState();
    if (widget.autofocus && widget.showSearch) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _searchFocus.requestFocus();
      });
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
    final filtered = fuzzyFilter<T>(
      widget.items,
      _searchCtrl.text,
      widget.searchFieldsOf,
    );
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
