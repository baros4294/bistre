import 'package:flutter/widgets.dart';

import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart' show bidiIsolateLtr;
import 'content_direction.dart';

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

final RegExp _kSearchWhitespace = RegExp(r'\s+');

typedef CompiledSearchQuery = ({List<String> exact, List<String> fallback});

typedef _FoldedSearchText = ({
  String folded,
  List<int>? origStarts,
  List<int>? origEnds,
});

bool _isAscii(String text) {
  for (var i = 0; i < text.length; i++) {
    if (text.codeUnitAt(i) >= 0x80) return false;
  }
  return true;
}

bool _isHighSurrogate(int cu) => cu >= 0xD800 && cu <= 0xDBFF;
bool _isLowSurrogate(int cu) => cu >= 0xDC00 && cu <= 0xDFFF;

bool _isCombiningMark(int cu) =>
    (cu >= 0x0300 && cu <= 0x036F) ||
    (cu >= 0x1AB0 && cu <= 0x1AFF) ||
    (cu >= 0x1DC0 && cu <= 0x1DFF) ||
    (cu >= 0x20D0 && cu <= 0x20FF) ||
    (cu >= 0xFE20 && cu <= 0xFE2F);

String _foldCodePoint(int cp) => switch (cp) {
  0x00DF || 0x1E9E => 'ss',
  0x03C2 => '\u03C3',
  _ => String.fromCharCode(cp).toLowerCase(),
};

String _foldSearchString(String input) {
  if (_isAscii(input)) return input.toLowerCase();
  final buf = StringBuffer();
  for (var i = 0; i < input.length;) {
    final cu = input.codeUnitAt(i);
    if (_isHighSurrogate(cu) &&
        i + 1 < input.length &&
        _isLowSurrogate(input.codeUnitAt(i + 1))) {
      final cp =
          0x10000 + ((cu - 0xD800) << 10) + (input.codeUnitAt(i + 1) - 0xDC00);
      buf.write(_foldCodePoint(cp));
      i += 2;
    } else {
      buf.write(_foldCodePoint(cu));
      i += 1;
    }
  }
  return buf.toString();
}

_FoldedSearchText _foldWithOffsetMap(String text) {
  if (_isAscii(text)) {
    return (folded: text.toLowerCase(), origStarts: null, origEnds: null);
  }
  final buf = StringBuffer();
  final starts = <int>[];
  final ends = <int>[];
  for (var i = 0; i < text.length;) {
    final cu = text.codeUnitAt(i);
    final isPair =
        _isHighSurrogate(cu) &&
        i + 1 < text.length &&
        _isLowSurrogate(text.codeUnitAt(i + 1));
    final nextI = isPair ? i + 2 : i + 1;
    final cp = isPair
        ? 0x10000 + ((cu - 0xD800) << 10) + (text.codeUnitAt(i + 1) - 0xDC00)
        : cu;
    final piece = _foldCodePoint(cp);
    buf.write(piece);
    for (var j = 0; j < piece.length; j++) {
      starts.add(i);
      ends.add(nextI);
    }
    i = nextI;
  }
  return (folded: buf.toString(), origStarts: starts, origEnds: ends);
}

SearchMatchRange _mapFoldedRange(
  String text,
  _FoldedSearchText folded,
  int fStart,
  int fEnd,
  int minStart,
) {
  final starts = folded.origStarts;
  final ends = folded.origEnds;
  if (starts == null || ends == null) return (start: fStart, end: fEnd);
  var oStart = starts[fStart];
  var oEnd = ends[fEnd - 1];
  if (oStart > minStart && _isCombiningMark(text.codeUnitAt(oStart))) {
    while (oStart > minStart && _isCombiningMark(text.codeUnitAt(oStart))) {
      oStart--;
    }
    if (oStart > minStart &&
        _isLowSurrogate(text.codeUnitAt(oStart)) &&
        _isHighSurrogate(text.codeUnitAt(oStart - 1))) {
      oStart--;
    }
  }
  while (oEnd < text.length && _isCombiningMark(text.codeUnitAt(oEnd))) {
    oEnd++;
  }
  return (start: oStart, end: oEnd);
}

CompiledSearchQuery? compileSearchQuery(String query) {
  final folded = _foldSearchString(query.trim());
  if (folded.isEmpty) return null;
  final terms = folded
      .split(_kSearchWhitespace)
      .where((t) => t.isNotEmpty)
      .toSet();
  return (
    exact: <String>[folded],
    fallback: terms.length <= 1 ? const [] : terms.toList(growable: false),
  );
}

int _countRanges(
  String text,
  _FoldedSearchText folded,
  List<String> terms, [
  List<SearchMatchRange>? out,
]) {
  final haystack = folded.folded;
  final starts = folded.origStarts;
  var count = 0;
  var lastOrigEnd = 0;
  for (var cursor = 0; cursor < haystack.length;) {
    var bestStart = -1, bestLen = 0;
    for (final term in terms) {
      final idx = haystack.indexOf(term, cursor);
      if (idx >= 0 &&
          (bestStart < 0 ||
              idx < bestStart ||
              (idx == bestStart && term.length > bestLen))) {
        bestStart = idx;
        bestLen = term.length;
      }
    }
    if (bestStart < 0) break;
    final mapped = _mapFoldedRange(
      text,
      folded,
      bestStart,
      bestStart + bestLen,
      lastOrigEnd,
    );
    if (mapped.start < mapped.end && mapped.start >= lastOrigEnd) {
      out?.add(mapped);
      count++;
      lastOrigEnd = mapped.end;
    }
    var nextCursor = bestStart + bestLen;
    if (starts != null) {
      while (nextCursor < haystack.length && starts[nextCursor] < lastOrigEnd) {
        nextCursor++;
      }
    }
    cursor = nextCursor;
  }
  return count;
}

/// Finds non-overlapping case-insensitive match ranges of [query] in [text],
/// mapped back to valid UTF-16 code-unit offsets in [text].
List<SearchMatchRange> findSearchMatchRanges(String text, String query) {
  final compiled = compileSearchQuery(query);
  if (compiled == null || text.isEmpty) return const [];
  final folded = _foldWithOffsetMap(text);
  final ranges = <SearchMatchRange>[];
  _countRanges(text, folded, compiled.exact, ranges);
  if (ranges.isNotEmpty || compiled.fallback.isEmpty) return ranges;
  _countRanges(text, folded, compiled.fallback, ranges);
  return ranges;
}

int countCompiledSearchMatches(String text, CompiledSearchQuery compiled) {
  if (text.isEmpty) return 0;
  final folded = _foldWithOffsetMap(text);
  final exact = _countRanges(text, folded, compiled.exact);
  return exact > 0 || compiled.fallback.isEmpty
      ? exact
      : _countRanges(text, folded, compiled.fallback);
}

int countSearchMatches(String text, String query) {
  final compiled = compileSearchQuery(query);
  return compiled == null ? 0 : countCompiledSearchMatches(text, compiled);
}

/// Splits [text] into plain and highlighted [TextSpan]s for precomputed [ranges].
List<InlineSpan> buildSearchMatchSpans(
  String text, {
  required List<SearchMatchRange> ranges,
  required TextStyle baseStyle,
  required TextStyle Function(int matchIndex) matchStyleFor,
}) {
  if (ranges.isEmpty) return [TextSpan(text: text, style: baseStyle)];
  final spans = <InlineSpan>[];
  void addSpan(int start, int end, TextStyle style) =>
      spans.add(TextSpan(text: text.substring(start, end), style: style));
  var pos = 0;
  for (var i = 0; i < ranges.length; i++) {
    final r = ranges[i];
    if (r.start > pos) addSpan(pos, r.start, baseStyle);
    addSpan(r.start, r.end, matchStyleFor(i));
    pos = r.end;
  }
  if (pos < text.length) addSpan(pos, text.length, baseStyle);
  return spans;
}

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
  final hc = theme.reducedEffects;
  final regular = baseStyle.copyWith(
    backgroundColor: theme.accentBrass.withValues(
      alpha: theme.isDark ? 0.30 : 0.24,
    ),
    color: theme.inkPrimary,
    decoration: hc ? TextDecoration.underline : null,
    decorationColor: hc ? theme.inkPrimary : null,
    decorationThickness: hc ? 1.75 : null,
  );
  final focused = baseStyle.copyWith(
    backgroundColor: theme.accentWax,
    color: theme.onAccentWax,
    fontWeight: FontWeight.w600,
    decoration: hc ? TextDecoration.underline : null,
    decorationColor: hc ? theme.onAccentWax : null,
    decorationThickness: hc ? 1.75 : null,
  );
  return (
    spans: buildSearchMatchSpans(
      text,
      ranges: ranges,
      baseStyle: baseStyle,
      matchStyleFor: (i) =>
          highlight.focusedOccurrenceIndex == startOccurrence + i
          ? focused
          : regular,
    ),
    matchCount: ranges.length,
  );
}

/// Inherited scope carrying the active [SearchHighlightCursor] for a single message.
class SearchHighlightScope extends InheritedWidget {
  const SearchHighlightScope({
    super.key,
    required this.cursor,
    required super.child,
  });

  final SearchHighlightCursor? cursor;

  static SearchHighlightCursor? maybeOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<SearchHighlightScope>()
      ?.cursor;

  static Widget maybeWrap({
    required SearchHighlightSpec? spec,
    required Widget child,
  }) => SearchHighlightScope(
    cursor: spec == null ? null : SearchHighlightCursor(spec),
    child: child,
  );

  @override
  bool updateShouldNotify(SearchHighlightScope oldWidget) =>
      cursor?.spec != oldWidget.cursor?.spec;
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
) => spans.addAll(
  _highlightedSpans(text, style, theme, cursor) ??
      [TextSpan(text: text, style: style)],
);

/// Maximum character length for rendering a single-line inline code span as an unbroken pill.
const int kInlineCodePillMaxChars = 24;

TextStyle inlineCodeTextStyle(BistreThemeData theme, TextStyle currentStyle) =>
    BistreTypography.codeBlock(
      theme.accentBrass,
      config: theme.typography,
    ).copyWith(
      backgroundColor: theme.bgSurface.withValues(
        alpha: theme.isDark ? 0.45 : 0.65,
      ),
      fontSize: (theme.typography.baseFontSizePx - 1.5).clamp(11.0, 22.0),
      height: 1.18,
      fontStyle: FontStyle.normal,
      fontWeight: currentStyle.fontWeight,
      decoration: currentStyle.decoration,
      decorationColor: currentStyle.decorationColor,
    );

/// Builds a baseline-aligned rounded pill `WidgetSpan` for short single-line inline code,
/// or a highlighted `TextSpan` for long/multi-line code so it wraps cleanly.
InlineSpan buildInlineCodeSpan(
  String code,
  TextStyle currentStyle,
  BistreThemeData theme,
  SearchHighlightCursor? cursor,
  bool isRtl,
) {
  final isolated = isRtl ? bidiIsolateLtr(code) : code;
  final style = inlineCodeTextStyle(theme, currentStyle);
  final isPill =
      code.isNotEmpty &&
      code.length <= kInlineCodePillMaxChars &&
      !code.contains('\n') &&
      !code.contains('\r');
  final runStyle = isPill
      ? style.copyWith(
          backgroundColor: theme.bgSurface.withValues(alpha: 0),
          height: 1.24,
        )
      : style;
  final content =
      buildHighlightedSingleSpan(isolated, runStyle, theme, cursor) ??
      TextSpan(text: isolated, style: runStyle);
  if (!isPill) return content;
  return WidgetSpan(
    alignment: PlaceholderAlignment.baseline,
    baseline: TextBaseline.alphabetic,
    child: DecoratedBox(
      decoration: BoxDecoration(
        color: theme.bgSurface.withValues(alpha: theme.isDark ? 0.65 : 0.90),
        borderRadius: BistreRadius.tiny,
      ),
      child: BistreSpacing.xy(5, 1).pad(
        Text.rich(
          content,
          textDirection: isRtl ? TextDirection.ltr : null,
          textScaler: TextScaler.noScaling,
          maxLines: 1,
          softWrap: false,
        ),
      ),
    ),
  );
}

TextSpan? buildHighlightedSingleSpan(
  String text,
  TextStyle style,
  BistreThemeData theme,
  SearchHighlightCursor? cursor,
) => switch (_highlightedSpans(text, style, theme, cursor)) {
  final children? => TextSpan(style: style, children: children),
  null => null,
};

Widget buildHighlightedPlainText(BuildContext context, String text) {
  final theme = BistreTheme.of(context);
  final dir = contentDirection(text) ?? Directionality.of(context);
  final style = BistreTypography.bodyProse(
    theme.inkPrimary,
    config: theme.typography,
    isRtl: dir == TextDirection.rtl,
  );
  final spec = SearchHighlightScope.maybeOf(context)?.spec;
  return spec == null
      ? InkText(text, textDirection: dir)
      : Text.rich(
          TextSpan(
            children: splitHighlightedTextSpans(text, style, theme, spec).spans,
          ),
          textDirection: dir,
        );
}
