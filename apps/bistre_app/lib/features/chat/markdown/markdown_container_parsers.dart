import 'markdown_block_parser.dart';
import 'markdown_inline_parser.dart';
import 'markdown_streaming_fast_paths.dart';

export 'markdown_html_and_table_parsers.dart';

const int kMaxMarkdownBlockDepth = 6;

final RegExp _kTaskPrefix = RegExp(r'^\[([ xX])\][ \t]+(.*)$');
final RegExp _kCalloutMarker = RegExp(
  r'^\[!(NOTE|TIP|IMPORTANT|WARNING|CAUTION)\][ \t]*$',
  caseSensitive: false,
);

/// Precomputes for each line index the index of the next non-blank line (or `lines.length`).
List<int> computeNextNonBlankLines(
  List<MdScannedLine> lines, {
  MdBlockWorkCounter? work,
}) {
  final n = lines.length;
  final next = List<int>.filled(n, n);
  var nextIdx = n;
  for (var i = n - 1; i >= 0; i--) {
    if (!lines[i].isBlank) nextIdx = i;
    next[i] = nextIdx;
  }
  work?.steps += n;
  return next;
}

/// Recursively parses nested blockquote, list-item, or `<details>` bodies using the bounded cache.
List<MdBlock> parseNestedMdBlocks(
  String innerSource, {
  required int depth,
  required Map<String, MdLinkDef> refs,
  required MdParserCaches caches,
  MdBlockWorkCounter? work,
}) {
  if (depth > kMaxMarkdownBlockDepth) {
    final trimmed = innerSource.trim();
    return trimmed.isEmpty
        ? const <MdBlock>[]
        : <MdBlock>[MdParagraph(text: trimmed)];
  }
  if (refs.isEmpty) {
    final cached = caches.getChildBlocks(innerSource, depth);
    if (cached != null) return _extractBlocks(cached);
    final parsed = parseMarkdownSpanBlocks(
      innerSource,
      depth: depth,
      caches: caches,
      work: work,
    ).spans;
    caches.putChildBlocks(innerSource, depth, parsed);
    return _extractBlocks(parsed);
  }
  final parsed = parseMarkdownSpanBlocks(
    innerSource,
    depth: depth,
    inheritedRefs: refs,
    caches: caches,
    work: work,
  ).spans;
  return _extractBlocks(parsed);
}

List<MdBlock> _extractBlocks(List<MdSpanBlock> spans) => <MdBlock>[
  for (final s in spans)
    if (s.content.block != null) s.content.block!,
];

/// Parses a `>` blockquote block (with GFM callouts and lazy continuation) into a span block.
(MdSpanBlock, int) parseBlockquoteSpan(
  String source,
  List<MdScannedLine> lines,
  int startIndex, {
  required int depth,
  required int baseOffset,
  required Map<String, MdLinkDef> refs,
  required MdParserCaches caches,
  required bool Function(int idx) startsOtherBlock,
  MdBlockWorkCounter? work,
}) {
  final quoteLines = <String>[];
  var i = startIndex;
  while (i < lines.length) {
    final cur = lines[i];
    if (cur.leadingCols <= 3 && cur.firstNonSpaceChar == 0x3E) {
      final after = cur.text.substring(cur.firstNonSpaceIdx + 1);
      quoteLines.add(after.startsWith(' ') ? after.substring(1) : after);
      work?.steps += cur.text.length + 1;
      i++;
    } else if (_isQuoteLazyLine(cur, quoteLines, i, startsOtherBlock)) {
      quoteLines.add(cur.text);
      work?.steps += cur.text.length + 1;
      i++;
    } else {
      break;
    }
  }
  final callout = _stripCalloutHeader(quoteLines);
  final start = lines[startIndex].startOffset;
  final end = lines[i - 1].endOffset;
  final raw = source.substring(start - baseOffset, end - baseOffset);
  final meta = (callout, depth);
  final content = caches.internContent(MdSpanKind.blockquote, raw, meta, () {
    final inner = parseNestedMdBlocks(
      quoteLines.join('\n'),
      depth: depth + 1,
      refs: refs,
      caches: caches,
      work: work,
    );
    return MdBlockContent(
      kind: MdSpanKind.blockquote,
      raw: raw,
      meta: meta,
      block: inner.isNotEmpty || callout != null
          ? MdQuote(blocks: inner, calloutKind: callout)
          : null,
      inlineFlags: MdInlineFlags.plain,
      closed: true,
    );
  });
  return (caches.internSpanBlock(start, end, content), i);
}

bool _isQuoteLazyLine(
  MdScannedLine cur,
  List<String> quoteLines,
  int index,
  bool Function(int) startsOtherBlock,
) =>
    !cur.isBlank &&
    quoteLines.isNotEmpty &&
    quoteLines.last.trim().isNotEmpty &&
    !startsOtherBlock(index);

MdCalloutKind? _stripCalloutHeader(List<String> quoteLines) {
  if (quoteLines.isEmpty) return null;
  final cm = _kCalloutMarker.firstMatch(quoteLines.first.trim());
  if (cm == null) return null;
  quoteLines.removeAt(0);
  return switch (cm.group(1)!.toUpperCase()) {
    'TIP' => MdCalloutKind.tip,
    'IMPORTANT' => MdCalloutKind.important,
    'WARNING' => MdCalloutKind.warning,
    'CAUTION' => MdCalloutKind.caution,
    _ => MdCalloutKind.note,
  };
}

/// Parses consecutive list items with matching `(ordered, markerChar)` and tight/loose tracking.
(MdSpanBlock, int) parseListSpan(
  String source,
  List<MdScannedLine> lines,
  int startIndex,
  MdListMarkerInfo firstMatch, {
  required List<int> nextNonBlank,
  required int depth,
  required int baseOffset,
  required Map<String, MdLinkDef> refs,
  required MdParserCaches caches,
  required bool Function(int idx) startsOtherBlock,
  MdBlockWorkCounter? work,
}) {
  final ordered = firstMatch.ordered;
  final markerChar = firstMatch.markerChar;
  final startNum = ordered ? firstMatch.orderNumber : 1;
  final baseIndent = firstMatch.leadingCols;
  final items = <MdListItem>[];
  var tight = true;
  var i = startIndex;
  var lastConsumed = startIndex;

  while (i < lines.length) {
    final cur = _matchingSiblingMarker(
      lines[i],
      ordered,
      markerChar,
      baseIndent,
    );
    if (cur == null) break;
    final parsed = _collectListItem(
      lines,
      i,
      cur,
      nextNonBlank: nextNonBlank,
      ordered: ordered,
      markerChar: markerChar,
      baseIndent: baseIndent,
      startsOtherBlock: startsOtherBlock,
      work: work,
    );
    if (parsed.loose) tight = false;
    lastConsumed = parsed.lastConsumed;
    i = parsed.nextIndex;
    final itemBlocks = parseNestedMdBlocks(
      parsed.bodyLines.join('\n'),
      depth: depth + 1,
      refs: refs,
      caches: caches,
      work: work,
    );
    items.add(
      MdListItem(
        marker: cur.displayMarker,
        checked: parsed.checked,
        blocks: itemBlocks.isEmpty
            ? const <MdBlock>[MdParagraph(text: '')]
            : itemBlocks,
      ),
    );
  }
  final start = lines[startIndex].startOffset;
  final end = lines[lastConsumed].endOffset;
  final raw = source.substring(start - baseOffset, end - baseOffset);
  final meta = (ordered, markerChar, startNum, tight, depth);
  final content = caches.internContent(
    MdSpanKind.list,
    raw,
    meta,
    () => MdBlockContent(
      kind: MdSpanKind.list,
      raw: raw,
      meta: meta,
      block: MdList(
        ordered: ordered,
        start: startNum,
        tight: tight,
        items: items,
      ),
      inlineFlags: MdInlineFlags.plain,
      closed: true,
    ),
  );
  return (caches.internSpanBlock(start, end, content), lastConsumed + 1);
}

MdListMarkerInfo? _matchingSiblingMarker(
  MdScannedLine line,
  bool ordered,
  String markerChar,
  int baseIndent,
) {
  if (isThematicBreakScanned(line)) return null;
  final cur = matchListLineScanned(line);
  if (cur == null ||
      cur.ordered != ordered ||
      cur.markerChar != markerChar ||
      cur.leadingCols != baseIndent) {
    return null;
  }
  return cur;
}

final class _ListItemCursor {
  _ListItemCursor(
    this.itemLines,
    this.minContentCol,
    this.lastConsumed,
    this.index,
  );

  final List<String> itemLines;
  final int minContentCol;
  int lastConsumed;
  int index;
  bool loose = false;
  bool sawBlankInside = false;
  int inFenceCu = 0;
  int inFenceLen = 0;
}

({
  List<String> bodyLines,
  bool? checked,
  bool loose,
  int lastConsumed,
  int nextIndex,
})
_collectListItem(
  List<MdScannedLine> lines,
  int itemStart,
  MdListMarkerInfo cur, {
  required List<int> nextNonBlank,
  required bool ordered,
  required String markerChar,
  required int baseIndent,
  required bool Function(int idx) startsOtherBlock,
  MdBlockWorkCounter? work,
}) {
  final (firstRest, checked) = _extractTaskPrefix(cur.rest, ordered: ordered);
  final state = _ListItemCursor(
    <String>[firstRest],
    cur.contentCol,
    itemStart,
    itemStart + 1,
  );
  while (state.index < lines.length) {
    work?.steps++;
    final rawLine = lines[state.index];
    if (state.inFenceCu != 0) {
      _consumeListFenceLine(state, rawLine);
      continue;
    }
    if (rawLine.isBlank) {
      if (!_consumeListBlank(
        lines,
        nextNonBlank,
        state,
        ordered: ordered,
        markerChar: markerChar,
        baseIndent: baseIndent,
        work: work,
      )) {
        break;
      }
      continue;
    }
    if (!_consumeListContentLine(
      state,
      rawLine,
      baseIndent,
      startsOtherBlock,
    )) {
      break;
    }
  }
  return (
    bodyLines: state.itemLines,
    checked: checked,
    loose: state.loose,
    lastConsumed: state.lastConsumed,
    nextIndex: state.index,
  );
}

void _consumeListFenceLine(_ListItemCursor state, MdScannedLine rawLine) {
  final dedented = dedentColumns(rawLine.text, state.minContentCol);
  state.itemLines.add(dedented);
  final dScan = scanMarkdownLines(dedented);
  if (dScan.isNotEmpty &&
      isClosingFenceScanned(dScan.first, state.inFenceCu, state.inFenceLen)) {
    state.inFenceCu = 0;
    state.inFenceLen = 0;
  }
  state.lastConsumed = state.index;
  state.index++;
}

bool _consumeListBlank(
  List<MdScannedLine> lines,
  List<int> nextNonBlank,
  _ListItemCursor state, {
  required bool ordered,
  required String markerChar,
  required int baseIndent,
  MdBlockWorkCounter? work,
}) {
  final peek = state.index + 1 < lines.length
      ? nextNonBlank[state.index + 1]
      : lines.length;
  if (peek >= lines.length) return false;
  if (_matchingSiblingMarker(lines[peek], ordered, markerChar, baseIndent) !=
      null) {
    state.loose = true;
    state.index = peek;
    return false;
  }
  if (lines[peek].leadingCols >= state.minContentCol) {
    state.loose = true;
    state.sawBlankInside = true;
    for (var b = state.index; b < peek; b++) {
      state.itemLines.add('');
    }
    work?.steps += peek - state.index;
    state.lastConsumed = peek - 1;
    state.index = peek;
    return true;
  }
  return false;
}

bool _consumeListContentLine(
  _ListItemCursor state,
  MdScannedLine rawLine,
  int baseIndent,
  bool Function(int idx) startsOtherBlock,
) {
  final nextMarker = isThematicBreakScanned(rawLine)
      ? null
      : matchListLineScanned(rawLine);
  if (nextMarker != null &&
      nextMarker.leadingCols <= baseIndent &&
      rawLine.leadingCols <= baseIndent + 1) {
    return false;
  }
  if (rawLine.leadingCols >= state.minContentCol) {
    final dedented = dedentColumns(rawLine.text, state.minContentCol);
    final fence = _detectNestedFence(dedented);
    if (fence != null) {
      state.inFenceCu = fence.fenceCodeUnit;
      state.inFenceLen = fence.fenceLen;
    }
    state.itemLines.add(dedented);
  } else if (nextMarker != null && nextMarker.leadingCols > baseIndent) {
    state.itemLines.add(dedentColumns(rawLine.text, baseIndent + 2));
  } else if (!state.sawBlankInside && !startsOtherBlock(state.index)) {
    state.itemLines.add(rawLine.text.trim());
  } else {
    return false;
  }
  state.lastConsumed = state.index;
  state.index++;
  return true;
}

(String, bool?) _extractTaskPrefix(String rest, {required bool ordered}) {
  if (ordered) return (rest, null);
  final m = _kTaskPrefix.firstMatch(rest);
  if (m == null) return (rest, null);
  return (m.group(2)!, m.group(1)!.toLowerCase() == 'x');
}

MdFenceOpenInfo? _detectNestedFence(String dedented) {
  final scanned = scanMarkdownLines(dedented);
  return scanned.isEmpty ? null : matchFenceOpen(scanned.first);
}
