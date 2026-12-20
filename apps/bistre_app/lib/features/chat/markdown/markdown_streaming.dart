import 'dart:ui' show TextDirection;

import 'markdown_block_parser.dart';
import 'markdown_inline_parser.dart';
import 'markdown_streaming_fast_paths.dart';

final RegExp _reCurrencyStart = RegExp(
  r'\d[\d.,]*(?:[kKmMbBtT])?(?:$|[\s,;:\(\)\[\]\-\u2013\u2014]|[/.][A-Za-z])',
);
final RegExp _reMathArith = RegExp(r'\d[\d.,]*\s*[+*/]\s*\d');

/// Cached parsed Markdown AST paired with reference link definitions and direction.
final class ParsedMarkdownDoc {
  const ParsedMarkdownDoc(this.blocks, this.refs, this.direction, this.hasMath);

  final List<MdBlock> blocks;
  final Map<String, MdLinkDef> refs;
  final TextDirection? direction;
  final bool hasMath;
}

/// Prefix-freeze streaming memo backed by [IncrementalMarkdownParser].
final class ProseStreamMemo {
  const ProseStreamMemo(
    this.source,
    this.doc,
    this.parser,
    this.streamId,
    this.version,
  );

  final String source;
  final ParsedMarkdownDoc doc;
  final IncrementalMarkdownParser parser;
  final Object streamId;
  final int version;
}

/// Constant-time prefix probe for monotonically growing streams.
bool matchesMarkdownPrefixFast(String longer, String prefix) {
  final n = prefix.length;
  if (longer.length < n) return false;
  if (n <= 96) return longer.startsWith(prefix);
  const sample = 32;
  if (!longer.startsWith(prefix.substring(0, sample))) return false;
  final mid = n >> 1;
  if (!longer.startsWith(prefix.substring(mid, mid + sample), mid)) {
    return false;
  }
  return longer.startsWith(prefix.substring(n - sample), n - sample);
}

/// Offset where the code of a trailing, still-open fence starts, or `-1`.
int openFenceCodeStartOffset(String source, List<MdBlock> blocks) {
  final last = blocks.isEmpty ? null : blocks.last;
  if (last is! MdCodeBlock || !last.open) return -1;
  final markerStr = last.fenceChar * last.fenceLen;
  final marker = source.lastIndexOf(markerStr);
  if (marker < 0) return -1;
  final lineStart = source.lastIndexOf('\n', marker) + 1;
  if (source.substring(lineStart, marker).trim().isNotEmpty) return -1;
  final lineEnd = source.indexOf('\n', marker);
  if (lineEnd < 0) return -1;
  final codeStart = lineEnd + 1;
  final tail = source.substring(codeStart);
  final stripped = tail.endsWith('\n')
      ? tail.substring(0, tail.length - 1)
      : tail;
  return tail == last.code || stripped == last.code ? codeStart : -1;
}

/// Reconciles newly parsed tail blocks against the previous tail so unchanged leading blocks
/// and unchanged [MdTable] rows preserve object identity across streaming frames.
List<MdBlock> reconcileMarkdownBlocks(List<MdBlock> prev, List<MdBlock> next) {
  if (prev.isEmpty || next.isEmpty) return next;
  return <MdBlock>[
    for (var i = 0; i < next.length; i++)
      if (i < prev.length) _reconcileBlock(prev[i], next[i]) else next[i],
  ];
}

MdBlock _reconcileBlock(MdBlock a, MdBlock b) {
  if (mdBlockStructEqual(a, b)) return a;
  if (a is MdTable &&
      b is MdTable &&
      _strListEq(a.headers, b.headers) &&
      a.alignments.length == b.alignments.length) {
    final rows = <List<String>>[
      for (var i = 0; i < b.rows.length; i++)
        if (i < a.rows.length && _strListEq(a.rows[i], b.rows[i]))
          a.rows[i]
        else
          b.rows[i],
    ];
    return MdTable(
      headers: a.headers,
      alignments: a.alignments,
      rows: rows,
      rawMarkdown: b.rawMarkdown,
    );
  }
  if (a is MdQuote && b is MdQuote && a.calloutKind == b.calloutKind) {
    return MdQuote(
      blocks: reconcileMarkdownBlocks(a.blocks, b.blocks),
      calloutKind: b.calloutKind,
    );
  }
  return b;
}

/// Structural equality across two parsed block lists (used for reconciliation and AST tests).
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
  return switch ((a, b)) {
    (MdRule(), MdRule()) => true,
    (MdHeading x, MdHeading y) => x.level == y.level && x.text == y.text,
    (MdParagraph x, MdParagraph y) => x.text == y.text,
    (MdMathBlock x, MdMathBlock y) => x.latex == y.latex && x.open == y.open,
    (MdCodeBlock x, MdCodeBlock y) =>
      x.language == y.language &&
          x.info == y.info &&
          x.code == y.code &&
          x.open == y.open,
    (MdQuote x, MdQuote y) =>
      x.calloutKind == y.calloutKind &&
          mdBlockListStructEqual(x.blocks, y.blocks),
    (MdDetails x, MdDetails y) =>
      x.summary == y.summary && mdBlockListStructEqual(x.blocks, y.blocks),
    (MdTable x, MdTable y) =>
      _strListEq(x.headers, y.headers) &&
          x.rawMarkdown == y.rawMarkdown &&
          x.rows.length == y.rows.length &&
          _rowsEq(x.rows, y.rows),
    (MdList x, MdList y) =>
      x.ordered == y.ordered &&
          x.start == y.start &&
          x.tight == y.tight &&
          x.items.length == y.items.length &&
          _listItemsEq(x.items, y.items),
    _ => false,
  };
}

bool _strListEq(List<String> a, List<String> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

bool _rowsEq(List<List<String>> a, List<List<String>> b) {
  for (var i = 0; i < a.length; i++) {
    if (!_strListEq(a[i], b[i])) return false;
  }
  return true;
}

bool _listItemsEq(List<MdListItem> a, List<MdListItem> b) {
  for (var i = 0; i < a.length; i++) {
    if (a[i].marker != b[i].marker ||
        a[i].checked != b[i].checked ||
        !mdBlockListStructEqual(a[i].blocks, b[i].blocks)) {
      return false;
    }
  }
  return true;
}

/// Stabilizes unclosed inline syntax at the tail of an actively streaming message so
/// dangling `**`, `*`, `~~`, `` ` ``, `$`, `<tag`, or `[label](partial-url` never flash raw marks.
String stabilizeStreamingTailImpl(String text) {
  if (text.isEmpty) return text;
  var out = _stripTrailingIncompleteLink(text);
  out = _stripTrailingDanglingTag(out);
  var openTicks = 0;
  String? openMath;
  var mathStart = -1;
  final emphStack = <String>[];
  var i = 0;
  while (i < out.length) {
    final cu = out.codeUnitAt(i);
    if (cu == 0x5C && openTicks == 0 && i + 1 < out.length) {
      final nxt = out.codeUnitAt(i + 1);
      if (openMath == null && (nxt == 0x28 || nxt == 0x5B)) {
        openMath = nxt == 0x28 ? r'\(' : r'\[';
        mathStart = i;
      } else if ((openMath == r'\(' && nxt == 0x29) ||
          (openMath == r'\[' && nxt == 0x5D)) {
        openMath = null;
      }
      i += 2;
      continue;
    }
    if (cu == 0x60 && openMath == null) {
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
    if (cu == 0x24) {
      final isDouble = i + 1 < out.length && out.codeUnitAt(i + 1) == 0x24;
      final tok = isDouble ? r'$$' : r'$';
      if (openMath == tok) {
        openMath = null;
        i += tok.length;
        continue;
      }
      if (openMath == null) {
        final afterTok = i + tok.length;
        final isCurrency =
            !isDouble &&
            _reCurrencyStart.matchAsPrefix(out, afterTok) != null &&
            _reMathArith.matchAsPrefix(out, afterTok) == null;
        if (!isCurrency) {
          openMath = tok;
          mathStart = i;
        }
      }
      i += tok.length;
      continue;
    }
    if (openMath != null) {
      i++;
      continue;
    }
    var matchedTwo = false;
    for (final marker in const <String>['**', '__', '~~']) {
      if (out.startsWith(marker, i)) {
        if (emphStack.isNotEmpty && emphStack.last == marker) {
          emphStack.removeLast();
        } else {
          emphStack.add(marker);
        }
        i += 2;
        matchedTwo = true;
        break;
      }
    }
    if (matchedTwo) continue;
    if ((cu == 0x2A || cu == 0x5F) &&
        !(i + 1 < out.length && out.codeUnitAt(i + 1) == cu)) {
      final m = out[i];
      if (emphStack.isNotEmpty && emphStack.last == m) {
        emphStack.removeLast();
      } else if (m == '*' &&
          i + 1 < out.length &&
          out.codeUnitAt(i + 1) != 0x20) {
        emphStack.add(m);
      }
    }
    i++;
  }
  if (openTicks > 0) {
    out = out + ('`' * openTicks);
  } else if (openMath != null) {
    final inner = out.substring(mathStart + openMath.length).trim();
    if (inner.isEmpty) {
      out = out.substring(0, mathStart);
    } else {
      const closeMap = <String, String>{
        r'$': r'$',
        r'$$': r'$$',
        r'\(': r'\)',
        r'\[': r'\]',
      };
      out = out + closeMap[openMath]!;
    }
  } else {
    final buf = StringBuffer(out);
    for (var k = emphStack.length - 1; k >= 0; k--) {
      buf.write(emphStack[k]);
    }
    out = buf.toString();
  }
  return out;
}

String _stripTrailingIncompleteLink(String text) {
  final lineStart = text.lastIndexOf('\n') + 1;
  final sep = text.lastIndexOf('](');
  if (sep < lineStart) return text;
  if (text.indexOf(')', sep + 2) >= 0) return text;
  var open = sep - 1;
  while (open >= lineStart) {
    final cu = text.codeUnitAt(open);
    if (cu == 0x5D) return text;
    if (cu == 0x5B) {
      if (open + 1 == sep) return text;
      final cutStart = open > lineStart && text.codeUnitAt(open - 1) == 0x21
          ? open - 1
          : open;
      return text.substring(0, cutStart) + text.substring(open + 1, sep);
    }
    open--;
  }
  return text;
}

String _stripTrailingDanglingTag(String text) {
  final lineStart = text.lastIndexOf('\n') + 1;
  final lt = text.lastIndexOf('<');
  if (lt < lineStart || lt + 1 >= text.length) return text;
  if (text.indexOf('>', lt + 1) >= 0) return text;
  final nxt = text.codeUnitAt(lt + 1);
  final startsTag =
      (nxt >= 0x41 && nxt <= 0x5A) ||
      (nxt >= 0x61 && nxt <= 0x7A) ||
      nxt == 0x2F ||
      nxt == 0x21;
  return startsTag ? text.substring(0, lt) : text;
}

/// Stabilizes the trailing in-flight block during streaming (e.g. open `$$` math blocks).
List<MdBlock> stabilizeTrailingBlocks(List<MdBlock> blocks) {
  if (blocks.isEmpty) return blocks;
  final stabilized = _stabilizeBlock(blocks.last);
  if (identical(stabilized, blocks.last)) return blocks;
  final prefix = blocks.sublist(0, blocks.length - 1);
  return stabilized == null ? prefix : <MdBlock>[...prefix, stabilized];
}

MdBlock? _stabilizeBlock(MdBlock block) {
  if (block is MdParagraph) {
    final trimmed = block.text.trimLeft();
    if (trimmed.startsWith(r'$$')) {
      var body = trimmed.substring(2);
      if (body.endsWith(r'$') && !body.endsWith(r'$$')) {
        body = body.substring(0, body.length - 1);
      }
      body = body.trim();
      return body.isEmpty ? null : MdMathBlock(latex: body, open: true);
    }
    final stable = stabilizeStreamingTail(block.text);
    if (stable.trim().isEmpty) return null;
    return stable == block.text ? block : MdParagraph(text: stable);
  }
  if (block is MdHeading) {
    final stable = stabilizeStreamingTail(block.text);
    return stable == block.text
        ? block
        : MdHeading(level: block.level, text: stable);
  }
  if (block is MdQuote && block.blocks.isNotEmpty) {
    final inner = stabilizeTrailingBlocks(block.blocks);
    return identical(inner, block.blocks)
        ? block
        : MdQuote(blocks: inner, calloutKind: block.calloutKind);
  }
  if (block is MdList && block.items.isNotEmpty) {
    final last = block.items.last;
    final nextBlocks = stabilizeTrailingBlocks(last.blocks);
    if (identical(nextBlocks, last.blocks)) return block;
    return MdList(
      ordered: block.ordered,
      start: block.start,
      tight: block.tight,
      items: <MdListItem>[
        ...block.items.sublist(0, block.items.length - 1),
        MdListItem(
          marker: last.marker,
          blocks: nextBlocks,
          checked: last.checked,
        ),
      ],
    );
  }
  if (block is MdTable && block.rows.isNotEmpty) {
    final lastRow = block.rows.last;
    final nextRow = <String>[
      for (final c in lastRow) stabilizeStreamingTail(c),
    ];
    if (_strListEq(nextRow, lastRow)) return block;
    return MdTable(
      headers: block.headers,
      alignments: block.alignments,
      rows: <List<String>>[
        ...block.rows.sublist(0, block.rows.length - 1),
        nextRow,
      ],
      rawMarkdown: block.rawMarkdown,
    );
  }
  if (block is MdDetails) {
    final s = stabilizeStreamingTail(block.summary);
    final b = block.blocks.isNotEmpty
        ? stabilizeTrailingBlocks(block.blocks)
        : block.blocks;
    if (s == block.summary && identical(b, block.blocks)) return block;
    return MdDetails(summary: s, blocks: b);
  }
  return block;
}

bool _blockContainsMath(MdBlock block) => switch (block) {
  MdCodeBlock() || MdRule() => false,
  MdMathBlock() => true,
  MdParagraph(:final text) ||
  MdHeading(:final text) => textContainsMathDelimiter(text),
  MdQuote(:final blocks) => blocksContainMath(blocks),
  MdDetails(:final summary, :final blocks) =>
    textContainsMathDelimiter(summary) || blocksContainMath(blocks),
  MdList(:final items) => items.any((item) => blocksContainMath(item.blocks)),
  MdTable(:final headers, :final rows) =>
    headers.any(textContainsMathDelimiter) ||
        rows.any((row) => row.any(textContainsMathDelimiter)),
};

/// Walks a parsed AST to detect math while ignoring fenced/indented [MdCodeBlock]s so
/// `$$` or `$var` inside code never triggers math layout or math font loading.
bool blocksContainMath(List<MdBlock> blocks) => blocks.any(_blockContainsMath);
