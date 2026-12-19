import 'markdown_block_parser.dart';
import 'markdown_container_parsers.dart'
    show kMaxMarkdownBlockDepth, parseNestedMdBlocks;
import 'markdown_inline_parser.dart';
import 'markdown_streaming_fast_paths.dart';

final RegExp _kHtmlOpenTag = RegExp(r'^<([A-Za-z][A-Za-z0-9-]*)(?:[\s/>]|$)');
final RegExp _kDetailsOpenTag = RegExp(r'<details\b', caseSensitive: false);
final RegExp _kDetailsOpenLine = RegExp(
  r'^<details\b[^>]*>',
  caseSensitive: false,
);
final RegExp _kDetailsCloseTag = RegExp(r'</details>', caseSensitive: false);
final RegExp _kSummaryTag = RegExp(
  r'<summary\b[^>]*>([\s\S]*?)</summary>',
  caseSensitive: false,
);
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
  final trimmed = line.text.substring(line.firstNonSpaceIdx);
  return trimmed.startsWith('<!--') || _kHtmlOpenTag.hasMatch(trimmed);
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
}) {
  final line = lines[startIndex];
  final trimmed = line.text.substring(line.firstNonSpaceIdx);
  if (trimmed.startsWith('<!--')) {
    return _parseHtmlComment(source, lines, startIndex, baseOffset, caches);
  }
  final m = _kHtmlOpenTag.firstMatch(trimmed);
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
    );
  }
  return _parseGenericHtmlTag(
    source,
    lines,
    startIndex,
    tag: tag,
    trimmedFirst: trimmed,
    baseOffset: baseOffset,
    caches: caches,
  );
}

(MdSpanBlock, int) _parseGenericHtmlTag(
  String source,
  List<MdScannedLine> lines,
  int startIndex, {
  required String tag,
  required String trimmedFirst,
  required int baseOffset,
  required MdParserCaches caches,
}) {
  final openRe = RegExp('<$tag(?:[\\s/>]|\$)', caseSensitive: false);
  final closeRe = RegExp('</$tag\\s*>', caseSensitive: false);
  final selfClosed =
      _kVoidHtmlTags.contains(tag) || trimmedFirst.trimRight().endsWith('/>');
  var i = startIndex;
  var nesting = 0;
  if (selfClosed) {
    i = startIndex + 1;
  } else {
    while (i < lines.length) {
      final text = lines[i].text;
      nesting += openRe.allMatches(text).length;
      nesting -= closeRe.allMatches(text).length;
      i++;
      if (nesting <= 0) break;
    }
  }
  final closed = selfClosed || nesting <= 0;
  final start = lines[startIndex].startOffset;
  final end = lines[i - 1].endOffset;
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
      block: MdParagraph(text: raw.trim()),
      inlineFlags: caches.inlineFlagsFor(raw),
      closed: closed,
    ),
  );
  return (caches.internSpanBlock(start, end, content), i);
}

(MdSpanBlock, int) _parseHtmlComment(
  String source,
  List<MdScannedLine> lines,
  int startIndex,
  int baseOffset,
  MdParserCaches caches,
) {
  var i = startIndex;
  while (i < lines.length && !lines[i].text.contains('-->')) {
    i++;
  }
  final closed = i < lines.length;
  final endIdx = closed ? i : lines.length - 1;
  final start = lines[startIndex].startOffset;
  final end = lines[endIdx].endOffset;
  final raw = source.substring(start - baseOffset, end - baseOffset);
  final meta = ('!--', closed);
  final content = caches.internContent(
    MdSpanKind.htmlBlock,
    raw,
    meta,
    () => MdBlockContent(
      kind: MdSpanKind.htmlBlock,
      raw: raw,
      meta: meta,
      block: null,
      inlineFlags: MdInlineFlags.plain,
      closed: closed,
    ),
  );
  return (
    caches.internSpanBlock(start, end, content),
    closed ? i + 1 : lines.length,
  );
}

(MdSpanBlock, int) _parseDetailsSpan(
  String source,
  List<MdScannedLine> lines,
  int startIndex, {
  required int depth,
  required int baseOffset,
  required Map<String, MdLinkDef> refs,
  required MdParserCaches caches,
}) {
  var i = startIndex;
  var nesting = 0;
  final collected = <String>[];
  while (i < lines.length) {
    final text = lines[i].text;
    nesting += _kDetailsOpenTag.allMatches(text).length;
    collected.add(text);
    nesting -= _kDetailsCloseTag.allMatches(text).length;
    i++;
    if (nesting <= 0) break;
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
  var body = collected.join('\n').replaceFirst(_kDetailsOpenLine, '');
  final closeIdx = body.lastIndexOf(_kDetailsCloseTag);
  if (closeIdx >= 0) body = body.substring(0, closeIdx);
  var summary = '';
  final sumMatch = _kSummaryTag.firstMatch(body);
  if (sumMatch != null) {
    summary = decodeHtmlEntities(sumMatch.group(1)!.trim());
    body = body.replaceRange(sumMatch.start, sumMatch.end, '');
  }
  final inner = parseNestedMdBlocks(
    body.trim(),
    depth: depth + 1,
    refs: refs,
    caches: caches,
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

/// Parses a GFM pipe table using bounded row/delimiter caches and fast pipe splitting.
(MdSpanBlock, int)? tryParseTableSpan(
  String source,
  List<MdScannedLine> lines,
  int startIndex, {
  required int baseOffset,
  required MdParserCaches caches,
  required bool Function(int idx) startsOtherBlock,
}) {
  final headerLine = lines[startIndex];
  if (!headerLine.text.contains('|') || startIndex + 1 >= lines.length) {
    return null;
  }
  final headers = caches.splitTableRow(headerLine.text, splitGfmTableRow);
  if (headers.isEmpty) return null;
  final alignments = caches.parseTableDelimiter(
    lines[startIndex + 1].text,
    splitGfmTableRow,
  );
  if (alignments == null || alignments.length != headers.length) return null;

  final rawTableLines = <String>[headerLine.text, lines[startIndex + 1].text];
  final rows = <List<String>>[];
  var i = startIndex + 2;
  while (i < lines.length &&
      !lines[i].isBlank &&
      lines[i].text.contains('|') &&
      !startsOtherBlock(i)) {
    rawTableLines.add(lines[i].text);
    rows.add(
      _normalizeTableRow(
        caches.splitTableRow(lines[i].text, splitGfmTableRow),
        headers.length,
      ),
    );
    i++;
  }
  final start = headerLine.startOffset;
  final end = lines[i - 1].endOffset;
  final raw = source.substring(start - baseOffset, end - baseOffset);
  final meta = (headers.length, rows.length);
  final content = caches.internContent(
    MdSpanKind.table,
    raw,
    meta,
    () => MdBlockContent(
      kind: MdSpanKind.table,
      raw: raw,
      meta: meta,
      block: MdTable(
        headers: headers,
        alignments: alignments,
        rows: rows,
        rawMarkdown: rawTableLines.join('\n'),
      ),
      inlineFlags: caches.inlineFlagsFor(raw),
      closed: true,
    ),
  );
  return (caches.internSpanBlock(start, end, content), i);
}

List<String> _normalizeTableRow(List<String> row, int cols) {
  if (row.length < cols) {
    return <String>[...row, for (var k = row.length; k < cols; k++) ''];
  }
  if (row.length > cols) return row.sublist(0, cols);
  return row;
}
