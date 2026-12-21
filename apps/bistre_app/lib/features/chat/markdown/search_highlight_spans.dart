import 'package:flutter/widgets.dart';

import '../../../design/theme/bistre_theme.dart';

/// Per-message inline find highlight state passed into `MarkdownFolioView`.
///
/// Non-matching messages receive `null`, preserving `MarkdownFolioView`'s static body
/// cache across search queries and Next/Previous stepping.
@immutable
class SearchHighlightSpec {
  const SearchHighlightSpec({required this.query, this.focusedOccurrenceIndex});

  final String query;
  final int? focusedOccurrenceIndex;

  @override
  bool operator ==(Object other) =>
      other is SearchHighlightSpec &&
      other.query == query &&
      other.focusedOccurrenceIndex == focusedOccurrenceIndex;

  @override
  int get hashCode => Object.hash(query, focusedOccurrenceIndex);
}

/// Mutable document-order occurrence counter created once per `MarkdownFolioView` build
/// when a message has an active [SearchHighlightSpec].
final class SearchHighlightCursor {
  SearchHighlightCursor(this.spec);

  final SearchHighlightSpec spec;
  int _offset = 0;

  int claim(int matchCount) {
    final start = _offset;
    _offset += matchCount;
    return start;
  }
}

typedef SearchMatchRange = ({int start, int end});

/// Finds non-overlapping case-insensitive match ranges of [query] in [text].
List<SearchMatchRange> findSearchMatchRanges(String text, String query) {
  final trimmed = query.trim();
  if (trimmed.isEmpty || text.isEmpty) return const [];
  final lowerText = text.toLowerCase();
  final lowerQuery = trimmed.toLowerCase();
  final exact = <SearchMatchRange>[];
  for (var start = 0; start <= lowerText.length - lowerQuery.length;) {
    final idx = lowerText.indexOf(lowerQuery, start);
    if (idx < 0) break;
    exact.add((start: idx, end: idx + lowerQuery.length));
    start = idx + lowerQuery.length;
  }
  if (exact.isNotEmpty) return exact;

  final terms = lowerQuery
      .split(RegExp(r'\s+'))
      .where((t) => t.isNotEmpty)
      .toSet();
  if (terms.length <= 1) return const [];

  final ranges = <SearchMatchRange>[];
  for (var cursor = 0; cursor < lowerText.length;) {
    var bestStart = -1;
    var bestLen = 0;
    for (final term in terms) {
      final idx = lowerText.indexOf(term, cursor);
      if (idx >= 0 &&
          (bestStart < 0 ||
              idx < bestStart ||
              (idx == bestStart && term.length > bestLen))) {
        bestStart = idx;
        bestLen = term.length;
      }
    }
    if (bestStart < 0) break;
    ranges.add((start: bestStart, end: bestStart + bestLen));
    cursor = bestStart + bestLen;
  }
  return ranges;
}

int countSearchMatches(String text, String query) =>
    findSearchMatchRanges(text, query).length;

/// Splits [text] into plain and highlighted [InlineSpan]s using theme accent tokens.
({List<InlineSpan> spans, int matchCount}) splitHighlightedTextSpans(
  String text,
  TextStyle baseStyle,
  BistreThemeData theme,
  SearchHighlightSpec highlight, {
  int startOccurrence = 0,
  List<SearchMatchRange>? precomputedRanges,
}) {
  final ranges =
      precomputedRanges ?? findSearchMatchRanges(text, highlight.query);
  if (ranges.isEmpty) {
    return (spans: [TextSpan(text: text, style: baseStyle)], matchCount: 0);
  }
  final regularStyle = baseStyle.copyWith(
    backgroundColor: theme.accentBrass.withValues(
      alpha: theme.isDark ? 0.30 : 0.24,
    ),
    color: theme.inkPrimary,
  );
  final focusedStyle = baseStyle.copyWith(
    backgroundColor: theme.accentWax,
    color: theme.onAccentWax,
    fontWeight: FontWeight.w600,
  );
  final spans = <InlineSpan>[];
  var pos = 0;
  for (var i = 0; i < ranges.length; i++) {
    final r = ranges[i];
    if (r.start > pos) {
      spans.add(TextSpan(text: text.substring(pos, r.start), style: baseStyle));
    }
    spans.add(
      TextSpan(
        text: text.substring(r.start, r.end),
        style: highlight.focusedOccurrenceIndex == startOccurrence + i
            ? focusedStyle
            : regularStyle,
      ),
    );
    pos = r.end;
  }
  if (pos < text.length) {
    spans.add(TextSpan(text: text.substring(pos), style: baseStyle));
  }
  return (spans: spans, matchCount: ranges.length);
}

/// Inherited scope carrying the active [SearchHighlightCursor] for a single message.
class SearchHighlightScope extends InheritedWidget {
  const SearchHighlightScope({
    super.key,
    required this.cursor,
    required super.child,
  });

  final SearchHighlightCursor cursor;

  static SearchHighlightCursor? maybeOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<SearchHighlightScope>()
      ?.cursor;

  static Widget maybeWrap({
    required SearchHighlightSpec? spec,
    required Widget child,
  }) => spec == null
      ? child
      : SearchHighlightScope(cursor: SearchHighlightCursor(spec), child: child);

  @override
  bool updateShouldNotify(SearchHighlightScope oldWidget) =>
      cursor.spec != oldWidget.cursor.spec;
}

List<InlineSpan>? _highlightedSpans(
  String text,
  TextStyle style,
  BistreThemeData theme,
  SearchHighlightCursor? cursor,
) {
  if (cursor == null || text.isEmpty) return null;
  final ranges = findSearchMatchRanges(text, cursor.spec.query);
  if (ranges.isEmpty) return null;
  return splitHighlightedTextSpans(
    text,
    style,
    theme,
    cursor.spec,
    startOccurrence: cursor.claim(ranges.length),
    precomputedRanges: ranges,
  ).spans;
}

/// Appends [text] to [spans], applying inline find highlights when [cursor] is active.
void appendHighlightedTextSpans(
  List<InlineSpan> spans,
  String text,
  TextStyle style,
  BistreThemeData theme,
  SearchHighlightCursor? cursor,
) {
  final highlighted = _highlightedSpans(text, style, theme, cursor);
  if (highlighted != null) {
    spans.addAll(highlighted);
  } else {
    spans.add(TextSpan(text: text, style: style));
  }
}

TextStyle inlineCodeTextStyle(BistreThemeData theme, TextStyle currentStyle) =>
    BistreTypography.codeBlock(
      theme.accentBrass,
      config: theme.typography,
    ).copyWith(
      backgroundColor: theme.bgSurface.withValues(
        alpha: theme.isDark ? 0.65 : 0.90,
      ),
      fontSize: (theme.typography.baseFontSizePx - 1.5).clamp(11.0, 22.0),
      fontStyle: FontStyle.normal,
      fontWeight: currentStyle.fontWeight,
      decoration: currentStyle.decoration,
      decorationColor: currentStyle.decorationColor,
    );

TextSpan? buildHighlightedSingleSpan(
  String text,
  TextStyle style,
  BistreThemeData theme,
  SearchHighlightCursor? cursor,
) {
  final children = _highlightedSpans(text, style, theme, cursor);
  return children == null ? null : TextSpan(style: style, children: children);
}

class HighlightedPlainText extends StatelessWidget {
  const HighlightedPlainText({super.key, required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final style = BistreTypography.bodyProse(
      theme.inkPrimary,
      config: theme.typography,
    );
    final spec = SearchHighlightScope.maybeOf(context)?.spec;
    return spec == null
        ? Text(text, style: style)
        : Text.rich(
            TextSpan(
              children: splitHighlightedTextSpans(
                text,
                style,
                theme,
                spec,
              ).spans,
            ),
          );
  }
}
