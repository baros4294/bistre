import 'markdown_block_parser.dart';
import 'markdown_container_parsers.dart'
    show kMaxMarkdownBlockDepth, parseNestedMdBlocks;
import 'markdown_inline_parser.dart';
import 'markdown_streaming_fast_paths.dart';

export 'markdown_table_parser.dart'
    show
        kMaxGfmTableCells,
        kMaxGfmTableColumns,
        kMaxGfmTableRows,
        splitGfmTableRow,
        startsGfmTableAt,
        tryParseTableSpan;

/// Per-document unclosed-HTML memoization preventing O(L^2) rescans to EOF.
final class MdHtmlScanState {
  bool noHtmlCommentClose = false;
  bool noDetailsClose = false;
  final Set<String> unclosedGenericTags = <String>{};
}

final RegExp _kHtmlOpenTag = RegExp(r'<([A-Za-z][A-Za-z0-9-]*)(?:[\s/>]|$)');
const Set<String> _kVoidHtmlTags = <String>{
  'area',
  'base',
  'br',
  'col',
  'embed',
  'hr',
  'img',
  'input',
  'link',
  'meta',
  'param',
  'source',
  'track',
  'wbr',
};

/// Returns true when [line] starts an HTML comment or block tag at `cols <= 3`.
bool startsHtmlBlockLine(MdScannedLine line) {
  if (line.leadingCols > 3 || line.firstNonSpaceChar != 0x3C) return false;
  final idx = line.firstNonSpaceIdx;
  return line.text.startsWith('<!--', idx) ||
      _kHtmlOpenTag.matchAsPrefix(line.text, idx) != null;
}

/// Parses an HTML comment (`<!-- ... -->`), `<details>`, or generic `<tag>...</tag>` block.
(MdSpanBlock, int)? tryParseHtmlSpan(
  String source,
  List<MdScannedLine> lines,
  int startIndex, {
  required int depth,
  required int baseOffset,
  required Map<String, MdLinkDef> refs,
  required MdParserCaches caches,
  MdHtmlScanState? htmlState,
  MdBlockWorkCounter? work,
}) {
  final state = htmlState ?? MdHtmlScanState();
  final line = lines[startIndex];
  final idx = line.firstNonSpaceIdx;
  if (line.text.startsWith('<!--', idx)) {
    return _parseHtmlComment(
      source,
      lines,
      startIndex,
      baseOffset: baseOffset,
      caches: caches,
      htmlState: state,
      work: work,
    );
  }
  final m = _kHtmlOpenTag.matchAsPrefix(line.text, idx);
  if (m == null) return null;
  final tag = m.group(1)!.toLowerCase();
  if (tag == 'details' && depth < kMaxMarkdownBlockDepth) {
    return _parseDetailsSpan(
      source,
      lines,
      startIndex,
      depth: depth,
      baseOffset: baseOffset,
      refs: refs,
      caches: caches,
      htmlState: state,
      work: work,
    );
  }
  return _parseGenericHtmlTag(
    source,
    lines,
    startIndex,
    tag: tag,
    baseOffset: baseOffset,
    caches: caches,
    htmlState: state,
    work: work,
  );
}

MdSpanBlock _internHtmlSpan(
  String source,
  List<MdScannedLine> lines,
  int startIndex,
  int endIndex, {
  required int baseOffset,
  required MdParserCaches caches,
  required String tag,
  required bool closed,
  required bool asParagraph,
}) {
  final start = lines[startIndex].startOffset;
  final end = lines[endIndex].endOffset;
  final raw = source.substring(start - baseOffset, end - baseOffset);
  final meta = (tag, closed);
  final content = caches.internContent(
    MdSpanKind.htmlBlock,
    raw,
    meta,
    () => MdBlockContent(
      kind: MdSpanKind.htmlBlock,
      raw: raw,
      meta: meta,
      block: asParagraph ? MdParagraph(text: raw.trim()) : null,
      inlineFlags: asParagraph
          ? caches.inlineFlagsFor(raw)
          : MdInlineFlags.plain,
      closed: closed,
    ),
  );
  return caches.internSpanBlock(start, end, content);
}

(MdSpanBlock, int) _parseGenericHtmlTag(
  String source,
  List<MdScannedLine> lines,
  int startIndex, {
  required String tag,
  required int baseOffset,
  required MdParserCaches caches,
  required MdHtmlScanState htmlState,
  MdBlockWorkCounter? work,
}) {
  final selfClosed =
      _kVoidHtmlTags.contains(tag) ||
      lines[startIndex].text.trimRight().endsWith('/>');
  var i = startIndex;
  var nesting = 0;
  if (selfClosed) {
    i = startIndex + 1;
  } else if (htmlState.unclosedGenericTags.contains(tag)) {
    i = lines.length;
    nesting = 1;
  } else {
    while (i < lines.length) {
      final text = lines[i].text;
      work?.steps += text.length + 1;
      nesting += _countHtmlOpenTag(text, tag);
      nesting -= _countHtmlCloseTag(text, tag);
      i++;
      if (nesting <= 0) break;
    }
    if (nesting > 0) htmlState.unclosedGenericTags.add(tag);
  }
  final span = _internHtmlSpan(
    source,
    lines,
    startIndex,
    i - 1,
    baseOffset: baseOffset,
    caches: caches,
    tag: tag,
    closed: selfClosed || nesting <= 0,
    asParagraph: true,
  );
  return (span, i);
}

(MdSpanBlock, int) _parseHtmlComment(
  String source,
  List<MdScannedLine> lines,
  int startIndex, {
  required int baseOffset,
  required MdParserCaches caches,
  required MdHtmlScanState htmlState,
  MdBlockWorkCounter? work,
}) {
  var i = startIndex;
  if (htmlState.noHtmlCommentClose) {
    i = lines.length;
  } else {
    while (i < lines.length && !lines[i].text.contains('-->')) {
      work?.steps += lines[i].text.length + 1;
      i++;
    }
    if (i >= lines.length) htmlState.noHtmlCommentClose = true;
  }
  final closed = i < lines.length;
  final span = _internHtmlSpan(
    source,
    lines,
    startIndex,
    closed ? i : lines.length - 1,
    baseOffset: baseOffset,
    caches: caches,
    tag: '!--',
    closed: closed,
    asParagraph: false,
  );
  return (span, closed ? i + 1 : lines.length);
}

(MdSpanBlock, int) _parseDetailsSpan(
  String source,
  List<MdScannedLine> lines,
  int startIndex, {
  required int depth,
  required int baseOffset,
  required Map<String, MdLinkDef> refs,
  required MdParserCaches caches,
  required MdHtmlScanState htmlState,
  MdBlockWorkCounter? work,
}) {
  var i = startIndex;
  var nesting = 0;
  final collected = <String>[];
  if (htmlState.noDetailsClose) {
    for (; i < lines.length; i++) {
      collected.add(lines[i].text);
    }
    nesting = 1;
  } else {
    while (i < lines.length) {
      final text = lines[i].text;
      work?.steps += text.length + 1;
      nesting += _countHtmlOpenTag(text, 'details');
      collected.add(text);
      nesting -= _countHtmlCloseTag(text, 'details');
      i++;
      if (nesting <= 0) break;
    }
    if (nesting > 0) htmlState.noDetailsClose = true;
  }
  final closed = nesting <= 0;
  final start = lines[startIndex].startOffset;
  final end = lines[i - 1].endOffset;
  final raw = source.substring(start - baseOffset, end - baseOffset);
  final meta = ('details', closed);
  final content = caches.internContent(
    MdSpanKind.htmlBlock,
    raw,
    meta,
    () => _buildDetailsContent(
      raw: raw,
      meta: meta,
      closed: closed,
      collected: collected,
      depth: depth,
      refs: refs,
      caches: caches,
      work: work,
    ),
  );
  return (caches.internSpanBlock(start, end, content), i);
}

MdBlockContent _buildDetailsContent({
  required String raw,
  required Object meta,
  required bool closed,
  required List<String> collected,
  required int depth,
  required Map<String, MdLinkDef> refs,
  required MdParserCaches caches,
  MdBlockWorkCounter? work,
}) {
  if (!closed) {
    return MdBlockContent(
      kind: MdSpanKind.htmlBlock,
      raw: raw,
      meta: meta,
      block: MdParagraph(text: collected.join(' ').trim()),
      inlineFlags: caches.inlineFlagsFor(raw),
      closed: false,
    );
  }
  final (summary, strippedBody) = _extractDetailsSummary(
    _stripOuterDetailsTags(collected.join('\n')),
  );
  final inner = parseNestedMdBlocks(
    strippedBody.trim(),
    depth: depth + 1,
    refs: refs,
    caches: caches,
    work: work,
  );
  return MdBlockContent(
    kind: MdSpanKind.htmlBlock,
    raw: raw,
    meta: meta,
    block: MdDetails(summary: summary, blocks: inner),
    inlineFlags: MdInlineFlags.plain,
    closed: true,
  );
}

String _stripOuterDetailsTags(String joined) {
  var body = joined;
  final firstGt = body.indexOf('>');
  if (firstGt >= 0 && _matchesTagAt(body, 0, 'details', closing: false)) {
    body = body.substring(firstGt + 1);
  }
  final closeIdx = _lastIndexOfCloseTag(body, 'details');
  return closeIdx >= 0 ? body.substring(0, closeIdx) : body;
}

(String, String) _extractDetailsSummary(String body) {
  final openStart = _indexOfOpenTag(body, 'summary', 0);
  if (openStart < 0) return ('', body);
  final openEnd = body.indexOf('>', openStart + 8);
  if (openEnd < 0) return ('', body);
  final closeStart = _indexOfCloseTag(body, 'summary', openEnd + 1);
  if (closeStart < 0) return ('', body);
  final closeEnd = body.indexOf('>', closeStart + 9);
  if (closeEnd < 0) return ('', body);
  final summary = decodeHtmlEntities(
    body.substring(openEnd + 1, closeStart).trim(),
  );
  final rest = body.substring(0, openStart) + body.substring(closeEnd + 1);
  return (summary, rest);
}

int _countHtmlOpenTag(String text, String lowerTag) {
  var count = 0;
  var pos = 0;
  while (pos < text.length) {
    final idx = _indexOfOpenTag(text, lowerTag, pos);
    if (idx < 0) break;
    count++;
    pos = idx + lowerTag.length + 1;
  }
  return count;
}

int _countHtmlCloseTag(String text, String lowerTag) {
  var count = 0;
  var pos = 0;
  while (pos < text.length) {
    final idx = _indexOfCloseTag(text, lowerTag, pos);
    if (idx < 0) break;
    count++;
    pos = idx + lowerTag.length + 2;
  }
  return count;
}

int _indexOfOpenTag(String text, String lowerTag, int from) {
  var pos = from;
  while (pos < text.length) {
    final idx = text.indexOf('<', pos);
    if (idx < 0) return -1;
    if (_matchesTagAt(text, idx, lowerTag, closing: false)) return idx;
    pos = idx + 1;
  }
  return -1;
}

int _indexOfCloseTag(String text, String lowerTag, int from) {
  var pos = from;
  while (pos < text.length) {
    final idx = text.indexOf('</', pos);
    if (idx < 0) return -1;
    if (_matchesTagAt(text, idx, lowerTag, closing: true)) return idx;
    pos = idx + 2;
  }
  return -1;
}

int _lastIndexOfCloseTag(String text, String lowerTag) {
  var pos = text.length;
  while (pos > 0) {
    final idx = text.lastIndexOf('</', pos - 1);
    if (idx < 0) return -1;
    if (_matchesTagAt(text, idx, lowerTag, closing: true)) return idx;
    pos = idx;
  }
  return -1;
}

bool _matchesTagAt(
  String text,
  int idx,
  String lowerTag, {
  required bool closing,
}) {
  final start = idx + (closing ? 2 : 1);
  final end = start + lowerTag.length;
  if (end > text.length) return false;
  for (var k = 0; k < lowerTag.length; k++) {
    var cu = text.codeUnitAt(start + k);
    if (cu >= 0x41 && cu <= 0x5A) cu += 32;
    if (cu != lowerTag.codeUnitAt(k)) return false;
  }
  if (!closing) {
    if (end == text.length) return true;
    final nxt = text.codeUnitAt(end);
    return nxt == 0x20 || nxt == 0x09 || nxt == 0x2F || nxt == 0x3E;
  }
  var p = end;
  while (p < text.length &&
      (text.codeUnitAt(p) == 0x20 || text.codeUnitAt(p) == 0x09)) {
    p++;
  }
  return p < text.length && text.codeUnitAt(p) == 0x3E;
}
