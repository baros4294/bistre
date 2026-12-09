/// Pure-Dart CommonMark + GFM inline AST parser with TeX math, currency guards,
/// balanced-parenthesis links, reference links, bare autolinks, escapes, HTML entities,
/// and a CommonMark flanking delimiter stack for arbitrary emphasis nesting.
library;

part 'markdown_inline_helpers.dart';

/// A reference link definition parsed from `[label]: destination "title"`.
final class MdLinkDef {
  const MdLinkDef({required this.url, this.title});

  final String url;
  final String? title;
}

/// Normalizes a reference link label per CommonMark §4.7.
String normalizeLinkLabel(String raw) =>
    raw.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase();

sealed class MdInline {
  const MdInline();
}

final class MdText extends MdInline {
  const MdText(this.text);
  final String text;
}

final class MdLineBreak extends MdInline {
  const MdLineBreak();
}

final class MdCodeSpan extends MdInline {
  const MdCodeSpan(this.code);
  final String code;
}

final class MdEmphasis extends MdInline {
  const MdEmphasis(this.children);
  final List<MdInline> children;
}

final class MdStrong extends MdInline {
  const MdStrong(this.children);
  final List<MdInline> children;
}

final class MdStrikethrough extends MdInline {
  const MdStrikethrough(this.children);
  final List<MdInline> children;
}

final class MdLink extends MdInline {
  const MdLink({
    required this.children,
    required this.url,
    required this.raw,
    this.title,
  });
  final List<MdInline> children;
  final String url;
  final String raw;
  final String? title;
}

final class MdImage extends MdInline {
  const MdImage({required this.alt, required this.url});
  final String alt;
  final String url;
}

final class MdInlineMath extends MdInline {
  const MdInlineMath({required this.latex, required this.raw});
  final String latex;
  final String raw;
}

final class MdSubscript extends MdInline {
  const MdSubscript(this.text);
  final String text;
}

final class MdSuperscript extends MdInline {
  const MdSuperscript(this.text);
  final String text;
}

const int _kMaxInlineDepth = 8;

/// Parses [text] into a recursive CommonMark + GFM + TeX inline AST.
List<MdInline> parseMarkdownInlines(
  String text, {
  Map<String, MdLinkDef> refs = const <String, MdLinkDef>{},
  bool renderMath = true,
  int depth = 0,
}) {
  if (text.isEmpty) return const <MdInline>[];
  if (depth >= _kMaxInlineDepth) return <MdInline>[MdText(text)];

  final tokens = <_InlineToken>[];
  final textBuf = StringBuffer();
  final len = text.length;
  var i = 0;

  void flushText() {
    if (textBuf.isNotEmpty) {
      tokens.add(_NodeToken(MdText(textBuf.toString())));
      textBuf.clear();
    }
  }

  while (i < len) {
    final cu = text.codeUnitAt(i);

    // 1. Hard newline (produced by block parser for `  \n`, `\\\n`, or `<br>`).
    if (cu == 0x0A) {
      flushText();
      tokens.add(const _NodeToken(MdLineBreak()));
      i++;
      continue;
    }

    // 2. Backslash escape or inline `\(...\)` TeX math.
    if (cu == 0x5C /* \ */ ) {
      if (renderMath &&
          i + 1 < len &&
          text.codeUnitAt(i + 1) == 0x28 /* ( */ ) {
        final closeIdx = _findUnescapedClose(text, i + 2, r'\)');
        if (closeIdx > i + 2) {
          final inner = text.substring(i + 2, closeIdx).trim();
          if (inner.isNotEmpty) {
            flushText();
            tokens.add(
              _NodeToken(
                MdInlineMath(
                  latex: inner,
                  raw: text.substring(i, closeIdx + 2),
                ),
              ),
            );
            i = closeIdx + 2;
            continue;
          }
        }
      }
      if (i + 1 < len) {
        final next = text.codeUnitAt(i + 1);
        if (next == 0x0A) {
          flushText();
          tokens.add(const _NodeToken(MdLineBreak()));
          i += 2;
          continue;
        }
        if (_isAsciiPunctuation(next)) {
          textBuf.writeCharCode(next);
          i += 2;
          continue;
        }
      }
      textBuf.writeCharCode(cu);
      i++;
      continue;
    }

    // 3. Multi-backtick inline code spans (CommonMark §6.1).
    if (cu == 0x60 /* ` */ ) {
      var ticks = 0;
      while (i + ticks < len && text.codeUnitAt(i + ticks) == 0x60) {
        ticks++;
      }
      final closeStart = _findClosingBackticks(text, i + ticks, ticks);
      if (closeStart >= 0) {
        flushText();
        var code = text.substring(i + ticks, closeStart).replaceAll('\n', ' ');
        if (code.length >= 2 &&
            code.startsWith(' ') &&
            code.endsWith(' ') &&
            code.trim().isNotEmpty) {
          code = code.substring(1, code.length - 1);
        }
        tokens.add(_NodeToken(MdCodeSpan(code)));
        i = closeStart + ticks;
        continue;
      }
      textBuf.write(text.substring(i, i + ticks));
      i += ticks;
      continue;
    }

    // 4. Inline TeX math (`$$...$$` or `$...$`) with currency guard.
    if (cu == 0x24 /* $ */ && renderMath) {
      final isDouble = i + 1 < len && text.codeUnitAt(i + 1) == 0x24;
      if (isDouble) {
        final closeIdx = _findUnescapedClose(text, i + 2, r'$$');
        if (closeIdx > i + 2) {
          final inner = text.substring(i + 2, closeIdx).trim();
          if (inner.isNotEmpty) {
            flushText();
            tokens.add(
              _NodeToken(
                MdInlineMath(
                  latex: inner,
                  raw: text.substring(i, closeIdx + 2),
                ),
              ),
            );
            i = closeIdx + 2;
            continue;
          }
        }
      } else {
        final mathEnd = _matchSingleDollarMath(text, i);
        if (mathEnd > i + 1) {
          flushText();
          final inner = text.substring(i + 1, mathEnd);
          tokens.add(
            _NodeToken(
              MdInlineMath(latex: inner, raw: text.substring(i, mathEnd + 1)),
            ),
          );
          i = mathEnd + 1;
          continue;
        }
      }
      textBuf.writeCharCode(cu);
      i++;
      continue;
    }

    // 5. Inline images (`![alt](url)`).
    if (cu == 0x21 /* ! */ && i + 1 < len && text.codeUnitAt(i + 1) == 0x5B) {
      final parsed = _tryParseLinkOrImage(text, i + 1, refs, depth);
      if (parsed != null) {
        flushText();
        tokens.add(_NodeToken(MdImage(alt: parsed.rawLabel, url: parsed.url)));
        i = parsed.nextIndex;
        continue;
      }
    }

    // 6. Inline & reference links (`[label](url "title")`, `[label][ref]`, `[label]`).
    if (cu == 0x5B /* [ */ ) {
      final parsed = _tryParseLinkOrImage(text, i, refs, depth);
      if (parsed != null) {
        flushText();
        final children = parseMarkdownInlines(
          parsed.rawLabel,
          refs: refs,
          renderMath: renderMath,
          depth: depth + 1,
        );
        tokens.add(
          _NodeToken(
            MdLink(
              children: children,
              url: parsed.url,
              raw: text.substring(i, parsed.nextIndex),
              title: parsed.title,
            ),
          ),
        );
        i = parsed.nextIndex;
        continue;
      }
    }

    // 7. Inline HTML tags, comments, and angle-bracket autolinks (`<https://...>`).
    if (cu == 0x3C /* < */ ) {
      final html = _tryParseAngleConstruct(text, i, refs, renderMath, depth);
      if (html != null) {
        flushText();
        if (html.node != null) {
          tokens.add(_NodeToken(html.node!));
        }
        i = html.nextIndex;
        continue;
      }
    }

    // 8. HTML character entities (`&amp;`, `&#39;`, `&#x2013;`).
    if (cu == 0x26 /* & */ ) {
      final ent = _tryDecodeEntity(text, i);
      if (ent != null) {
        textBuf.write(ent.$1);
        i = ent.$2;
        continue;
      }
    }

    // 9. Bare GFM autolinks (`https://...` / `http://...`).
    if ((cu == 0x68 || cu == 0x48) &&
        (text.startsWith('https://', i) || text.startsWith('http://', i)) &&
        _canStartBareUrl(text, i)) {
      final urlEnd = _scanBareUrlEnd(text, i);
      if (urlEnd > i + 8) {
        flushText();
        final url = text.substring(i, urlEnd);
        tokens.add(
          _NodeToken(
            MdLink(children: <MdInline>[MdText(url)], url: url, raw: url),
          ),
        );
        i = urlEnd;
        continue;
      }
    }

    // 10. Emphasis (`*`, `_`) and strikethrough (`~`) delimiter runs.
    if (cu == 0x2A /* * */ || cu == 0x5F /* _ */ || cu == 0x7E /* ~ */ ) {
      var run = 0;
      while (i + run < len && text.codeUnitAt(i + run) == cu) {
        run++;
      }
      final prevRune = _prevRune(text, i);
      final nextRune = _nextRune(text, i + run);
      final prevWs = prevRune == null || _isUnicodeWhitespace(prevRune);
      final nextWs = nextRune == null || _isUnicodeWhitespace(nextRune);
      final prevPunct = prevRune != null && _isUnicodePunctuation(prevRune);
      final nextPunct = nextRune != null && _isUnicodePunctuation(nextRune);
      final leftFlanking = !nextWs && (!nextPunct || prevWs || prevPunct);
      final rightFlanking = !prevWs && (!prevPunct || nextWs || nextPunct);

      bool canOpen;
      bool canClose;
      if (cu == 0x5F /* _ */ ) {
        // CommonMark intraword underscore rule: `foo_bar_baz` never opens/closes emphasis.
        canOpen = leftFlanking && (!rightFlanking || prevPunct);
        canClose = rightFlanking && (!leftFlanking || nextPunct);
      } else if (cu == 0x7E /* ~ */ ) {
        canOpen = run == 2 && leftFlanking;
        canClose = run == 2 && rightFlanking;
      } else {
        canOpen = leftFlanking;
        canClose = rightFlanking;
      }

      if (canOpen || canClose) {
        flushText();
        tokens.add(
          _DelimToken(
            charCode: cu,
            origLen: run,
            remaining: run,
            canOpen: canOpen,
            canClose: canClose,
          ),
        );
      } else {
        textBuf.write(text.substring(i, i + run));
      }
      i += run;
      continue;
    }

    textBuf.writeCharCode(cu);
    i++;
  }

  flushText();
  return _resolveDelimiters(tokens);
}

/// Stabilizes unclosed inline syntax at the tail of an actively streaming message so
/// dangling `**`, `*`, `~~`, `` ` ``, or `[label](partial-url` never flash raw marks.
String stabilizeStreamingTail(String text) {
  if (text.isEmpty) return text;

  // Replace trailing incomplete inline link `[label](partial` with `label`.
  final incompleteLink = RegExp(r'\[([^\]\n]+)\]\([^\s)\n]*$');
  final out = text.replaceFirstMapped(incompleteLink, (m) => m.group(1) ?? '');

  // Track open backtick span or open emphasis markers outside code spans/escapes.
  var i = 0;
  var openTicks = 0;
  final openMarkers = <String>[];
  while (i < out.length) {
    final cu = out.codeUnitAt(i);
    if (cu == 0x5C && openTicks == 0 && i + 1 < out.length) {
      i += 2;
      continue;
    }
    if (cu == 0x60) {
      var run = 0;
      while (i + run < out.length && out.codeUnitAt(i + run) == 0x60) {
        run++;
      }
      if (openTicks == 0) {
        openTicks = run;
      } else if (openTicks == run) {
        openTicks = 0;
      }
      i += run;
      continue;
    }
    if (openTicks > 0) {
      i++;
      continue;
    }
    if (out.startsWith('**', i) ||
        out.startsWith('~~', i) ||
        out.startsWith('__', i)) {
      final tok = out.substring(i, i + 2);
      if (openMarkers.isNotEmpty && openMarkers.last == tok) {
        openMarkers.removeLast();
      } else if (i + 2 < out.length &&
          !_isAsciiWhitespace(out.codeUnitAt(i + 2))) {
        openMarkers.add(tok);
      }
      i += 2;
      continue;
    }
    if (cu == 0x2A /* * */ ) {
      if (openMarkers.isNotEmpty && openMarkers.last == '*') {
        if (i > 0 && !_isAsciiWhitespace(out.codeUnitAt(i - 1))) {
          openMarkers.removeLast();
        }
      } else if (i + 1 < out.length &&
          !_isAsciiWhitespace(out.codeUnitAt(i + 1))) {
        openMarkers.add('*');
      }
      i++;
      continue;
    }
    i++;
  }

  final buf = StringBuffer(out);
  if (openTicks > 0) {
    buf.write('`' * openTicks);
  } else {
    for (var k = openMarkers.length - 1; k >= 0; k--) {
      // Avoid closing a trailing bare marker with no text after it.
      if (!out.endsWith(openMarkers[k])) {
        buf.write(openMarkers[k]);
      }
    }
  }
  return buf.toString();
}

/// Decodes common HTML named and numeric character references in plain strings.
String decodeHtmlEntities(String input) {
  if (!input.contains('&')) return input;
  final buf = StringBuffer();
  var i = 0;
  while (i < input.length) {
    if (input.codeUnitAt(i) == 0x26) {
      final ent = _tryDecodeEntity(input, i);
      if (ent != null) {
        buf.write(ent.$1);
        i = ent.$2;
        continue;
      }
    }
    buf.writeCharCode(input.codeUnitAt(i));
    i++;
  }
  return buf.toString();
}

sealed class _InlineToken {
  const _InlineToken();
}

final class _NodeToken extends _InlineToken {
  const _NodeToken(this.node);
  final MdInline node;
}

final class _DelimToken extends _InlineToken {
  _DelimToken({
    required this.charCode,
    required this.origLen,
    required this.remaining,
    required this.canOpen,
    required this.canClose,
  });

  final int charCode;
  final int origLen;
  int remaining;
  final bool canOpen;
  final bool canClose;
}

List<MdInline> _resolveDelimiters(List<_InlineToken> tokens) {
  // Resolve closers left-to-right against the nearest compatible opener (CommonMark §6.2).
  final work = List<_InlineToken>.of(tokens);
  var closerIdx = 0;

  while (closerIdx < work.length) {
    final closer = work[closerIdx];
    if (closer is! _DelimToken || !closer.canClose || closer.remaining == 0) {
      closerIdx++;
      continue;
    }

    var openerIdx = -1;
    for (var k = closerIdx - 1; k >= 0; k--) {
      final cand = work[k];
      if (cand is! _DelimToken ||
          cand.charCode != closer.charCode ||
          !cand.canOpen ||
          cand.remaining == 0) {
        continue;
      }
      // CommonMark rule of 3 for delimiters that can both open and close.
      if ((cand.canClose || closer.canOpen) &&
          closer.origLen % 3 != 0 &&
          (cand.origLen + closer.origLen) % 3 == 0) {
        continue;
      }
      if (cand.charCode == 0x7E &&
          (cand.remaining < 2 || closer.remaining < 2)) {
        continue;
      }
      openerIdx = k;
      break;
    }

    if (openerIdx < 0) {
      closerIdx++;
      continue;
    }

    final opener = work[openerIdx] as _DelimToken;
    final useTwo = opener.remaining >= 2 && closer.remaining >= 2;
    final consumed = useTwo ? 2 : 1;
    opener.remaining -= consumed;
    closer.remaining -= consumed;

    // Collect children between opener and closer, turning any unmatched inner delimiters to text.
    final inner = <MdInline>[];
    for (var j = openerIdx + 1; j < closerIdx; j++) {
      final t = work[j];
      if (t is _NodeToken) {
        inner.add(t.node);
      } else if (t is _DelimToken && t.remaining > 0) {
        inner.add(MdText(String.fromCharCode(t.charCode) * t.remaining));
      }
    }

    final wrapped = switch ((opener.charCode, useTwo)) {
      (0x7E, _) => MdStrikethrough(_mergeAdjacentText(inner)),
      (_, true) => MdStrong(_mergeAdjacentText(inner)),
      (_, false) => MdEmphasis(_mergeAdjacentText(inner)),
    };

    // Replace everything strictly between opener and closer with the wrapped node.
    work.replaceRange(openerIdx + 1, closerIdx, <_InlineToken>[
      _NodeToken(wrapped),
    ]);
    closerIdx = openerIdx + 2;
    if (closer.remaining == 0) {
      closerIdx++;
    }
  }

  final result = <MdInline>[];
  for (final t in work) {
    if (t is _NodeToken) {
      result.add(t.node);
    } else if (t is _DelimToken && t.remaining > 0) {
      result.add(MdText(String.fromCharCode(t.charCode) * t.remaining));
    }
  }
  return _mergeAdjacentText(result);
}

List<MdInline> _mergeAdjacentText(List<MdInline> nodes) {
  if (nodes.length <= 1) return nodes;
  final out = <MdInline>[];
  StringBuffer? pending;
  for (final n in nodes) {
    if (n is MdText) {
      (pending ??= StringBuffer()).write(n.text);
    } else {
      if (pending != null) {
        out.add(MdText(pending.toString()));
        pending = null;
      }
      out.add(n);
    }
  }
  if (pending != null) {
    out.add(MdText(pending.toString()));
  }
  return out;
}
