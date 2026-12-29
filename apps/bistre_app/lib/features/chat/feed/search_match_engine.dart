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

(int cp, int nextIndex) _decodeCodePoint(String text, int index) {
  final cu = text.codeUnitAt(index);
  if (_isHighSurrogate(cu) &&
      index + 1 < text.length &&
      _isLowSurrogate(text.codeUnitAt(index + 1))) {
    final cp =
        0x10000 + ((cu - 0xD800) << 10) + (text.codeUnitAt(index + 1) - 0xDC00);
    return (cp, index + 2);
  }
  return (cu, index + 1);
}

_FoldedSearchText _foldWithOffsetMap(String text, {bool trackOffsets = true}) {
  if (_isAscii(text)) {
    return (folded: text.toLowerCase(), origStarts: null, origEnds: null);
  }
  final buf = StringBuffer();
  final starts = trackOffsets ? <int>[] : null;
  final ends = trackOffsets ? <int>[] : null;
  for (var i = 0; i < text.length;) {
    final (cp, nextI) = _decodeCodePoint(text, i);
    final piece = _foldCodePoint(cp);
    buf.write(piece);
    if (starts != null && ends != null) {
      for (var j = 0; j < piece.length; j++) {
        starts.add(i);
        ends.add(nextI);
      }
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
  final folded = _foldWithOffsetMap(query.trim(), trackOffsets: false).folded;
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
