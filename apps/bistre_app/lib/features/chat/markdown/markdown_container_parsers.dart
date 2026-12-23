import 'markdown_block_parser.dart';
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
List<MdBlock> parseNestedMdBlocks(String innerSource, MdBlockEnv env) {
  final nextDepth = env.depth + 1;
  if (nextDepth > kMaxMarkdownBlockDepth) {
    final trimmed = innerSource.trim();
    return trimmed.isEmpty
        ? const <MdBlock>[]
        : <MdBlock>[MdParagraph(text: trimmed)];
  }
  if (env.refs.isEmpty) {
    final cached = env.caches.getChildBlocks(innerSource, nextDepth);
    if (cached != null) return _extractBlocks(cached);
    final parsed = parseMarkdownSpanBlocks(
      innerSource,
      depth: nextDepth,
      caches: env.caches,
      work: env.work,
    ).spans;
    env.caches.putChildBlocks(innerSource, nextDepth, parsed);
    return _extractBlocks(parsed);
  }
  final parsed = parseMarkdownSpanBlocks(
    innerSource,
    depth: nextDepth,
    inheritedRefs: env.refs,
    caches: env.caches,
    work: env.work,
  ).spans;
  return _extractBlocks(parsed);
}

List<MdBlock> _extractBlocks(List<MdSpanBlock> spans) => <MdBlock>[
  for (final s in spans)
    if (s.content.block != null) s.content.block!,
];

/// Parses a `>` blockquote block (with GFM callouts and lazy continuation) into a span block.
(MdSpanBlock, int) parseBlockquoteSpan(
  MdBlockEnv env,
  int startIndex, {
  required bool Function(int idx) startsOtherBlock,
}) {
  final (:lines, :depth, :work, source: _, baseOffset: _, caches: _, refs: _) =
      env;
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
  return internMdSpan(
    env,
    startIndex,
    i - 1,
    i,
    kind: MdSpanKind.blockquote,
    meta: (callout, depth),
    buildBlock: (_) {
      final inner = parseNestedMdBlocks(quoteLines.join('\n'), env);
      return inner.isNotEmpty || callout != null
          ? MdQuote(blocks: inner, calloutKind: callout)
          : null;
    },
  );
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
  MdBlockEnv env,
  int startIndex,
  MdListMarkerInfo firstMatch, {
  required List<int> nextNonBlank,
  required bool Function(int idx) startsOtherBlock,
}) {
  final scan = (
    env: env,
    nextNonBlank: nextNonBlank,
    ordered: firstMatch.ordered,
    markerChar: firstMatch.markerChar,
    baseIndent: firstMatch.leadingCols,
    startsOtherBlock: startsOtherBlock,
  );
  final startNum = scan.ordered ? firstMatch.orderNumber : 1;
  final items = <MdListItem>[];
  var tight = true;
  var i = startIndex;
  var lastConsumed = startIndex;

  while (i < env.lines.length) {
    final cur = _matchingSiblingMarker(env.lines[i], scan);
    if (cur == null) break;
    final parsed = _collectListItem(scan, i, cur);
    if (parsed.loose) tight = false;
    lastConsumed = parsed.lastConsumed;
    i = parsed.nextIndex;
    final itemBlocks = parseNestedMdBlocks(parsed.bodyLines.join('\n'), env);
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
  return internMdSpan(
    env,
    startIndex,
    lastConsumed,
    lastConsumed + 1,
    kind: MdSpanKind.list,
    meta: (scan.ordered, scan.markerChar, startNum, tight, env.depth),
    buildBlock: (_) => MdList(
      ordered: scan.ordered,
      start: startNum,
      tight: tight,
      items: items,
    ),
  );
}

typedef _ListScan = ({
  MdBlockEnv env,
  List<int> nextNonBlank,
  bool ordered,
  String markerChar,
  int baseIndent,
  bool Function(int idx) startsOtherBlock,
});

MdListMarkerInfo? _matchingSiblingMarker(MdScannedLine line, _ListScan scan) {
  if (isThematicBreakScanned(line)) return null;
  final cur = matchListLineScanned(line);
  if (cur == null ||
      cur.ordered != scan.ordered ||
      cur.markerChar != scan.markerChar ||
      cur.leadingCols != scan.baseIndent) {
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
  int lastConsumed, index, inFenceCu = 0, inFenceLen = 0;
  bool loose = false, sawBlankInside = false;
}

({
  List<String> bodyLines,
  bool? checked,
  bool loose,
  int lastConsumed,
  int nextIndex,
})
_collectListItem(_ListScan scan, int itemStart, MdListMarkerInfo cur) {
  final lines = scan.env.lines;
  final (firstRest, checked) = _extractTaskPrefix(
    cur.rest,
    ordered: scan.ordered,
  );
  final state = _ListItemCursor(
    <String>[firstRest],
    cur.contentCol,
    itemStart,
    itemStart + 1,
  );
  while (state.index < lines.length) {
    scan.env.work?.steps++;
    final rawLine = lines[state.index];
    if (state.inFenceCu != 0) {
      _consumeListFenceLine(state, rawLine);
      continue;
    }
    if (rawLine.isBlank) {
      if (!_consumeListBlank(scan, state)) break;
      continue;
    }
    if (!_consumeListContentLine(scan, state, rawLine)) break;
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

bool _consumeListBlank(_ListScan scan, _ListItemCursor state) {
  final lines = scan.env.lines;
  final peek = state.index + 1 < lines.length
      ? scan.nextNonBlank[state.index + 1]
      : lines.length;
  if (peek >= lines.length) return false;
  if (_matchingSiblingMarker(lines[peek], scan) != null) {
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
    scan.env.work?.steps += peek - state.index;
    state.lastConsumed = peek - 1;
    state.index = peek;
    return true;
  }
  return false;
}

bool _consumeListContentLine(
  _ListScan scan,
  _ListItemCursor state,
  MdScannedLine rawLine,
) {
  final baseIndent = scan.baseIndent;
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
  } else if (!state.sawBlankInside && !scan.startsOtherBlock(state.index)) {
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
