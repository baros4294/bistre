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

  /// 0-based occurrence index inside this message that currently has active focus, or
  /// `null` when another message holds the active match.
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

  /// Claims [matchCount] occurrences for the current inline block and returns its starting
  /// 0-based occurrence index within the message.
  int claim(int matchCount) {
    final start = _offset;
    _offset += matchCount;
    return start;
  }
}

/// Character range (`[start, end)`) of a case-insensitive match inside a text string.
typedef SearchMatchRange = ({int start, int end});

/// Finds non-overlapping case-insensitive match ranges of [query] in [text].
///
/// Matches the exact trimmed query first; when a multi-word query has no contiguous match
/// (e.g. an FTS5 hit whose words appear separately), falls back to matching each whitespace
/// term in document order.
List<SearchMatchRange> findSearchMatchRanges(String text, String query) {
  final trimmed = query.trim();
  if (trimmed.isEmpty || text.isEmpty) return const <SearchMatchRange>[];
  final lowerText = text.toLowerCase();
  final lowerQuery = trimmed.toLowerCase();
  final exact = _findTermRanges(lowerText, lowerQuery);
  if (exact.isNotEmpty) return exact;

  final terms = lowerQuery
      .split(RegExp(r'\s+'))
      .where((t) => t.isNotEmpty)
      .toSet()
      .toList(growable: false);
  if (terms.length <= 1) return const <SearchMatchRange>[];

  final ranges = <SearchMatchRange>[];
  var cursor = 0;
  while (cursor < lowerText.length) {
    var bestStart = -1;
    var bestLen = 0;
    for (final term in terms) {
      final idx = lowerText.indexOf(term, cursor);
      if (idx < 0) continue;
      if (bestStart < 0 ||
          idx < bestStart ||
          (idx == bestStart && term.length > bestLen)) {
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

List<SearchMatchRange> _findTermRanges(String lowerText, String lowerNeedle) {
  if (lowerNeedle.isEmpty) return const <SearchMatchRange>[];
  final ranges = <SearchMatchRange>[];
  var start = 0;
  while (start <= lowerText.length - lowerNeedle.length) {
    final idx = lowerText.indexOf(lowerNeedle, start);
    if (idx < 0) break;
    ranges.add((start: idx, end: idx + lowerNeedle.length));
    start = idx + lowerNeedle.length;
  }
  return ranges;
}

/// Counts non-overlapping case-insensitive matches of [query] in [text].
int countSearchMatches(String text, String query) =>
    findSearchMatchRanges(text, query).length;

/// Splits [text] into plain and highlighted [InlineSpan]s using theme accent tokens.
///
/// The occurrence matching `highlight.focusedOccurrenceIndex` receives the stronger
/// `accentWax` / `onAccentWax` highlight; all other matches receive a translucent
/// `accentBrass` highlight.
({List<InlineSpan> spans, int matchCount}) splitHighlightedTextSpans(
  String text,
  TextStyle baseStyle,
  BistreThemeData theme,
  SearchHighlightSpec highlight, {
  int startOccurrence = 0,
}) {
  final ranges = findSearchMatchRanges(text, highlight.query);
  if (ranges.isEmpty) {
    return (
      spans: <InlineSpan>[TextSpan(text: text, style: baseStyle)],
      matchCount: 0,
    );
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
    final range = ranges[i];
    if (range.start > pos) {
      spans.add(
        TextSpan(text: text.substring(pos, range.start), style: baseStyle),
      );
    }
    final isFocused = highlight.focusedOccurrenceIndex == startOccurrence + i;
    spans.add(
      TextSpan(
        text: text.substring(range.start, range.end),
        style: isFocused ? focusedStyle : regularStyle,
      ),
    );
    pos = range.end;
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

/// Appends [text] to [spans], applying inline find highlights when [cursor] is active.
void appendHighlightedTextSpans(
  List<InlineSpan> spans,
  String text,
  TextStyle style,
  BistreThemeData theme,
  SearchHighlightCursor? cursor,
) {
  if (cursor == null || text.isEmpty) {
    spans.add(TextSpan(text: text, style: style));
    return;
  }
  final matches = countSearchMatches(text, cursor.spec.query);
  if (matches == 0) {
    spans.add(TextSpan(text: text, style: style));
    return;
  }
  final startOcc = cursor.claim(matches);
  spans.addAll(
    splitHighlightedTextSpans(
      text,
      style,
      theme,
      cursor.spec,
      startOccurrence: startOcc,
    ).spans,
  );
}

/// Builds the styled inline code `TextStyle` for `MdCodeSpan`.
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

/// Builds a highlighted [TextSpan] for a single plain-text node, or `null` if no match.
TextSpan? buildHighlightedSingleSpan(
  String text,
  TextStyle style,
  BistreThemeData theme,
  SearchHighlightCursor? cursor,
) {
  if (cursor == null || countSearchMatches(text, cursor.spec.query) == 0) {
    return null;
  }
  final spans = <InlineSpan>[];
  appendHighlightedTextSpans(spans, text, style, theme, cursor);
  return TextSpan(style: style, children: spans);
}

/// Renders plain user message text with optional inline find highlighting.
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
    if (spec == null) return Text(text, style: style);
    return Text.rich(
      TextSpan(
        children: splitHighlightedTextSpans(text, style, theme, spec).spans,
      ),
    );
  }
}
