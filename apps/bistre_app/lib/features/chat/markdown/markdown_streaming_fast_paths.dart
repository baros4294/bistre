import 'dart:math' as math;
import 'dart:ui' show TextAlign, TextDirection;

import '../feed/content_direction.dart';
import 'markdown_block_parser.dart';
import 'markdown_inline_parser.dart';

final RegExp _reIncompleteAngle = RegExp(
  r'<(?:[A-Za-z!/][^>\n]*|(?:https?://|mailto:)[^>\s]*|)$',
);
final RegExp _reCurrencyStart = RegExp(
  r'^\d+(?:[.,]\d+)*[kKmMbBtT%]?(?:$|[.,;:!?)~`"\]>]|(?:\*+|_+)(?=$|\s|[.,;:!?)~`"\]>])|-(?=\s*\$)|\s+(?!(?:\\[A-Za-z]|[+=<>^_{]|-[^\$])))',
);
final RegExp _reUnicodeAlnum = RegExp(r'[\p{L}\p{N}]', unicode: true);
final RegExp _reTrailingWs = RegExp(r'[ \t\n\r]+$');
final RegExp _rePendingTablePartialSep = RegExp(
  r'^\s*\|?[\s:|=-]*\|[\s:|=-]*$',
);
final RegExp _rePendingRefDefLine = RegExp(r'^[ ]{0,3}\[[^\^\]]+\]:[ \t]*$');
final RegExp _reTrueRefDef = RegExp(r'(?:^|\n)[ ]{0,3}\[([^\^\]]+)\]:[ \t]*\S');
final RegExp _reTopListItem = RegExp(r'^(?:[-*+]|\d+[.)])[ \t]+');
final RegExp _reBlankQuoteLine = RegExp(r'^[ ]{0,3}>[ \t]*$');

bool _isAsciiWs(int cu) => cu == 0x20 || cu == 0x09 || cu == 0x0A || cu == 0x0D;
bool _isAsciiAlpha(int cu) =>
    (cu >= 0x41 && cu <= 0x5A) || (cu >= 0x61 && cu <= 0x7A);
bool _isAsciiAlnum(int cu) => _isAsciiAlpha(cu) || (cu >= 0x30 && cu <= 0x39);

bool _isWordChar(String ch) {
  if (ch.isEmpty) return false;
  final cu = ch.codeUnitAt(0);
  if (_isAsciiAlnum(cu) || cu == 0x5F) return true;
  return cu >= 0xC0 && _reUnicodeAlnum.hasMatch(ch);
}

bool _isAlnumChar(String ch) {
  if (ch.isEmpty) return false;
  final cu = ch.codeUnitAt(0);
  if (_isAsciiAlnum(cu)) return true;
  return cu >= 0xC0 && _reUnicodeAlnum.hasMatch(ch);
}

final class _InlineScanState {
  _InlineScanState(this.out);

  String out;
  int openTicks = 0;
  int tickStart = -1;
  String? openMath;
  int mathStart = -1;
  List<(String, int)> openMarkers = <(String, int)>[];
  final List<(int, int)> openBrackets = <(int, int)>[];
  int lastProtectedEnd = 0;
  (int, int, int)? incompleteLinkSpan;
}

int _scanEmphasis(_InlineScanState st, String ch, int i, int n) {
  final out = st.out;
  var runLen = 1;
  while (i + runLen < n && out[i + runLen] == ch && runLen < 3) {
    runLen++;
  }
  final prevCh = i > 0 ? out[i - 1] : ' ';
  final nextCh = i + runLen < n ? out[i + runLen] : ' ';
  final beforeWs = _isAsciiWs(prevCh.codeUnitAt(0));
  final afterWs = _isAsciiWs(nextCh.codeUnitAt(0));
  final beforePunct = !beforeWs && !_isWordChar(prevCh);
  final afterPunct = !afterWs && !_isWordChar(nextCh);
  final leftFlank = !afterWs && (!afterPunct || beforeWs || beforePunct);
  final rightFlank = !beforeWs && (!beforePunct || afterWs || afterPunct);

  bool canOpen;
  bool canClose;
  if (ch == '_') {
    canOpen = leftFlank && (!rightFlank || beforePunct);
    canClose = rightFlank && (!leftFlank || afterPunct);
    if (i + runLen == n && !_isWordChar(prevCh) && !canClose) canOpen = true;
  } else {
    canOpen = leftFlank || (i + runLen == n && !rightFlank);
    canClose = rightFlank;
  }

  if (canClose && st.openMarkers.isNotEmpty) {
    var rem = runLen;
    var curI = i;
    var closedAny = false;
    while (rem > 0) {
      var matchK = -1;
      for (var k = st.openMarkers.length - 1; k >= 0; k--) {
        final mStr = st.openMarkers[k].$1;
        if (mStr[0] == ch) {
          final mL = mStr.length;
          if (mL == rem ||
              rem == 3 ||
              mL == 3 ||
              (i + runLen == n && rem < mL)) {
            matchK = k;
            break;
          }
        }
      }
      if (matchK < 0) break;
      closedAny = true;
      final (mStr, mPos) = st.openMarkers[matchK];
      final mL = mStr.length;
      st.openMarkers.removeRange(matchK + 1, st.openMarkers.length);
      if (i + runLen == n && rem < mL && mL == 2) {
        curI += rem;
        rem = 0;
      } else if (mL <= rem) {
        st.openMarkers.removeLast();
        rem -= mL;
        curI += mL;
      } else {
        st.openMarkers[st.openMarkers.length - 1] = (ch * (mL - rem), mPos);
        curI += rem;
        rem = 0;
      }
    }
    if (closedAny) {
      if (rem > 0 && canOpen) {
        st.openMarkers.add((ch * rem, curI));
        curI += rem;
      }
      return curI;
    }
  }
  if (canOpen) st.openMarkers.add((ch * runLen, i));
  return i + runLen;
}

void _scanInlineTail(_InlineScanState st) {
  var i = 0;
  var n = st.out.length;
  while (i < n) {
    final out = st.out;
    final ch = out[i];
    if (st.openTicks > 0) {
      if (ch == '`') {
        var run = 0;
        while (i + run < n && out.codeUnitAt(i + run) == 0x60) {
          run++;
        }
        if (run == st.openTicks) {
          st.openTicks = 0;
          st.tickStart = -1;
          st.lastProtectedEnd = i + run;
        }
        i += run;
      } else {
        i++;
      }
      continue;
    }
    if (st.openMath != null) {
      if (ch == r'\' && i + 1 < n) {
        final nxt = out[i + 1];
        if ((st.openMath == r'\(' && nxt == ')') ||
            (st.openMath == r'\[' && nxt == ']')) {
          st.openMath = null;
          st.mathStart = -1;
          i += 2;
          st.lastProtectedEnd = i;
          continue;
        }
        i += 2;
        continue;
      }
      if (st.openMath == r'$$' && i + 1 < n && out.startsWith(r'$$', i)) {
        st.openMath = null;
        st.mathStart = -1;
        i += 2;
        st.lastProtectedEnd = i;
        continue;
      }
      if (st.openMath == r'$' && ch == r'$') {
        st.openMath = null;
        st.mathStart = -1;
        i += 1;
        st.lastProtectedEnd = i;
        continue;
      }
      i++;
      continue;
    }
    if (ch == '\n') {
      st.openBrackets.clear();
      i++;
      continue;
    }
    if (ch == r'\') {
      if (i + 1 < n) {
        final nxt = out[i + 1];
        if (nxt == '(' || nxt == '[') {
          st.openMath = nxt == '(' ? r'\(' : r'\[';
          st.mathStart = i;
        }
        i += 2;
        continue;
      }
      st.out = out.substring(0, n - 1);
      n--;
      break;
    }
    if (ch == '`') {
      var run = 0;
      while (i + run < n && out.codeUnitAt(i + run) == 0x60) {
        run++;
      }
      st.openTicks = run;
      st.tickStart = i;
      i += run;
      continue;
    }
    if (ch == r'$') {
      if (i + 1 < n && out.startsWith(r'$$', i)) {
        st.openMath = r'$$';
        st.mathStart = i;
        i += 2;
        continue;
      }
      final prevAlnum = i > 0 && _isAlnumChar(out[i - 1]);
      final rest = out.substring(i + 1);
      if (!prevAlnum &&
          rest.isNotEmpty &&
          !_isAsciiWs(rest.codeUnitAt(0)) &&
          !_reCurrencyStart.hasMatch(rest)) {
        st.openMath = r'$';
        st.mathStart = i;
      }
      i++;
      continue;
    }
    if (ch == '!' && i + 1 < n && out[i + 1] == '[') {
      st.openBrackets.add((i, i + 2));
      i += 2;
      continue;
    }
    if (ch == '[') {
      st.openBrackets.add((i, i + 1));
      i++;
      continue;
    }
    if (ch == ']' && st.openBrackets.isNotEmpty) {
      final (bStart, labelStart) = st.openBrackets.removeLast();
      if (i + 1 < n && out[i + 1] == '(') {
        var j = i + 2;
        var parenDepth = 1;
        while (j < n && out[j] != '\n' && parenDepth > 0) {
          if (out[j] == r'\') {
            j += 2;
            continue;
          }
          if (out[j] == '(') {
            parenDepth++;
          } else if (out[j] == ')') {
            parenDepth--;
          }
          j++;
        }
        if (parenDepth == 0) {
          while (st.openMarkers.isNotEmpty &&
              st.openMarkers.last.$2 >= labelStart) {
            st.openMarkers.removeLast();
          }
          i = j;
          st.lastProtectedEnd = i;
          continue;
        }
        if (j >= n) {
          st.incompleteLinkSpan = (bStart, labelStart, i);
          break;
        }
      } else if (i + 1 < n && out[i + 1] == '[') {
        final endIdx = out.indexOf(']', i + 2);
        final nlIdx = out.indexOf('\n', i + 2);
        if (endIdx != -1 && (nlIdx == -1 || endIdx < nlIdx)) {
          while (st.openMarkers.isNotEmpty &&
              st.openMarkers.last.$2 >= labelStart) {
            st.openMarkers.removeLast();
          }
          i = endIdx + 1;
          st.lastProtectedEnd = i;
          continue;
        }
        if (nlIdx == -1) {
          st.incompleteLinkSpan = (bStart, labelStart, i);
          break;
        }
      } else if (i + 1 == n) {
        if (!(bStart > 0 && out[bStart] == '[' && out[bStart - 1] == ']')) {
          st.incompleteLinkSpan = (bStart, labelStart, i);
          break;
        }
      }
      i++;
      continue;
    }
    if (ch == '<' && i + 1 < n) {
      final nxtCu = out.codeUnitAt(i + 1);
      if (_isAsciiAlpha(nxtCu) || nxtCu == 0x21 || nxtCu == 0x2F) {
        final endIdx = out.indexOf('>', i + 2);
        final nlIdx = out.indexOf('\n', i + 2);
        if (endIdx != -1 && (nlIdx == -1 || endIdx < nlIdx)) {
          i = endIdx + 1;
          st.lastProtectedEnd = i;
          continue;
        }
        if (nlIdx == -1) break;
      }
    }
    if (ch == '~' && i + 1 < n && out[i + 1] == '~') {
      final canCloseTilde = i > 0 && !_isAsciiWs(out.codeUnitAt(i - 1));
      var matchedTilde = -1;
      if (canCloseTilde) {
        for (var k = st.openMarkers.length - 1; k >= 0; k--) {
          if (st.openMarkers[k].$1 == '~~') {
            matchedTilde = k;
            break;
          }
        }
      }
      if (matchedTilde >= 0) {
        st.openMarkers.removeRange(matchedTilde, st.openMarkers.length);
        i += 2;
        continue;
      }
      if (i + 2 >= n || !_isAsciiWs(out.codeUnitAt(i + 2))) {
        st.openMarkers.add(('~~', i));
        i += 2;
        continue;
      }
    }
    if (ch == '*' || ch == '_') {
      i = _scanEmphasis(st, ch, i, n);
      continue;
    }
    i++;
  }
}

void _stripOpenBracket(_InlineScanState st, int bStart, int labelStart) {
  final bLen = labelStart - bStart;
  st.out = st.out.substring(0, bStart) + st.out.substring(labelStart);
  if (bStart < st.lastProtectedEnd) {
    st.lastProtectedEnd = math.max(bStart, st.lastProtectedEnd - bLen);
  }
  st.openMarkers = [
    for (final (m, p) in st.openMarkers) (m, p >= labelStart ? p - bLen : p),
  ];
}

/// Stabilizes an in-flight streaming Markdown inline fragment so half-typed
/// emphasis, strikethrough, inline code, math, links/images, and HTML tags
/// never flash raw syntax characters to the user.
String stabilizeStreamingTailImpl(String text) {
  if (text.isEmpty) return text;
  final st = _InlineScanState(text);
  _scanInlineTail(st);

  if (st.openTicks > 0) {
    if (st.tickStart + st.openTicks == st.out.length) {
      st.out = st.out.substring(0, st.tickStart);
      st.openTicks = 0;
    } else {
      var trailingTicks = 0;
      while (trailingTicks < st.openTicks &&
          st.out.length - 1 - trailingTicks >= st.tickStart + st.openTicks &&
          st.out.codeUnitAt(st.out.length - 1 - trailingTicks) == 0x60) {
        trailingTicks++;
      }
      if (trailingTicks > 0) {
        st.out = st.out.substring(0, st.out.length - trailingTicks);
      }
      if (st.tickStart + st.openTicks == st.out.length) {
        st.out = st.out.substring(0, st.tickStart);
        st.openTicks = 0;
      } else {
        st.out = st.out + ('`' * st.openTicks);
      }
    }
    if (st.openBrackets.isNotEmpty) {
      final (bStart, labelStart) = st.openBrackets.last;
      if (bStart < st.tickStart) {
        _stripOpenBracket(st, bStart, labelStart);
        st.openBrackets.clear();
      }
    }
  } else if (st.openMath != null) {
    if (st.openMath == r'$$' &&
        st.out.endsWith(r'$') &&
        !st.out.endsWith(r'\$') &&
        st.out.length > st.mathStart + 2) {
      st.out = st.out.substring(0, st.out.length - 1);
    }
    if (st.out.endsWith(r'\') && !st.out.endsWith(r'\\')) {
      st.out = st.out.substring(0, st.out.length - 1);
    }
    final inner = st.out.substring(st.mathStart + st.openMath!.length);
    if (inner.trim().isEmpty) {
      st.out = st.out.substring(0, st.mathStart);
      st.openMath = null;
    } else {
      if (st.openMath == r'$') {
        st.out = st.out.replaceFirst(_reTrailingWs, '');
      }
      const closeMap = <String, String>{
        r'$': r'$',
        r'$$': r'$$',
        r'\(': r'\)',
        r'\[': r'\]',
      };
      st.out = st.out + closeMap[st.openMath!]!;
    }
    if (st.openBrackets.isNotEmpty) {
      final (bStart, labelStart) = st.openBrackets.last;
      if (bStart < st.mathStart) {
        _stripOpenBracket(st, bStart, labelStart);
        st.openBrackets.clear();
      }
    }
  }

  if (st.openTicks == 0 && st.openMath == null) {
    if (st.out.endsWith(r'$') &&
        !st.out.endsWith(r'\$') &&
        st.out.length > st.lastProtectedEnd) {
      if (st.out.endsWith(r'$$') && st.out.length - 2 >= st.lastProtectedEnd) {
        st.out = st.out.substring(0, st.out.length - 2);
      } else {
        st.out = st.out.substring(0, st.out.length - 1);
      }
    }
    if (st.incompleteLinkSpan != null) {
      final (bStart, labelStart, labelEnd) = st.incompleteLinkSpan!;
      final bLen = labelStart - bStart;
      st.out =
          st.out.substring(0, bStart) + st.out.substring(labelStart, labelEnd);
      if (bStart < st.lastProtectedEnd) {
        st.lastProtectedEnd = math.max(
          bStart,
          math.min(st.lastProtectedEnd, labelEnd) - bLen,
        );
      }
      st.openMarkers = [
        for (final (m, p) in st.openMarkers)
          if (p < labelEnd) (m, p >= labelStart ? p - bLen : p),
      ];
    }
    while (st.openBrackets.isNotEmpty) {
      final (bStart, labelStart) = st.openBrackets.removeLast();
      if (bStart <= st.out.length) {
        _stripOpenBracket(st, bStart, labelStart);
      }
    }
    if (st.lastProtectedEnd < st.out.length) {
      final tailUnprotected = st.out
          .substring(st.lastProtectedEnd)
          .replaceFirst(_reIncompleteAngle, '');
      st.out = st.out.substring(0, st.lastProtectedEnd) + tailUnprotected;
    }
    if (st.out.length > st.lastProtectedEnd &&
        st.out.endsWith('~') &&
        !st.out.endsWith('~~') &&
        !st.out.endsWith(r'\~') &&
        (st.openMarkers.isEmpty || st.openMarkers.last.$1 != '~~')) {
      st.out = st.out.substring(0, st.out.length - 1);
    }
  }

  var base = st.out;
  final closingParts = <String>[];
  for (var k = st.openMarkers.length - 1; k >= 0; k--) {
    final (marker, pos) = st.openMarkers[k];
    if (pos >= base.length) continue;
    final mCh = marker[0];
    final mLen = marker.length;
    while (base.length > pos + mLen &&
        _isAsciiWs(base.codeUnitAt(base.length - 1))) {
      base = base.substring(0, base.length - 1);
    }
    if (closingParts.isEmpty) {
      var partialRun = 0;
      while (partialRun < mLen &&
          base.length - 1 - partialRun >= pos + mLen &&
          base[base.length - 1 - partialRun] == mCh) {
        partialRun++;
      }
      if (partialRun > 0 && partialRun < mLen) {
        base = base.substring(0, base.length - partialRun);
        while (base.length > pos + mLen &&
            _isAsciiWs(base.codeUnitAt(base.length - 1))) {
          base = base.substring(0, base.length - 1);
        }
      }
    }
    if (base.endsWith(marker) && pos + mLen == base.length) {
      base = base.substring(0, pos);
    } else {
      closingParts.add(marker);
    }
  }
  return closingParts.isEmpty ? base : '$base${closingParts.join()}';
}

// --- Trailing block stabilization & structural identity reconciliation ---

String _stripPendingTableLines(String text) {
  if (!text.contains('|') && !text.contains(']:')) return text;
  final lines = text.split('\n');
  if (_rePendingRefDefLine.hasMatch(lines.last)) {
    return lines.sublist(0, lines.length - 1).join('\n');
  }
  if (!text.contains('|')) return text;
  if (lines.length >= 2) {
    final lastLine = lines.last;
    final prevLine = lines[lines.length - 2];
    if (prevLine.contains('|') &&
        _rePendingTablePartialSep.hasMatch(lastLine) &&
        (lastLine.contains('-') || prevLine.trim().startsWith('|'))) {
      return lines.sublist(0, lines.length - 2).join('\n');
    }
  }
  if (lines.last.trim().startsWith('|')) {
    if (lines.length >= 2 && lines[lines.length - 2].trim().startsWith('|')) {
      return lines.sublist(0, lines.length - 2).join('\n');
    }
    return lines.sublist(0, lines.length - 1).join('\n');
  }
  return text;
}

String _stripDanglingMathFence(String text) {
  if (!text.contains(r'$$')) return text;
  final lines = text.split('\n');
  if (lines.last.trim() == r'$$' && lines.length >= 2) {
    return lines.sublist(0, lines.length - 1).join('\n');
  }
  return text;
}

MdBlock? _stabilizeSingleBlock(MdBlock block) {
  if (block is MdParagraph) {
    final rawT = block.text;
    final strippedT = rawT.trimLeft();
    if (strippedT.startsWith(r'$$')) {
      var bodyMath = strippedT.substring(2);
      if (bodyMath.endsWith(r'$') && !bodyMath.endsWith(r'$$')) {
        bodyMath = bodyMath.substring(0, bodyMath.length - 1);
      }
      bodyMath = bodyMath.trim();
      if (bodyMath.isEmpty) return null;
      return MdMathBlock(latex: bodyMath, open: true);
    }
    final cleaned = _stripDanglingMathFence(_stripPendingTableLines(rawT));
    if (cleaned.trim().isEmpty) return null;
    final stable = stabilizeStreamingTail(cleaned);
    if (stable.trim().isEmpty) return null;
    if (stable == rawT) return block;
    return MdParagraph(text: stable);
  }
  if (block is MdHeading) {
    final stable = stabilizeStreamingTail(block.text);
    return stable == block.text
        ? block
        : MdHeading(level: block.level, text: stable);
  }
  if (block is MdQuote) {
    if (block.blocks.isEmpty) return block;
    final inner = stabilizeTrailingBlocks(block.blocks);
    if (identical(inner, block.blocks)) return block;
    return MdQuote(blocks: inner, calloutKind: block.calloutKind);
  }
  if (block is MdList) {
    if (block.items.isEmpty) return block;
    final lastItem = block.items.last;
    final newBlocks = stabilizeTrailingBlocks(lastItem.blocks);
    if (identical(newBlocks, lastItem.blocks)) return block;
    return MdList(
      ordered: block.ordered,
      start: block.start,
      tight: block.tight,
      items: <MdListItem>[
        ...block.items.sublist(0, block.items.length - 1),
        MdListItem(
          marker: lastItem.marker,
          blocks: newBlocks,
          checked: lastItem.checked,
        ),
      ],
    );
  }
  if (block is MdTable) {
    if (block.rows.isEmpty) return block;
    final lastRow = block.rows.last;
    final newRow = <String>[
      for (final cell in lastRow) stabilizeStreamingTail(cell),
    ];
    if (_stringListEqual(newRow, lastRow)) return block;
    return MdTable(
      headers: block.headers,
      alignments: block.alignments,
      rows: <List<String>>[
        ...block.rows.sublist(0, block.rows.length - 1),
        newRow,
      ],
      rawMarkdown: block.rawMarkdown,
    );
  }
  if (block is MdDetails) {
    final summaryStable = stabilizeStreamingTail(block.summary);
    final bodyStable = block.blocks.isNotEmpty
        ? stabilizeTrailingBlocks(block.blocks)
        : block.blocks;
    if (summaryStable == block.summary && identical(bodyStable, block.blocks)) {
      return block;
    }
    return MdDetails(summary: summaryStable, blocks: bodyStable);
  }
  return block;
}

List<MdBlock> stabilizeTrailingBlocks(List<MdBlock> blocks) {
  if (blocks.isEmpty) return blocks;
  final last = blocks.last;
  final stabilized = _stabilizeSingleBlock(last);
  if (stabilized == null) {
    return blocks.length > 1
        ? blocks.sublist(0, blocks.length - 1)
        : const <MdBlock>[MdParagraph(text: '')];
  }
  if (identical(stabilized, last)) return blocks;
  return <MdBlock>[...blocks.sublist(0, blocks.length - 1), stabilized];
}

bool _stringListEqual(List<String> a, List<String> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

bool _alignListEqual(List<TextAlign> a, List<TextAlign> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

bool _refsMapEqual(Map<String, MdLinkDef> a, Map<String, MdLinkDef> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (final e in a.entries) {
    final other = b[e.key];
    if (other == null ||
        other.url != e.value.url ||
        other.title != e.value.title) {
      return false;
    }
  }
  return true;
}

bool mdListItemStructEqual(MdListItem a, MdListItem b) {
  if (identical(a, b)) return true;
  if (a.marker != b.marker || a.checked != b.checked) return false;
  return mdBlockListStructEqual(a.blocks, b.blocks);
}

bool mdBlockListStructEqual(List<MdBlock> a, List<MdBlock> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (!mdBlockStructEqual(a[i], b[i])) return false;
  }
  return true;
}

bool mdBlockStructEqual(MdBlock a, MdBlock b) {
  if (identical(a, b)) return true;
  if (a.runtimeType != b.runtimeType) return false;
  return switch (a) {
    MdRule() => true,
    MdParagraph() => a.text == (b as MdParagraph).text,
    MdHeading() => a.level == (b as MdHeading).level && a.text == b.text,
    MdMathBlock() => a.latex == (b as MdMathBlock).latex && a.open == b.open,
    MdCodeBlock() => () {
      final o = b as MdCodeBlock;
      return a.language == o.language &&
          a.info == o.info &&
          a.code == o.code &&
          a.open == o.open &&
          a.fenceChar == o.fenceChar &&
          a.fenceLen == o.fenceLen;
    }(),
    MdQuote() => () {
      final o = b as MdQuote;
      return a.calloutKind == o.calloutKind &&
          mdBlockListStructEqual(a.blocks, o.blocks);
    }(),
    MdDetails() => () {
      final o = b as MdDetails;
      return a.summary == o.summary &&
          mdBlockListStructEqual(a.blocks, o.blocks);
    }(),
    MdList() => () {
      final o = b as MdList;
      if (a.ordered != o.ordered ||
          a.start != o.start ||
          a.tight != o.tight ||
          a.items.length != o.items.length) {
        return false;
      }
      for (var i = 0; i < a.items.length; i++) {
        if (!mdListItemStructEqual(a.items[i], o.items[i])) return false;
      }
      return true;
    }(),
    MdTable() => () {
      final o = b as MdTable;
      if (!_stringListEqual(a.headers, o.headers) ||
          !_alignListEqual(a.alignments, o.alignments) ||
          a.rows.length != o.rows.length) {
        return false;
      }
      for (var i = 0; i < a.rows.length; i++) {
        if (!_stringListEqual(a.rows[i], o.rows[i])) return false;
      }
      return true;
    }(),
  };
}

MdBlock _reconcileBlockIdentity(MdBlock prevBlock, MdBlock newBlock) {
  if (identical(prevBlock, newBlock)) return prevBlock;
  if (prevBlock.runtimeType != newBlock.runtimeType) return newBlock;
  if (mdBlockStructEqual(prevBlock, newBlock)) return prevBlock;

  if (prevBlock is MdList &&
      newBlock is MdList &&
      prevBlock.ordered == newBlock.ordered &&
      prevBlock.start == newBlock.start &&
      prevBlock.tight == newBlock.tight) {
    final m = math.min(prevBlock.items.length, newBlock.items.length);
    return MdList(
      ordered: newBlock.ordered,
      start: newBlock.start,
      tight: newBlock.tight,
      items: <MdListItem>[
        for (var idx = 0; idx < m; idx++)
          mdListItemStructEqual(prevBlock.items[idx], newBlock.items[idx])
              ? prevBlock.items[idx]
              : newBlock.items[idx],
        for (var idx = m; idx < newBlock.items.length; idx++)
          newBlock.items[idx],
      ],
    );
  }
  if (prevBlock is MdTable &&
      newBlock is MdTable &&
      _stringListEqual(prevBlock.headers, newBlock.headers) &&
      _alignListEqual(prevBlock.alignments, newBlock.alignments)) {
    final m = math.min(prevBlock.rows.length, newBlock.rows.length);
    return MdTable(
      headers: prevBlock.headers,
      alignments: prevBlock.alignments,
      rows: <List<String>>[
        for (var idx = 0; idx < m; idx++)
          _stringListEqual(prevBlock.rows[idx], newBlock.rows[idx])
              ? prevBlock.rows[idx]
              : newBlock.rows[idx],
        for (var idx = m; idx < newBlock.rows.length; idx++) newBlock.rows[idx],
      ],
      rawMarkdown: newBlock.rawMarkdown,
    );
  }
  if (prevBlock is MdQuote && newBlock is MdQuote) {
    return MdQuote(
      blocks: reconcileMarkdownBlocks(prevBlock.blocks, newBlock.blocks),
      calloutKind: newBlock.calloutKind,
    );
  }
  return newBlock;
}

List<MdBlock> reconcileMarkdownBlocks(
  List<MdBlock> prevBlocks,
  List<MdBlock> newBlocks,
) {
  if (prevBlocks.isEmpty || newBlocks.isEmpty) return newBlocks;
  final m = math.min(prevBlocks.length, newBlocks.length);
  final out = <MdBlock>[];
  var allSame = prevBlocks.length == newBlocks.length;
  for (var i = 0; i < m; i++) {
    final rb = _reconcileBlockIdentity(prevBlocks[i], newBlocks[i]);
    out.add(rb);
    if (!identical(rb, prevBlocks[i])) allSame = false;
  }
  for (var i = m; i < newBlocks.length; i++) {
    out.add(newBlocks[i]);
    allSame = false;
  }
  return allSame ? prevBlocks : out;
}

(int, int) safeAdvanceMarkdownSplit(
  String tailSlice,
  int tailParsedOffset,
  int tailParsedCount,
  List<MdBlock> tailBlocks,
) {
  if (tailParsedOffset <= 0 ||
      tailParsedOffset >= tailSlice.length ||
      tailParsedCount <= 0 ||
      tailParsedCount >= tailBlocks.length) {
    return (0, 0);
  }
  final lastFrozen = tailBlocks[tailParsedCount - 1];
  if (lastFrozen is MdCodeBlock && lastFrozen.open) return (0, 0);
  final boundaryPrefix = tailSlice.substring(0, tailParsedOffset);
  if (!boundaryPrefix.endsWith('\n')) return (0, 0);
  if (boundaryPrefix.contains('<details') ||
      boundaryPrefix.contains('<DETAILS') ||
      lastFrozen is MdDetails) {
    final low = boundaryPrefix.toLowerCase();
    if ('<details'.allMatches(low).length >
        '</details>'.allMatches(low).length) {
      return (0, 0);
    }
  }
  if (r'$$'.allMatches(boundaryPrefix).length.isOdd) return (0, 0);
  final prevNl = boundaryPrefix.lastIndexOf('\n', boundaryPrefix.length - 2);
  final hasBlankLine = prevNl < 0
      ? boundaryPrefix.trim().isEmpty
      : boundaryPrefix
            .substring(prevNl + 1, boundaryPrefix.length - 1)
            .trim()
            .isEmpty;
  if (!hasBlankLine &&
      lastFrozen is! MdHeading &&
      lastFrozen is! MdRule &&
      lastFrozen is! MdCodeBlock &&
      lastFrozen is! MdMathBlock) {
    return (0, 0);
  }
  final rest = tailSlice.substring(tailParsedOffset);
  if (rest.trim().isEmpty) return (0, 0);
  if (lastFrozen is MdList) {
    final ch0 = rest.codeUnitAt(0);
    if (_isAsciiWs(ch0) ||
        ch0 == 0x2D ||
        ch0 == 0x2A ||
        ch0 == 0x2B ||
        (ch0 >= 0x30 && ch0 <= 0x39)) {
      return (0, 0);
    }
  }
  return (tailParsedOffset, tailParsedCount);
}

// --- Streaming document records & 4 incremental container fast paths ---

final class ParsedMarkdownDoc {
  const ParsedMarkdownDoc(this.blocks, this.refs, this.direction, this.hasMath);
  final List<MdBlock> blocks;
  final Map<String, MdLinkDef> refs;
  final TextDirection? direction;
  final bool hasMath;
}

final class ProseStreamMemo {
  const ProseStreamMemo(
    this.source,
    this.doc,
    this.splitOffset,
    this.prefixCount,
    this.prefixRefs, {
    this.tableHeaderStub = '',
    this.tableFrozenOffset = 0,
    this.tableFrozenCount = 0,
    this.listFrozenOffset = 0,
    this.listFrozenCount = 0,
    this.quoteFrozenOffset = 0,
    this.quoteFrozenCount = 0,
    this.paraFastEligible = false,
  });

  final String source;
  final ParsedMarkdownDoc doc;
  final int splitOffset;
  final int prefixCount;
  final Map<String, MdLinkDef> prefixRefs;
  final String tableHeaderStub;
  final int tableFrozenOffset;
  final int tableFrozenCount;
  final int listFrozenOffset;
  final int listFrozenCount;
  final int quoteFrozenOffset;
  final int quoteFrozenCount;
  final bool paraFastEligible;
}

bool _containsMath(String source, int start) =>
    source.contains(r'$', start) ||
    source.contains(r'\(', start) ||
    source.contains(r'\[', start);

/// Attempts the 4 O(tail) container fast paths before general tail parsing.
(ParsedMarkdownDoc, ProseStreamMemo)? tryFastPathProseStream(
  String source,
  ProseStreamMemo memo,
) {
  final delta = source.substring(memo.source.length);
  if (delta.isEmpty) return (memo.doc, memo);

  // Fast Path 1: O(1) mid-line leaf MdParagraph append.
  if (memo.paraFastEligible &&
      !delta.contains('\n') &&
      !delta.contains('|') &&
      !delta.contains('<') &&
      !delta.contains(r'$') &&
      !_isAsciiWs(delta.codeUnitAt(delta.length - 1)) &&
      memo.doc.blocks.isNotEmpty &&
      memo.doc.blocks.last is MdParagraph) {
    final prevP = memo.doc.blocks.last as MdParagraph;
    final blocks = <MdBlock>[
      ...memo.doc.blocks.sublist(0, memo.doc.blocks.length - 1),
      MdParagraph(text: prevP.text + delta),
    ];
    final hasMath =
        memo.doc.hasMath ||
        _containsMath(source, math.max(0, memo.source.length - 2));
    final dir = memo.doc.direction ?? contentDirection(delta);
    final doc = ParsedMarkdownDoc(blocks, memo.doc.refs, dir, hasMath);
    return (
      doc,
      ProseStreamMemo(
        source,
        doc,
        memo.splitOffset,
        memo.prefixCount,
        memo.prefixRefs,
        paraFastEligible: true,
      ),
    );
  }

  // Fast Path 2: Incremental GFM Table row freezing.
  if (memo.tableHeaderStub.isNotEmpty &&
      memo.tableFrozenOffset > memo.splitOffset &&
      memo.doc.blocks.length == memo.prefixCount + 1 &&
      memo.doc.blocks.last is MdTable) {
    final activeTail = source.substring(memo.tableFrozenOffset);
    final lines = activeTail.split('\n');
    final nonEmpty = [
      for (final l in lines)
        if (l.trim().isNotEmpty) l,
    ];
    if (nonEmpty.isNotEmpty &&
        nonEmpty.every((l) => l.trimLeft().startsWith('|'))) {
      final tp = parseMarkdownBlocksWithBoundary(
        memo.tableHeaderStub + activeTail,
        inheritedRefs: memo.prefixRefs,
      );
      if (_refsMapEqual(tp.refs, memo.doc.refs) &&
          tp.blocks.length == 1 &&
          tp.blocks.first is MdTable) {
        final prevTbl = memo.doc.blocks.last as MdTable;
        final parsedTbl = tp.blocks.first as MdTable;
        final frozenRows = prevTbl.rows.sublist(0, memo.tableFrozenCount);
        final oldTailRows = prevTbl.rows.sublist(memo.tableFrozenCount);
        final m = math.min(oldTailRows.length, parsedTbl.rows.length);
        final reusedTail = <List<String>>[
          for (var k = 0; k < m; k++)
            _stringListEqual(oldTailRows[k], parsedTbl.rows[k])
                ? oldTailRows[k]
                : parsedTbl.rows[k],
          for (var k = m; k < parsedTbl.rows.length; k++) parsedTbl.rows[k],
        ];
        final combined = <List<String>>[...frozenRows, ...reusedTail];
        final tbl = MdTable(
          headers: prevTbl.headers,
          alignments: prevTbl.alignments,
          rows: combined,
          rawMarkdown: source.substring(memo.splitOffset).trimRight(),
        );
        final blocks = <MdBlock>[
          ...memo.doc.blocks.sublist(0, memo.prefixCount),
          tbl,
        ];
        final hasMath =
            memo.doc.hasMath ||
            _containsMath(source, math.max(0, memo.source.length - 2));
        final doc = ParsedMarkdownDoc(
          blocks,
          memo.doc.refs,
          memo.doc.direction ?? contentDirection(delta),
          hasMath,
        );
        var nextOff = memo.tableFrozenOffset;
        var nextCnt = memo.tableFrozenCount;
        if (reusedTail.length >= 2 && nonEmpty.length == reusedTail.length) {
          final lastNl = activeTail.lastIndexOf('\n');
          if (lastNl >= 0 &&
              activeTail.substring(lastNl + 1).trim().isNotEmpty) {
            nextOff = memo.tableFrozenOffset + lastNl + 1;
            nextCnt = combined.length - 1;
          }
        }
        return (
          doc,
          ProseStreamMemo(
            source,
            doc,
            memo.splitOffset,
            memo.prefixCount,
            memo.prefixRefs,
            tableHeaderStub: memo.tableHeaderStub,
            tableFrozenOffset: nextOff,
            tableFrozenCount: nextCnt,
          ),
        );
      }
    }
  }

  // Fast Path 3: Incremental tight MdList item freezing.
  if (memo.listFrozenOffset > memo.splitOffset &&
      memo.listFrozenCount > 0 &&
      memo.doc.blocks.length == memo.prefixCount + 1 &&
      memo.doc.blocks.last is MdList) {
    final activeTail = source.substring(memo.listFrozenOffset);
    if (!activeTail.contains('\n\n') && _reTopListItem.hasMatch(activeTail)) {
      final lp = parseMarkdownBlocksWithBoundary(
        activeTail,
        inheritedRefs: memo.prefixRefs,
      );
      final prevList = memo.doc.blocks.last as MdList;
      if (_refsMapEqual(lp.refs, memo.doc.refs) &&
          lp.blocks.length == 1 &&
          lp.blocks.first is MdList) {
        final parsedList = lp.blocks.first as MdList;
        if (parsedList.ordered == prevList.ordered && parsedList.tight) {
          final frozenItems = prevList.items.sublist(0, memo.listFrozenCount);
          final oldTail = prevList.items.sublist(memo.listFrozenCount);
          final m = math.min(oldTail.length, parsedList.items.length);
          final reusedTail = <MdListItem>[
            for (var k = 0; k < m; k++)
              mdListItemStructEqual(oldTail[k], parsedList.items[k])
                  ? oldTail[k]
                  : parsedList.items[k],
            for (var k = m; k < parsedList.items.length; k++)
              parsedList.items[k],
          ];
          final combined = <MdListItem>[...frozenItems, ...reusedTail];
          final blocks = <MdBlock>[
            ...memo.doc.blocks.sublist(0, memo.prefixCount),
            MdList(
              ordered: prevList.ordered,
              start: prevList.start,
              tight: true,
              items: combined,
            ),
          ];
          final hasMath =
              memo.doc.hasMath ||
              _containsMath(source, math.max(0, memo.source.length - 2));
          final doc = ParsedMarkdownDoc(
            blocks,
            memo.doc.refs,
            memo.doc.direction ?? contentDirection(delta),
            hasMath,
          );
          var nextOff = memo.listFrozenOffset;
          var nextCnt = memo.listFrozenCount;
          final topOffsets = _topLevelListItemOffsets(activeTail);
          if (topOffsets.length >= 2 &&
              topOffsets.length == reusedTail.length) {
            nextOff = memo.listFrozenOffset + topOffsets.last;
            nextCnt = combined.length - 1;
          }
          return (
            doc,
            ProseStreamMemo(
              source,
              doc,
              memo.splitOffset,
              memo.prefixCount,
              memo.prefixRefs,
              listFrozenOffset: nextOff,
              listFrozenCount: nextCnt,
            ),
          );
        }
      }
    }
  }

  // Fast Path 4: Incremental multi-paragraph MdQuote freezing.
  if (memo.quoteFrozenOffset > memo.splitOffset &&
      memo.quoteFrozenCount > 0 &&
      memo.doc.blocks.length == memo.prefixCount + 1 &&
      memo.doc.blocks.last is MdQuote) {
    final activeTail = source.substring(memo.quoteFrozenOffset);
    final lines = activeTail.split('\n');
    final nonEmpty = [
      for (final l in lines)
        if (l.trim().isNotEmpty) l,
    ];
    if (nonEmpty.isNotEmpty &&
        nonEmpty.every((l) => l.trimLeft().startsWith('>'))) {
      final qp = parseMarkdownBlocksWithBoundary(
        activeTail,
        inheritedRefs: memo.prefixRefs,
      );
      final prevQ = memo.doc.blocks.last as MdQuote;
      if (_refsMapEqual(qp.refs, memo.doc.refs) &&
          qp.blocks.length == 1 &&
          qp.blocks.first is MdQuote) {
        final parsedQ = qp.blocks.first as MdQuote;
        if (parsedQ.calloutKind == null) {
          final frozenQ = prevQ.blocks.sublist(0, memo.quoteFrozenCount);
          final oldTailQ = prevQ.blocks.sublist(memo.quoteFrozenCount);
          final reusedQ = reconcileMarkdownBlocks(oldTailQ, parsedQ.blocks);
          final combinedQ = <MdBlock>[...frozenQ, ...reusedQ];
          final blocks = <MdBlock>[
            ...memo.doc.blocks.sublist(0, memo.prefixCount),
            MdQuote(blocks: combinedQ, calloutKind: prevQ.calloutKind),
          ];
          final hasMath =
              memo.doc.hasMath ||
              _containsMath(source, math.max(0, memo.source.length - 2));
          final doc = ParsedMarkdownDoc(
            blocks,
            memo.doc.refs,
            memo.doc.direction ?? contentDirection(delta),
            hasMath,
          );
          var nextOff = memo.quoteFrozenOffset;
          var nextCnt = memo.quoteFrozenCount;
          if (reusedQ.length >= 2 && reusedQ.every((b) => b is MdParagraph)) {
            final sepOff = _lastBlankQuoteBoundaryOffset(activeTail);
            if (sepOff > 0) {
              nextOff = memo.quoteFrozenOffset + sepOff;
              nextCnt = combinedQ.length - 1;
            }
          }
          return (
            doc,
            ProseStreamMemo(
              source,
              doc,
              memo.splitOffset,
              memo.prefixCount,
              memo.prefixRefs,
              quoteFrozenOffset: nextOff,
              quoteFrozenCount: nextCnt,
            ),
          );
        }
      }
    }
  }
  return null;
}

List<int> _topLevelListItemOffsets(String slice) {
  final out = <int>[];
  var offset = 0;
  for (final line in slice.split('\n')) {
    if (_reTopListItem.hasMatch(line)) out.add(offset);
    offset += line.length + 1;
  }
  return out;
}

int _lastBlankQuoteBoundaryOffset(String slice) {
  var offset = 0;
  var lastSep = -1;
  final lines = slice.split('\n');
  for (var i = 0; i < lines.length; i++) {
    final nextOff = offset + lines[i].length + 1;
    if (_reBlankQuoteLine.hasMatch(lines[i]) && i + 1 < lines.length) {
      lastSep = nextOff;
    }
    offset = nextOff;
  }
  return lastSep;
}

/// Computes next-step [ProseStreamMemo] arming the appropriate fast path.
ProseStreamMemo armNextProseMemo({
  required String source,
  required ParsedMarkdownDoc doc,
  required int splitOffset,
  required int prefixCount,
  required Map<String, MdLinkDef> prefixRefs,
}) {
  final tail = source.substring(splitOffset);
  final tailBlocks = doc.blocks.sublist(prefixCount);
  if (tailBlocks.length == 1) {
    final only = tailBlocks.first;
    if (only is MdParagraph &&
        tail.isNotEmpty &&
        !tail.contains('|') &&
        !tail.contains('<') &&
        !tail.contains(r'$') &&
        !_isAsciiWs(tail.codeUnitAt(tail.length - 1))) {
      final lastNl = tail.lastIndexOf('\n');
      final curLine = lastNl >= 0 ? tail.substring(lastNl + 1) : tail;
      if (curLine.isNotEmpty && _isAsciiAlpha(curLine.codeUnitAt(0))) {
        return ProseStreamMemo(
          source,
          doc,
          splitOffset,
          prefixCount,
          prefixRefs,
          paraFastEligible: true,
        );
      }
    }
    if (only is MdTable && only.rows.length >= 2) {
      final lines = tail.split('\n');
      if (lines.length >= 4) {
        final stub = '${lines[0]}\n${lines[1]}\n';
        final lastNl = tail.lastIndexOf('\n');
        if (lastNl > stub.length &&
            tail.substring(lastNl + 1).trimLeft().startsWith('|')) {
          return ProseStreamMemo(
            source,
            doc,
            splitOffset,
            prefixCount,
            prefixRefs,
            tableHeaderStub: stub,
            tableFrozenOffset: splitOffset + lastNl + 1,
            tableFrozenCount: only.rows.length - 1,
          );
        }
      }
    }
    if (only is MdList &&
        only.tight &&
        only.items.length >= 2 &&
        !tail.contains('\n\n')) {
      final topOffsets = _topLevelListItemOffsets(tail);
      if (topOffsets.length == only.items.length) {
        return ProseStreamMemo(
          source,
          doc,
          splitOffset,
          prefixCount,
          prefixRefs,
          listFrozenOffset: splitOffset + topOffsets.last,
          listFrozenCount: only.items.length - 1,
        );
      }
    }
    if (only is MdQuote &&
        only.blocks.length >= 2 &&
        only.blocks.every((b) => b is MdParagraph)) {
      final sepOff = _lastBlankQuoteBoundaryOffset(tail);
      if (sepOff > 0) {
        return ProseStreamMemo(
          source,
          doc,
          splitOffset,
          prefixCount,
          prefixRefs,
          quoteFrozenOffset: splitOffset + sepOff,
          quoteFrozenCount: only.blocks.length - 1,
        );
      }
    }
  }
  return ProseStreamMemo(source, doc, splitOffset, prefixCount, prefixRefs);
}

/// Computes next prefix reference-link definitions without losing ref-defs across splits.
Map<String, MdLinkDef> advancePrefixRefs({
  required String tailSlice,
  required int advOffset,
  required Map<String, MdLinkDef> prevPrefixRefs,
  required Map<String, MdLinkDef> tailParsedRefs,
}) {
  if (_refsMapEqual(tailParsedRefs, prevPrefixRefs) ||
      !_reTrueRefDef.hasMatch(tailSlice.substring(advOffset))) {
    return tailParsedRefs;
  }
  return parseMarkdownBlocksWithBoundary(
    tailSlice.substring(0, advOffset),
    inheritedRefs: prevPrefixRefs,
  ).refs;
}
