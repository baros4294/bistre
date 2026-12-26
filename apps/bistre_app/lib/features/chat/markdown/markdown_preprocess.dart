/// Pure linear-time markdown preprocessing helpers for `MarkdownFolioView`.
///
/// Handles span-aware TeX delimiter normalization (`\(...\)` / `\[...\]`)
/// without corrupting fenced or inline code, and balanced-punctuation trimming
/// for bare URLs.
library;

final RegExp _kTexDisplayRe = RegExp(r'\\\[([\s\S]+?)\\\]');
final RegExp _kTexInlineRe = RegExp(r'\\\((.+?)\\\)');

const int _kBacktick = 0x60; // `
const int _kTilde = 0x7E; // ~
const int _kBackslash = 0x5C; // \
const int _kSpace = 0x20; // ' '
const int _kTab = 0x09; // \t
const int _kNewline = 0x0A; // \n
const int _kCarriageReturn = 0x0D; // \r

/// Normalizes `\(...\)` and `\[...\]` TeX delimiters in prose segments only,
/// preserving backtick fences, tilde fences (`~~~`), and arbitrary-length
/// inline backtick code spans verbatim in linear time.
String normalizeTexDelimiters(String source) {
  if (!source.contains(r'\(') && !source.contains(r'\[')) return source;
  if (!source.contains('`') && !source.contains('~~~')) {
    return _normalizeProseTex(source);
  }

  final out = StringBuffer();
  final len = source.length;
  var pos = 0;
  var proseStart = 0;

  while (pos < len) {
    final lineEnd = _findLineEnd(source, pos);
    final fence = _matchFenceOpen(source, pos, lineEnd);
    if (fence != null) {
      if (pos > proseStart) {
        _normalizeProseChunk(source.substring(proseStart, pos), out);
      }
      var scan = lineEnd < len ? lineEnd + 1 : len;
      while (scan < len) {
        final nextEnd = _findLineEnd(source, scan);
        final isClose = _isFenceClose(
          source,
          scan,
          nextEnd,
          fence.char,
          fence.length,
        );
        scan = nextEnd < len ? nextEnd + 1 : len;
        if (isClose) break;
      }
      out.write(source.substring(pos, scan));
      pos = scan;
      proseStart = scan;
    } else {
      pos = lineEnd < len ? lineEnd + 1 : len;
    }
  }

  if (proseStart < len) {
    _normalizeProseChunk(source.substring(proseStart), out);
  }
  return out.toString();
}

int _findLineEnd(String source, int start) {
  final nl = source.indexOf('\n', start);
  return nl < 0 ? source.length : nl;
}

({int char, int length})? _matchFenceOpen(
  String source,
  int lineStart,
  int lineEnd,
) {
  var i = lineStart;
  var spaces = 0;
  while (i < lineEnd && spaces < 3 && source.codeUnitAt(i) == _kSpace) {
    i++;
    spaces++;
  }
  if (i >= lineEnd) return null;
  final ch = source.codeUnitAt(i);
  if (ch != _kBacktick && ch != _kTilde) return null;

  var count = 0;
  while (i < lineEnd && source.codeUnitAt(i) == ch) {
    i++;
    count++;
  }
  if (count < 3) return null;

  // CommonMark: backtick fence info strings cannot contain backticks.
  if (ch == _kBacktick) {
    for (var j = i; j < lineEnd; j++) {
      if (source.codeUnitAt(j) == _kBacktick) return null;
    }
  }
  return (char: ch, length: count);
}

bool _isFenceClose(
  String source,
  int lineStart,
  int lineEnd,
  int fenceChar,
  int minLength,
) {
  var i = lineStart;
  var spaces = 0;
  while (i < lineEnd && spaces < 3 && source.codeUnitAt(i) == _kSpace) {
    i++;
    spaces++;
  }
  var count = 0;
  while (i < lineEnd && source.codeUnitAt(i) == fenceChar) {
    i++;
    count++;
  }
  if (count < minLength) return false;
  while (i < lineEnd) {
    final c = source.codeUnitAt(i);
    if (c != _kSpace && c != _kTab && c != _kCarriageReturn) return false;
    i++;
  }
  return true;
}

void _normalizeProseChunk(String chunk, StringBuffer out) {
  if (!chunk.contains(r'\(') && !chunk.contains(r'\[')) {
    out.write(chunk);
    return;
  }
  if (!chunk.contains('`')) {
    out.write(_normalizeProseTex(chunk));
    return;
  }

  // Split into paragraphs separated by blank lines so an unclosed backtick in
  // one paragraph cannot swallow TeX in a later paragraph.
  final len = chunk.length;
  var paraStart = 0;
  var pos = 0;
  while (pos < len) {
    final lineEnd = _findLineEnd(chunk, pos);
    final nextPos = lineEnd < len ? lineEnd + 1 : len;
    if (_isBlankLine(chunk, pos, lineEnd)) {
      if (pos > paraStart) {
        _normalizeParagraph(chunk.substring(paraStart, pos), out);
      }
      out.write(chunk.substring(pos, nextPos));
      paraStart = nextPos;
    }
    pos = nextPos;
  }
  if (paraStart < len) {
    _normalizeParagraph(chunk.substring(paraStart), out);
  }
}

bool _isBlankLine(String source, int start, int end) {
  for (var i = start; i < end; i++) {
    final c = source.codeUnitAt(i);
    if (c != _kSpace && c != _kTab && c != _kCarriageReturn && c != _kNewline) {
      return false;
    }
  }
  return true;
}

void _normalizeParagraph(String para, StringBuffer out) {
  if (!para.contains(r'\(') && !para.contains(r'\[')) {
    out.write(para);
    return;
  }
  if (!para.contains('`')) {
    out.write(_normalizeProseTex(para));
    return;
  }

  // Pre-index all backtick runs by length for amortized O(1) closer lookup.
  final runsByLen = <int, List<int>>{};
  final len = para.length;
  var scan = 0;
  while (scan < len) {
    if (para.codeUnitAt(scan) == _kBacktick) {
      final start = scan;
      while (scan < len && para.codeUnitAt(scan) == _kBacktick) {
        scan++;
      }
      (runsByLen[scan - start] ??= <int>[]).add(start);
    } else {
      scan++;
    }
  }

  final cursors = <int, int>{};
  var proseStart = 0;
  var i = 0;
  while (i < len) {
    final c = para.codeUnitAt(i);
    if (c == _kBackslash &&
        i + 1 < len &&
        para.codeUnitAt(i + 1) == _kBacktick) {
      i += 2;
      continue;
    }
    if (c == _kBacktick) {
      final openStart = i;
      while (i < len && para.codeUnitAt(i) == _kBacktick) {
        i++;
      }
      final tickLen = i - openStart;
      final runs = runsByLen[tickLen];
      if (runs != null) {
        var cursor = cursors[tickLen] ?? 0;
        while (cursor < runs.length && runs[cursor] <= openStart) {
          cursor++;
        }
        cursors[tickLen] = cursor;
        if (cursor < runs.length) {
          final closeEnd = runs[cursor] + tickLen;
          if (openStart > proseStart) {
            out.write(
              _normalizeProseTex(para.substring(proseStart, openStart)),
            );
          }
          out.write(para.substring(openStart, closeEnd));
          i = closeEnd;
          proseStart = closeEnd;
          continue;
        }
      }
      continue;
    }
    i++;
  }

  if (proseStart < len) {
    out.write(_normalizeProseTex(para.substring(proseStart)));
  }
}

String _normalizeProseTex(String prose) {
  if (!prose.contains(r'\(') && !prose.contains(r'\[')) return prose;
  return prose
      .replaceAllMapped(_kTexDisplayRe, (m) => '\n\$\$${m.group(1)!}\$\$\n')
      .replaceAllMapped(_kTexInlineRe, (m) => '\$${m.group(1)!}\$');
}

/// Trims trailing sentence punctuation and unmatched closing delimiters from a
/// bare URL candidate while preserving balanced parentheses, brackets, and
/// braces inside the URL.
///
/// Returns an empty string if trimming leaves only the `http://` or `https://`
/// scheme with no authority/path.
String trimBareUrl(String candidate) {
  var openParen = 0;
  var closeParen = 0;
  var openBracket = 0;
  var closeBracket = 0;
  var openBrace = 0;
  var closeBrace = 0;

  for (var i = 0; i < candidate.length; i++) {
    switch (candidate.codeUnitAt(i)) {
      case 0x28: // (
        openParen++;
      case 0x29: // )
        closeParen++;
      case 0x5B: // [
        openBracket++;
      case 0x5D: // ]
        closeBracket++;
      case 0x7B: // {
        openBrace++;
      case 0x7D: // }
        closeBrace++;
    }
  }

  var end = candidate.length;
  while (end > 0) {
    final last = candidate.codeUnitAt(end - 1);
    if (_isTrailingSentencePunctuation(last)) {
      end--;
    } else if (last == 0x29 && closeParen > openParen) {
      closeParen--;
      end--;
    } else if (last == 0x5D && closeBracket > openBracket) {
      closeBracket--;
      end--;
    } else if (last == 0x7D && closeBrace > openBrace) {
      closeBrace--;
      end--;
    } else {
      break;
    }
  }

  final minLen = candidate.startsWith('https://') ? 8 : 7;
  if (end <= minLen) return '';
  return end == candidate.length ? candidate : candidate.substring(0, end);
}

bool _isTrailingSentencePunctuation(int codeUnit) => switch (codeUnit) {
  0x2E || // .
  0x2C || // ,
  0x3A || // :
  0x3B || // ;
  0x21 || // !
  0x3F || // ?
  0x22 || // "
  0x27 || // '
  0x201D || // ”
  0x2019 => true, // ’
  _ => false,
};
