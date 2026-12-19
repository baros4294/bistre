import 'markdown_inline_helpers.dart' show isAsciiWhitespace;
import 'markdown_inline_parser.dart';

/// Deterministic character/step counter for inline Markdown parsing.
final class MdInlineWorkCounter {
  int steps = 0;
}

int _lastInlineParseWorkSteps = 0;

int get lastInlineParseWorkSteps => _lastInlineParseWorkSteps;

void recordInlineParseWorkSteps(int steps) {
  _lastInlineParseWorkSteps = steps;
}

/// Per-document linear memoization table preventing O(N^2) unclosed delimiter rescans.
final class MdInlineScanMemo {
  bool noCloseParenMath = false;
  bool noDoubleDollarClose = false;
  bool noHtmlCommentClose = false;
  int noCloseParenDestFrom = -1;
  int noAngleDestFrom = -1;
  final Set<String> unclosedHtmlTags = <String>{};
  Map<int, List<int>>? _backtickPositions;
  Map<int, int>? _bracketMatches;

  int findClosingBackticks(
    String text,
    int start,
    int count,
    MdInlineWorkCounter work,
  ) {
    final indexed = _backtickPositions;
    if (indexed != null) {
      final list = indexed[count];
      return list == null ? -1 : _lowerBound(list, start, work);
    }
    var i = start;
    final len = text.length;
    final probeLimit = start + 256 < len ? start + 256 : len;
    while (i < probeLimit) {
      work.steps++;
      if (text.codeUnitAt(i) == 0x60) {
        final run = _countBacktickRun(text, i);
        work.steps += run;
        if (run == count) return i;
        i += run;
      } else {
        i++;
      }
    }
    if (probeLimit >= len) return -1;
    final map = _indexBackticks(text, work);
    _backtickPositions = map;
    final list = map[count];
    return list == null ? -1 : _lowerBound(list, start, work);
  }

  int matchBracket(String text, int openIdx, MdInlineWorkCounter work) {
    final matches = _bracketMatches ??= _indexBrackets(text, work);
    work.steps++;
    return matches[openIdx] ?? -1;
  }

  Map<int, List<int>> _indexBackticks(String text, MdInlineWorkCounter work) {
    final map = <int, List<int>>{};
    var i = 0;
    final len = text.length;
    while (i < len) {
      work.steps++;
      if (text.codeUnitAt(i) == 0x60) {
        final run = _countBacktickRun(text, i);
        (map[run] ??= <int>[]).add(i);
        i += run;
      } else {
        i++;
      }
    }
    return map;
  }

  Map<int, int> _indexBrackets(String text, MdInlineWorkCounter work) {
    final matches = <int, int>{};
    final stack = <int>[];
    var i = 0;
    final len = text.length;
    while (i < len) {
      work.steps++;
      final cu = text.codeUnitAt(i);
      if (cu == 0x5C && i + 1 < len) {
        i += 2;
        continue;
      }
      if (cu == 0x60) {
        i = _advancePastCodeSpan(text, i, work);
        continue;
      }
      if (cu == 0x5B) {
        stack.add(i);
      } else if (cu == 0x5D && stack.isNotEmpty) {
        matches[stack.removeLast()] = i;
      }
      i++;
    }
    return matches;
  }

  int _advancePastCodeSpan(String text, int start, MdInlineWorkCounter work) {
    final ticks = _countBacktickRun(text, start);
    final close = findClosingBackticks(text, start + ticks, ticks, work);
    return close >= 0 ? close + ticks : start + ticks;
  }
}

int _countBacktickRun(String text, int start) {
  var run = 0;
  final len = text.length;
  while (start + run < len && text.codeUnitAt(start + run) == 0x60) {
    run++;
  }
  return run;
}

int _lowerBound(List<int> sorted, int target, MdInlineWorkCounter work) {
  if (sorted.isEmpty || sorted.last < target) return -1;
  var lo = 0;
  var hi = sorted.length - 1;
  while (lo < hi) {
    work.steps++;
    final mid = (lo + hi) >> 1;
    if (sorted[mid] < target) {
      lo = mid + 1;
    } else {
      hi = mid;
    }
  }
  return sorted[lo];
}

/// Result of parsing an inline `<...>` HTML tag, comment, or angle autolink.
final class AngleResult {
  const AngleResult(this.node, this.nextIndex);
  final MdInline? node;
  final int nextIndex;
}

const Set<String> _kPairedInlineTags = <String>{
  'sub',
  'sup',
  'code',
  'del',
  's',
  'strong',
  'b',
  'em',
  'i',
};

/// Index-based zero-substring parser for inline `<!--...-->`, `<br>`, `<url>`, and paired tags.
AngleResult? tryParseAngleConstructLinear(
  String text,
  int start, {
  required Map<String, MdLinkDef> refs,
  required bool renderMath,
  required int depth,
  required MdInlineScanMemo memo,
  required MdInlineWorkCounter work,
}) {
  if (text.startsWith('<!--', start)) {
    return _parseAngleComment(text, start, memo, work);
  }
  if (_startsWithIgnoreCase(text, start, '<br')) {
    final brEnd = _scanBrTagEnd(text, start + 3, work);
    if (brEnd > 0) return AngleResult(const MdLineBreak(), brEnd);
  }
  final autolink = _tryParseAngleAutolink(text, start, work);
  if (autolink != null) return autolink;
  return _tryParsePairedHtmlTag(
    text,
    start,
    refs: refs,
    renderMath: renderMath,
    depth: depth,
    memo: memo,
    work: work,
  );
}

AngleResult? _parseAngleComment(
  String text,
  int start,
  MdInlineScanMemo memo,
  MdInlineWorkCounter work,
) {
  if (memo.noHtmlCommentClose) return null;
  final close = text.indexOf('-->', start + 4);
  work.steps += (close < 0 ? text.length : close + 3) - (start + 4);
  if (close < 0) {
    memo.noHtmlCommentClose = true;
    return null;
  }
  return AngleResult(null, close + 3);
}

int _scanBrTagEnd(String text, int start, MdInlineWorkCounter work) {
  var p = start;
  final len = text.length;
  while (p < len && isAsciiWhitespace(text.codeUnitAt(p))) {
    p++;
    work.steps++;
  }
  if (p < len && text.codeUnitAt(p) == 0x2F) p++;
  if (p < len && text.codeUnitAt(p) == 0x3E) return p + 1;
  return -1;
}

AngleResult? _tryParseAngleAutolink(
  String text,
  int start,
  MdInlineWorkCounter work,
) {
  final schemeEnd = _matchAngleSchemeEnd(text, start + 1);
  if (schemeEnd < 0) return null;
  var p = schemeEnd;
  final len = text.length;
  while (p < len) {
    work.steps++;
    final cu = text.codeUnitAt(p);
    if (cu == 0x3E) {
      if (p <= schemeEnd) return null;
      final rawUrl = text.substring(start + 1, p);
      final display = _startsWithIgnoreCase(rawUrl, 0, 'mailto:')
          ? rawUrl.substring(7)
          : rawUrl;
      return AngleResult(
        MdLink(
          children: <MdInline>[MdText(display)],
          url: rawUrl,
          raw: '<$rawUrl>',
        ),
        p + 1,
      );
    }
    if (isAsciiWhitespace(cu) || cu == 0x3C) return null;
    p++;
  }
  return null;
}

int _matchAngleSchemeEnd(String text, int start) {
  if (_startsWithIgnoreCase(text, start, 'https:')) return start + 6;
  if (_startsWithIgnoreCase(text, start, 'http:')) return start + 5;
  if (_startsWithIgnoreCase(text, start, 'mailto:')) return start + 7;
  return -1;
}

AngleResult? _tryParsePairedHtmlTag(
  String text,
  int start, {
  required Map<String, MdLinkDef> refs,
  required bool renderMath,
  required int depth,
  required MdInlineScanMemo memo,
  required MdInlineWorkCounter work,
}) {
  final gtPos = _scanOpenTagNameEnd(text, start + 1);
  if (gtPos < 0) return null;
  final tag = text.substring(start + 1, gtPos).toLowerCase();
  if (!_kPairedInlineTags.contains(tag) ||
      memo.unclosedHtmlTags.contains(tag)) {
    return null;
  }
  final closeIdx = _findClosingInlineTag(text, gtPos + 1, tag, work);
  if (closeIdx < 0) {
    memo.unclosedHtmlTags.add(tag);
    return null;
  }
  final inner = text.substring(gtPos + 1, closeIdx);
  final nextIdx = closeIdx + tag.length + 3;
  return AngleResult(
    _buildPairedInlineNode(
      tag,
      inner,
      refs: refs,
      renderMath: renderMath,
      depth: depth,
      work: work,
    ),
    nextIdx,
  );
}

int _scanOpenTagNameEnd(String text, int start) {
  final limit = start + 6 < text.length ? start + 6 : text.length;
  var p = start;
  while (p < limit) {
    final cu = text.codeUnitAt(p);
    if (cu == 0x3E) return p > start ? p : -1;
    final isAlpha = (cu >= 0x41 && cu <= 0x5A) || (cu >= 0x61 && cu <= 0x7A);
    if (!isAlpha) return -1;
    p++;
  }
  return p < text.length && p > start && text.codeUnitAt(p) == 0x3E ? p : -1;
}

int _findClosingInlineTag(
  String text,
  int from,
  String lowerTag,
  MdInlineWorkCounter work,
) {
  final closeLen = lowerTag.length + 3;
  var pos = from;
  while (pos + closeLen <= text.length) {
    final idx = text.indexOf('</', pos);
    work.steps += (idx < 0 ? text.length : idx + 2) - pos;
    if (idx < 0 || idx + closeLen > text.length) return -1;
    if (_startsWithIgnoreCase(text, idx + 2, lowerTag) &&
        text.codeUnitAt(idx + 2 + lowerTag.length) == 0x3E) {
      return idx;
    }
    pos = idx + 2;
  }
  return -1;
}

MdInline _buildPairedInlineNode(
  String tag,
  String inner, {
  required Map<String, MdLinkDef> refs,
  required bool renderMath,
  required int depth,
  required MdInlineWorkCounter work,
}) => switch (tag) {
  'sub' => MdSubscript(decodeHtmlEntities(inner)),
  'sup' => MdSuperscript(decodeHtmlEntities(inner)),
  'code' => MdCodeSpan(decodeHtmlEntities(inner)),
  'del' || 's' => MdStrikethrough(
    parseMarkdownInlines(
      inner,
      refs: refs,
      renderMath: renderMath,
      depth: depth + 1,
      work: work,
    ),
  ),
  'strong' || 'b' => MdStrong(
    parseMarkdownInlines(
      inner,
      refs: refs,
      renderMath: renderMath,
      depth: depth + 1,
      work: work,
    ),
  ),
  _ => MdEmphasis(
    parseMarkdownInlines(
      inner,
      refs: refs,
      renderMath: renderMath,
      depth: depth + 1,
      work: work,
    ),
  ),
};

bool _startsWithIgnoreCase(String text, int offset, String lowerTarget) {
  final n = lowerTarget.length;
  if (offset + n > text.length) return false;
  for (var k = 0; k < n; k++) {
    var cu = text.codeUnitAt(offset + k);
    if (cu >= 0x41 && cu <= 0x5A) cu += 32;
    if (cu != lowerTarget.codeUnitAt(k)) return false;
  }
  return true;
}
