/// Pure-Dart CommonMark + GFM inline AST parser with TeX math, currency guards,
/// balanced-parenthesis links, reference links, bare autolinks, escapes, HTML entities,
/// and a CommonMark flanking delimiter stack for arbitrary emphasis nesting.
library;

import 'package:flutter/widgets.dart' show visibleForTesting;

import 'markdown_inline_delimiters.dart';
import 'markdown_inline_helpers.dart';
import 'markdown_streaming.dart';

final RegExp _kCollapseSpaces = RegExp(r'\s+');

/// A reference link definition parsed from `[label]: destination "title"`.
final class MdLinkDef {
  const MdLinkDef({required this.url, this.title});

  final String url;
  final String? title;
}

/// Normalizes a reference link label per CommonMark §4.7.
String normalizeLinkLabel(String raw) =>
    raw.trim().replaceAll(_kCollapseSpaces, ' ').toLowerCase();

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

/// Deterministic step count recorded by the most recent top-level [parseMarkdownInlines] call.
@visibleForTesting
int get debugLastInlineParseWorkSteps => lastInlineParseWorkSteps;

/// Parses [text] into a recursive CommonMark + GFM + TeX inline AST.
List<MdInline> parseMarkdownInlines(
  String text, {
  Map<String, MdLinkDef> refs = const <String, MdLinkDef>{},
  bool renderMath = true,
  int depth = 0,
  MdInlineWorkCounter? work,
}) {
  final counter = work ?? MdInlineWorkCounter();
  if (text.isEmpty) {
    if (depth == 0) recordInlineParseWorkSteps(counter.steps);
    return const <MdInline>[];
  }
  if (depth >= kMaxInlineDepth) {
    counter.steps += text.length;
    if (depth == 0) recordInlineParseWorkSteps(counter.steps);
    return <MdInline>[MdText(text)];
  }

  final memo = MdInlineScanMemo();
  final chain = MdInlineTokenChain();
  final textBuf = StringBuffer();
  final len = text.length;
  var i = 0;

  void flushText() {
    if (textBuf.isNotEmpty) {
      chain.addNode(MdText(textBuf.toString()));
      textBuf.clear();
    }
  }

  while (i < len) {
    counter.steps++;
    final cu = text.codeUnitAt(i);

    // 1. Hard newline (produced by block parser for `  \n`, `\\\n`, or `<br>`).
    if (cu == 0x0A) {
      flushText();
      chain.addNode(const MdLineBreak());
      i++;
      continue;
    }

    // 2. Backslash escape or inline `\(...\)` TeX math.
    if (cu == 0x5C /* \ */ ) {
      if (renderMath &&
          !memo.noCloseParenMath &&
          i + 1 < len &&
          text.codeUnitAt(i + 1) == 0x28 /* ( */ ) {
        final closeIdx = findUnescapedClose(text, i + 2, r'\)', work: counter);
        if (closeIdx < 0) {
          memo.noCloseParenMath = true;
        } else if (closeIdx > i + 2) {
          final inner = text.substring(i + 2, closeIdx).trim();
          if (inner.isNotEmpty) {
            flushText();
            chain.addNode(
              MdInlineMath(latex: inner, raw: text.substring(i, closeIdx + 2)),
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
          chain.addNode(const MdLineBreak());
          i += 2;
          continue;
        }
        if (isAsciiPunctuation(next)) {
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
      final closeStart = findClosingBackticks(
        text,
        i + ticks,
        ticks,
        memo: memo,
        work: counter,
      );
      if (closeStart >= 0) {
        flushText();
        var code = text.substring(i + ticks, closeStart).replaceAll('\n', ' ');
        if (code.length >= 2 &&
            code.startsWith(' ') &&
            code.endsWith(' ') &&
            code.trim().isNotEmpty) {
          code = code.substring(1, code.length - 1);
        }
        chain.addNode(MdCodeSpan(code));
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
        if (!memo.noDoubleDollarClose) {
          final closeIdx = findUnescapedClose(
            text,
            i + 2,
            r'$$',
            work: counter,
          );
          if (closeIdx < 0) {
            memo.noDoubleDollarClose = true;
          } else if (closeIdx > i + 2) {
            final inner = text.substring(i + 2, closeIdx).trim();
            if (inner.isNotEmpty) {
              flushText();
              chain.addNode(
                MdInlineMath(
                  latex: inner,
                  raw: text.substring(i, closeIdx + 2),
                ),
              );
              i = closeIdx + 2;
              continue;
            }
          }
        }
      } else {
        final mathEnd = matchSingleDollarMath(text, i, work: counter);
        if (mathEnd > i + 1) {
          flushText();
          final inner = text.substring(i + 1, mathEnd);
          chain.addNode(
            MdInlineMath(latex: inner, raw: text.substring(i, mathEnd + 1)),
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
      final parsed = tryParseLinkOrImage(
        text,
        i + 1,
        refs,
        depth,
        memo: memo,
        work: counter,
      );
      if (parsed != null) {
        flushText();
        chain.addNode(MdImage(alt: parsed.rawLabel, url: parsed.url));
        i = parsed.nextIndex;
        continue;
      }
    }

    // 6. Inline & reference links (`[label](url "title")`, `[label][ref]`, `[label]`).
    if (cu == 0x5B /* [ */ ) {
      final parsed = tryParseLinkOrImage(
        text,
        i,
        refs,
        depth,
        memo: memo,
        work: counter,
      );
      if (parsed != null) {
        flushText();
        final children = parseMarkdownInlines(
          parsed.rawLabel,
          refs: refs,
          renderMath: renderMath,
          depth: depth + 1,
          work: counter,
        );
        chain.addNode(
          MdLink(
            children: children,
            url: parsed.url,
            raw: text.substring(i, parsed.nextIndex),
            title: parsed.title,
          ),
        );
        i = parsed.nextIndex;
        continue;
      }
    }

    // 7. Inline HTML tags, comments, and angle-bracket autolinks (`<https://...>`).
    if (cu == 0x3C /* < */ ) {
      final html = tryParseAngleConstructLinear(
        text,
        i,
        refs: refs,
        renderMath: renderMath,
        depth: depth,
        memo: memo,
        work: counter,
      );
      if (html != null) {
        flushText();
        if (html.node != null) {
          chain.addNode(html.node!);
        }
        i = html.nextIndex;
        continue;
      }
    }

    // 8. HTML character entities (`&amp;`, `&#39;`, `&#x2013;`).
    if (cu == 0x26 /* & */ ) {
      final ent = tryDecodeEntity(text, i);
      if (ent != null) {
        textBuf.write(ent.$1);
        i = ent.$2;
        continue;
      }
    }

    // 9. Bare GFM autolinks (`https://...` / `http://...`).
    if ((cu == 0x68 || cu == 0x48) &&
        (text.startsWith('https://', i) || text.startsWith('http://', i)) &&
        canStartBareUrl(text, i)) {
      final urlEnd = scanBareUrlEnd(text, i, work: counter);
      if (urlEnd > i + 8) {
        flushText();
        final url = text.substring(i, urlEnd);
        chain.addNode(
          MdLink(children: <MdInline>[MdText(url)], url: url, raw: url),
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
      final prev = prevRune(text, i);
      final next = nextRune(text, i + run);
      final prevWs = prev == null || isUnicodeWhitespace(prev);
      final nextWs = next == null || isUnicodeWhitespace(next);
      final prevPunct = prev != null && isUnicodePunctuation(prev);
      final nextPunct = next != null && isUnicodePunctuation(next);
      final leftFlanking = !nextWs && (!nextPunct || prevWs || prevPunct);
      final rightFlanking = !prevWs && (!prevPunct || nextWs || nextPunct);

      final bool canOpen;
      final bool canClose;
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
        chain.addDelim(
          charCode: cu,
          origLen: run,
          canOpen: canOpen,
          canClose: canClose,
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
  final resolved = resolveInlineDelimiters(chain, counter);
  if (depth == 0) recordInlineParseWorkSteps(counter.steps);
  return resolved;
}

/// Stabilizes unclosed inline syntax at the tail of an actively streaming message so
/// dangling `**`, `*`, `~~`, `` ` ``, `$`, `<tag`, or `[label](partial-url` never flash raw marks.
String stabilizeStreamingTail(String text) => stabilizeStreamingTailImpl(text);

/// Decodes common HTML named and numeric character references in plain strings.
String decodeHtmlEntities(String input) {
  if (!input.contains('&')) return input;
  final buf = StringBuffer();
  var i = 0;
  while (i < input.length) {
    if (input.codeUnitAt(i) == 0x26) {
      final ent = tryDecodeEntity(input, i);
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
