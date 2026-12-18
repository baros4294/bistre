import 'markdown_inline_parser.dart';

const int kMaxInlineDepth = 8;

int findClosingBackticks(String text, int start, int count) {
  var i = start;
  final len = text.length;
  while (i < len) {
    if (text.codeUnitAt(i) == 0x60) {
      var run = 0;
      while (i + run < len && text.codeUnitAt(i + run) == 0x60) {
        run++;
      }
      if (run == count) return i;
      i += run;
    } else {
      i++;
    }
  }
  return -1;
}

int findUnescapedClose(String text, int start, String delim) {
  var i = start;
  while (i <= text.length - delim.length) {
    if (text.codeUnitAt(i) == 0x5C && !delim.startsWith(r'\')) {
      i += 2;
      continue;
    }
    if (text.startsWith(delim, i)) {
      var slashes = 0;
      var k = i - 1;
      while (k >= start && text.codeUnitAt(k) == 0x5C) {
        slashes++;
        k--;
      }
      if (slashes.isEven) return i;
    }
    i++;
  }
  return -1;
}

final RegExp _kTexCommand = RegExp(r'\\[A-Za-z]+');
final RegExp _kMathStrongCue = RegExp(r'[\\^_=<>|{}]');
final RegExp _kCurrencyStart = RegExp(
  r'^\d[\d.,]*(?:[kKmMbBtT])?(?:$|[\s,;:\(\)\[\]\-'
  '\u2013\u2014'
  r']|[/.][A-Za-z])',
);
final RegExp _kMathArithmetic = RegExp(r'^\d[\d.,]*\s*[+*/]\s*\d');

/// Matches an inline `$...$` TeX span starting at [start], rejecting currency like
/// `$10 to $20`, `$10 - $20`, `$5,000 ($10,000)`, or `$19.99/mo`.
int matchSingleDollarMath(String text, int start) {
  final len = text.length;
  if (start + 2 >= len) return -1;
  // Reject opening `$` immediately after a digit (`US$10` / `5$10`).
  if (start > 0) {
    final prev = text.codeUnitAt(start - 1);
    if (prev >= 0x30 && prev <= 0x39) return -1;
  }
  final first = text.codeUnitAt(start + 1);
  if (first == 0x20 || first == 0x09 || first == 0x0A || first == 0x24) {
    return -1;
  }
  var i = start + 1;
  while (i < len) {
    final cu = text.codeUnitAt(i);
    if (cu == 0x0A) return -1;
    if (cu == 0x5C && i + 1 < len) {
      i += 2;
      continue;
    }
    if (cu == 0x24) {
      final prev = text.codeUnitAt(i - 1);
      if (prev == 0x20 || prev == 0x09) return -1;
      if (i + 1 < len) {
        final next = text.codeUnitAt(i + 1);
        if (next >= 0x30 && next <= 0x39) return -1;
      }
      final inner = text.substring(start + 1, i);
      if (inner.trim().isEmpty) return -1;
      if (_isCurrencyExpression(inner)) return -1;
      return i;
    }
    i++;
  }
  return -1;
}

bool _isCurrencyExpression(String inner) {
  if (_kTexCommand.hasMatch(inner) || _kMathStrongCue.hasMatch(inner)) {
    return false;
  }
  if (_kCurrencyStart.hasMatch(inner)) {
    if (_kMathArithmetic.hasMatch(inner)) {
      return false;
    }
    return true;
  }
  return false;
}

final class ParsedLink {
  const ParsedLink({
    required this.rawLabel,
    required this.url,
    required this.nextIndex,
    this.title,
  });

  final String rawLabel;
  final String url;
  final int nextIndex;
  final String? title;
}

ParsedLink? tryParseLinkOrImage(
  String text,
  int openBracket,
  Map<String, MdLinkDef> refs,
  int depth,
) {
  if (depth >= kMaxInlineDepth) return null;
  final closeBracket = _findMatchingBracket(text, openBracket);
  if (closeBracket < 0) return null;
  final rawLabel = text.substring(openBracket + 1, closeBracket);
  final after = closeBracket + 1;

  // 1. Inline link `[label](dest "title")`.
  if (after < text.length && text.codeUnitAt(after) == 0x28 /* ( */ ) {
    final dest = _parseLinkDestination(text, after + 1);
    if (dest != null) {
      return ParsedLink(
        rawLabel: rawLabel,
        url: dest.$1,
        title: dest.$2,
        nextIndex: dest.$3,
      );
    }
  }

  // 2. Full or collapsed reference link `[label][ref]` / `[label][]`.
  if (after < text.length && text.codeUnitAt(after) == 0x5B /* [ */ ) {
    final refClose = _findMatchingBracket(text, after);
    if (refClose >= 0) {
      final refRaw = text.substring(after + 1, refClose);
      final key = normalizeLinkLabel(refRaw.isEmpty ? rawLabel : refRaw);
      final def = refs[key];
      if (def != null) {
        return ParsedLink(
          rawLabel: rawLabel,
          url: def.url,
          title: def.title,
          nextIndex: refClose + 1,
        );
      }
    }
  }

  // 3. Shortcut reference link `[label]` when defined in `refs`.
  if (refs.isNotEmpty) {
    final def = refs[normalizeLinkLabel(rawLabel)];
    if (def != null) {
      return ParsedLink(
        rawLabel: rawLabel,
        url: def.url,
        title: def.title,
        nextIndex: after,
      );
    }
  }

  return null;
}

int _findMatchingBracket(String text, int openIdx) {
  var depth = 0;
  var i = openIdx;
  while (i < text.length) {
    final cu = text.codeUnitAt(i);
    if (cu == 0x5C && i + 1 < text.length) {
      i += 2;
      continue;
    }
    if (cu == 0x60) {
      var ticks = 0;
      while (i + ticks < text.length && text.codeUnitAt(i + ticks) == 0x60) {
        ticks++;
      }
      final close = findClosingBackticks(text, i + ticks, ticks);
      if (close >= 0) {
        i = close + ticks;
        continue;
      }
      i += ticks;
      continue;
    }
    if (cu == 0x5B) {
      depth++;
    } else if (cu == 0x5D) {
      depth--;
      if (depth == 0) return i;
    }
    i++;
  }
  return -1;
}

/// Parses `(destination "optional title")` starting right after `(`, supporting
/// angle-bracket destinations and balanced nested parentheses in URLs.
(String, String?, int)? _parseLinkDestination(String text, int start) {
  final len = text.length;
  var i = start;
  while (i < len && isAsciiWhitespace(text.codeUnitAt(i))) {
    i++;
  }
  if (i >= len) return null;

  String url;
  if (text.codeUnitAt(i) == 0x3C /* < */ ) {
    final buf = StringBuffer();
    i++;
    while (i < len &&
        text.codeUnitAt(i) != 0x3E &&
        text.codeUnitAt(i) != 0x0A) {
      if (text.codeUnitAt(i) == 0x5C && i + 1 < len) {
        buf.writeCharCode(text.codeUnitAt(i + 1));
        i += 2;
        continue;
      }
      buf.writeCharCode(text.codeUnitAt(i));
      i++;
    }
    if (i >= len || text.codeUnitAt(i) != 0x3E) return null;
    url = buf.toString().trim();
    i++;
  } else {
    final buf = StringBuffer();
    var parenDepth = 0;
    while (i < len) {
      final cu = text.codeUnitAt(i);
      if (isAsciiWhitespace(cu)) break;
      if (cu == 0x5C &&
          i + 1 < len &&
          isAsciiPunctuation(text.codeUnitAt(i + 1))) {
        buf.writeCharCode(text.codeUnitAt(i + 1));
        i += 2;
        continue;
      }
      if (cu == 0x28 /* ( */ ) {
        parenDepth++;
        if (parenDepth > 8) return null;
      } else if (cu == 0x29 /* ) */ ) {
        if (parenDepth == 0) break;
        parenDepth--;
      }
      buf.writeCharCode(cu);
      i++;
    }
    url = buf.toString();
  }

  while (i < len && isAsciiWhitespace(text.codeUnitAt(i))) {
    i++;
  }
  String? title;
  if (i < len && text.codeUnitAt(i) != 0x29) {
    final quote = text.codeUnitAt(i);
    if (quote == 0x22 || quote == 0x27 || quote == 0x28) {
      final closeQuote = quote == 0x28 ? 0x29 : quote;
      i++;
      final titleBuf = StringBuffer();
      while (i < len && text.codeUnitAt(i) != closeQuote) {
        if (text.codeUnitAt(i) == 0x5C && i + 1 < len) {
          titleBuf.writeCharCode(text.codeUnitAt(i + 1));
          i += 2;
          continue;
        }
        titleBuf.writeCharCode(text.codeUnitAt(i));
        i++;
      }
      if (i >= len || text.codeUnitAt(i) != closeQuote) return null;
      title = titleBuf.toString();
      i++;
      while (i < len && isAsciiWhitespace(text.codeUnitAt(i))) {
        i++;
      }
    }
  }
  if (i >= len || text.codeUnitAt(i) != 0x29) return null;
  if (url.isEmpty) return null;
  return (
    decodeHtmlEntities(url),
    title == null ? null : decodeHtmlEntities(title),
    i + 1,
  );
}

final class AngleResult {
  const AngleResult(this.node, this.nextIndex);
  final MdInline? node;
  final int nextIndex;
}

final RegExp _kBrTag = RegExp(r'^<br\s*/?>', caseSensitive: false);
final RegExp _kHtmlComment = RegExp(r'^<!--[\s\S]*?-->');
final RegExp _kPairedHtmlTag = RegExp(
  r'^<(sub|sup|code|del|s|strong|b|em|i)>([\s\S]*?)</\1>',
  caseSensitive: false,
);
final RegExp _kAngleAutolink = RegExp(
  r'^<((?:https?|mailto):[^\s<>]+)>',
  caseSensitive: false,
);

AngleResult? tryParseAngleConstruct(
  String text,
  int start,
  Map<String, MdLinkDef> refs,
  bool renderMath,
  int depth,
) {
  final tail = text.substring(start);

  final comment = _kHtmlComment.firstMatch(tail);
  if (comment != null) {
    return AngleResult(null, start + comment.end);
  }

  final br = _kBrTag.firstMatch(tail);
  if (br != null) {
    return AngleResult(const MdLineBreak(), start + br.end);
  }

  final auto = _kAngleAutolink.firstMatch(tail);
  if (auto != null) {
    final rawUrl = auto.group(1)!;
    final display = rawUrl.toLowerCase().startsWith('mailto:')
        ? rawUrl.substring(7)
        : rawUrl;
    return AngleResult(
      MdLink(
        children: <MdInline>[MdText(display)],
        url: rawUrl,
        raw: '<$rawUrl>',
      ),
      start + auto.end,
    );
  }

  final paired = _kPairedHtmlTag.firstMatch(tail);
  if (paired != null) {
    final tag = paired.group(1)!.toLowerCase();
    final inner = paired.group(2)!;
    final nextIdx = start + paired.end;
    return switch (tag) {
      'sub' => AngleResult(MdSubscript(decodeHtmlEntities(inner)), nextIdx),
      'sup' => AngleResult(MdSuperscript(decodeHtmlEntities(inner)), nextIdx),
      'code' => AngleResult(MdCodeSpan(decodeHtmlEntities(inner)), nextIdx),
      'del' || 's' => AngleResult(
        MdStrikethrough(
          parseMarkdownInlines(
            inner,
            refs: refs,
            renderMath: renderMath,
            depth: depth + 1,
          ),
        ),
        nextIdx,
      ),
      'strong' || 'b' => AngleResult(
        MdStrong(
          parseMarkdownInlines(
            inner,
            refs: refs,
            renderMath: renderMath,
            depth: depth + 1,
          ),
        ),
        nextIdx,
      ),
      'em' || 'i' => AngleResult(
        MdEmphasis(
          parseMarkdownInlines(
            inner,
            refs: refs,
            renderMath: renderMath,
            depth: depth + 1,
          ),
        ),
        nextIdx,
      ),
      _ => null,
    };
  }
  return null;
}

bool canStartBareUrl(String text, int index) {
  if (index == 0) return true;
  final prev = text.codeUnitAt(index - 1);
  return isAsciiWhitespace(prev) ||
      prev == 0x28 ||
      prev == 0x5B ||
      prev == 0x7B ||
      prev == 0x3C ||
      prev == 0x22 ||
      prev == 0x27;
}

int scanBareUrlEnd(String text, int start) {
  var i = start;
  while (i < text.length) {
    final cu = text.codeUnitAt(i);
    if (isAsciiWhitespace(cu) || cu == 0x3C || cu == 0x3E || cu == 0x22) {
      break;
    }
    i++;
  }
  while (i > start) {
    final last = text.codeUnitAt(i - 1);
    if (last == 0x2E ||
        last == 0x2C ||
        last == 0x3B ||
        last == 0x3A ||
        last == 0x21 ||
        last == 0x3F ||
        last == 0x27 ||
        last == 0x2A ||
        last == 0x7E) {
      i--;
      continue;
    }
    if (last == 0x29 || last == 0x5D || last == 0x7D) {
      final open = last == 0x29 ? 0x28 : (last == 0x5D ? 0x5B : 0x7B);
      var opens = 0;
      var closes = 0;
      for (var k = start; k < i; k++) {
        final c = text.codeUnitAt(k);
        if (c == open) opens++;
        if (c == last) closes++;
      }
      if (closes > opens) {
        i--;
        continue;
      }
    }
    break;
  }
  return i;
}

(String, int)? tryDecodeEntity(String text, int start) {
  final semi = text.indexOf(';', start + 1);
  if (semi <= start + 1 || semi - start > 12) return null;
  final body = text.substring(start + 1, semi);
  if (body.startsWith('#')) {
    final numStr = body.substring(1);
    int? code;
    if (numStr.startsWith('x') || numStr.startsWith('X')) {
      code = int.tryParse(numStr.substring(1), radix: 16);
    } else {
      code = int.tryParse(numStr);
    }
    if (code == null || code < 0 || code > 0x10FFFF) return null;
    if (code == 0 || (code >= 0xD800 && code <= 0xDFFF)) {
      return ('\uFFFD', semi + 1);
    }
    return (String.fromCharCode(code), semi + 1);
  }
  final named = _kHtmlEntities[body];
  if (named == null) return null;
  return (named, semi + 1);
}

const Map<String, String> _kHtmlEntities = <String, String>{
  'amp': '&',
  'lt': '<',
  'gt': '>',
  'quot': '"',
  'apos': "'",
  'nbsp': '\u00A0',
  'mdash': '\u2014',
  'ndash': '\u2013',
  'hellip': '\u2026',
  'copy': '\u00A9',
  'reg': '\u00AE',
  'trade': '\u2122',
  'times': '\u00D7',
  'divide': '\u00F7',
  'plusmn': '\u00B1',
  'rarr': '\u2192',
  'larr': '\u2190',
  'uarr': '\u2191',
  'darr': '\u2193',
  'harr': '\u2194',
  'laquo': '\u00AB',
  'raquo': '\u00BB',
  'lsquo': '\u2018',
  'rsquo': '\u2019',
  'ldquo': '\u201C',
  'rdquo': '\u201D',
  'bull': '\u2022',
  'middot': '\u00B7',
  'deg': '\u00B0',
  'euro': '\u20AC',
  'pound': '\u00A3',
  'yen': '\u00A5',
  'cent': '\u00A2',
  'sect': '\u00A7',
  'para': '\u00B6',
  'frac12': '\u00BD',
  'frac14': '\u00BC',
  'frac34': '\u00BE',
};

int? prevRune(String s, int index) {
  if (index <= 0) return null;
  final lo = s.codeUnitAt(index - 1);
  if (lo >= 0xDC00 && lo <= 0xDFFF && index >= 2) {
    final hi = s.codeUnitAt(index - 2);
    if (hi >= 0xD800 && hi <= 0xDBFF) {
      return 0x10000 + ((hi - 0xD800) << 10) + (lo - 0xDC00);
    }
  }
  return lo;
}

int? nextRune(String s, int index) {
  if (index >= s.length) return null;
  final hi = s.codeUnitAt(index);
  if (hi >= 0xD800 && hi <= 0xDBFF && index + 1 < s.length) {
    final lo = s.codeUnitAt(index + 1);
    if (lo >= 0xDC00 && lo <= 0xDFFF) {
      return 0x10000 + ((hi - 0xD800) << 10) + (lo - 0xDC00);
    }
  }
  return hi;
}

bool isAsciiWhitespace(int cu) =>
    cu == 0x20 || cu == 0x09 || cu == 0x0A || cu == 0x0D || cu == 0x0C;

bool isUnicodeWhitespace(int r) =>
    isAsciiWhitespace(r) ||
    (r >= 0x2000 && r <= 0x200A) ||
    const <int>{0x00A0, 0x1680, 0x202F, 0x205F, 0x3000}.contains(r);

bool isAsciiPunctuation(int cu) =>
    (cu >= 0x21 && cu <= 0x2F) ||
    (cu >= 0x3A && cu <= 0x40) ||
    (cu >= 0x5B && cu <= 0x60) ||
    (cu >= 0x7B && cu <= 0x7E);

bool isUnicodePunctuation(int r) =>
    isAsciiPunctuation(r) ||
    (r >= 0x00A1 && r <= 0x00BF) ||
    (r >= 0x2010 && r <= 0x2027) ||
    (r >= 0x2030 && r <= 0x205E) ||
    (r >= 0x3001 && r <= 0x301F) ||
    (r >= 0xFF01 && r <= 0xFF0F) ||
    (r >= 0xFF1A && r <= 0xFF20) ||
    (r >= 0xFF3B && r <= 0xFF40) ||
    (r >= 0xFF5B && r <= 0xFF65);
