import 'dart:ui' show TextAlign;

import 'package:flutter/widgets.dart' show visibleForTesting;

import 'markdown_container_parsers.dart';
import 'markdown_inline_parser.dart';
import 'markdown_streaming_fast_paths.dart';

export 'markdown_table_parser.dart'
    show
        kMaxGfmTableCells,
        kMaxGfmTableColumns,
        kMaxGfmTableRows,
        splitGfmTableRow;

/// Supported GitHub-style blockquote callout kinds (`> [!NOTE]`, `> [!WARNING]`, etc.).
enum MdCalloutKind { note, tip, important, warning, caution }

sealed class MdBlock {
  const MdBlock();
}

final class MdRule extends MdBlock {
  const MdRule();
}

final class MdHeading extends MdBlock {
  const MdHeading({required this.level, required this.text});
  final int level;
  final String text;
}

final class MdQuote extends MdBlock {
  const MdQuote({required this.blocks, this.calloutKind});
  final List<MdBlock> blocks;
  final MdCalloutKind? calloutKind;
}

final class MdListItem {
  const MdListItem({required this.marker, required this.blocks, this.checked});

  final String marker;
  final List<MdBlock> blocks;
  final bool? checked;
}

final class MdList extends MdBlock {
  const MdList({
    required this.ordered,
    required this.start,
    required this.tight,
    required this.items,
  });

  final bool ordered;
  final int start;
  final bool tight;
  final List<MdListItem> items;
}

final class MdCodeBlock extends MdBlock {
  const MdCodeBlock({
    required this.language,
    String code = '',
    this.info = '',
    this.open = false,
    this.fenceChar = '`',
    this.fenceLen = 3,
    this.sourceBuffer,
    this.codeStart = 0,
    this.codeEnd = 0,
  }) : _code = code;

  final String language;
  final String info;
  final String _code;
  final String? sourceBuffer;
  final int codeStart;
  final int codeEnd;
  final bool open;
  final String fenceChar;
  final int fenceLen;

  String get code => sourceBuffer != null
      ? sourceBuffer!.substring(codeStart, codeEnd)
      : _code;
}

final class MdMathBlock extends MdBlock {
  const MdMathBlock({required this.latex, this.open = false});
  final String latex;
  final bool open;
}

final class MdTable extends MdBlock {
  const MdTable({
    required this.headers,
    required this.alignments,
    required this.rows,
    required this.rawMarkdown,
  });

  final List<String> headers;
  final List<TextAlign> alignments;
  final List<List<String>> rows;
  final String rawMarkdown;
}

final class MdDetails extends MdBlock {
  const MdDetails({required this.summary, required this.blocks});
  final String summary;
  final List<MdBlock> blocks;
}

final class MdParagraph extends MdBlock {
  const MdParagraph({required this.text});
  final String text;
}

/// Block parse result plus the clean top-level streaming split boundary and collected link defs.
final class ParsedBlocksResult {
  const ParsedBlocksResult({
    required this.blocks,
    required this.refs,
    required this.cleanSplitOffset,
    required this.cleanBlockCount,
    required this.foundLinkDefs,
  });

  final List<MdBlock> blocks;
  final Map<String, MdLinkDef> refs;
  final int cleanSplitOffset;
  final int cleanBlockCount;
  final bool foundLinkDefs;
}

/// Offset-tracked span parse result backing both one-shot and incremental streaming parses.
final class ParsedSpanBlocksResult {
  const ParsedSpanBlocksResult({
    required this.spans,
    required this.refs,
    required this.cleanSplitOffset,
    required this.cleanBlockCount,
    required this.foundLinkDefs,
  });

  final List<MdSpanBlock> spans;
  final Map<String, MdLinkDef> refs;
  final int cleanSplitOffset;
  final int cleanBlockCount;
  final bool foundLinkDefs;
}

final RegExp _kRefDefPattern = RegExp(
  r'^[ ]{0,3}\[([^\]\n]+)\]:[ \t]*<?([^\s>]+)>?(?:[ \t]+(?:"([^"\n]*)"|'
  r"'([^'\n]*)'|\(([^)\n]*)\)))?[ \t]*$",
);

int _lastBlockParseWorkSteps = 0;

/// Deterministic work/step count from the most recent top-level block parse.
@visibleForTesting
int get debugLastBlockParseWorkSteps => _lastBlockParseWorkSteps;

bool _isEscapedAt(String s, int idx) {
  var slashes = 0;
  var k = idx - 1;
  while (k >= 0 && s.codeUnitAt(k) == 0x5C) {
    slashes++;
    k--;
  }
  return slashes.isOdd;
}

bool isGfmTableSeparator(String line, int expectedCols) {
  final aligns = MdParserCaches().parseTableDelimiter(line, splitGfmTableRow);
  return aligns != null && aligns.length == expectedCols;
}

List<TextAlign> parseGfmTableAlignments(String sepLine) =>
    MdParserCaches().parseTableDelimiter(sepLine, splitGfmTableRow) ??
    const <TextAlign>[];

/// Checks whether [line] is a valid closing fence for [fenceChar] of length >= [fenceLen].
bool isClosingFenceLine(String line, String fenceChar, int fenceLen) {
  if (fenceChar.isEmpty) return false;
  final scanned = scanMarkdownLines(line);
  if (scanned.isEmpty) return false;
  return isClosingFenceScanned(
    scanned.first,
    fenceChar.codeUnitAt(0),
    fenceLen,
  );
}

/// Parses [source] into CommonMark + GFM + TeX blocks and records the clean streaming boundary.
ParsedBlocksResult parseMarkdownBlocksWithBoundary(
  String source, {
  int depth = 0,
  Map<String, MdLinkDef>? inheritedRefs,
}) {
  final res = parseMarkdownSpanBlocks(
    source,
    depth: depth,
    inheritedRefs: inheritedRefs,
  );
  final blocks = <MdBlock>[
    for (final s in res.spans)
      if (s.content.block != null) s.content.block!,
  ];
  return ParsedBlocksResult(
    blocks: blocks,
    refs: res.refs,
    cleanSplitOffset: res.cleanSplitOffset,
    cleanBlockCount: res.cleanBlockCount,
    foundLinkDefs: res.foundLinkDefs,
  );
}

/// Single-pass O(1)-dispatch block parser returning offset-tracked [MdSpanBlock] spans.
ParsedSpanBlocksResult parseMarkdownSpanBlocks(
  String source, {
  int depth = 0,
  int baseOffset = 0,
  int startOffset = 0,
  int? endOffset,
  Map<String, MdLinkDef>? inheritedRefs,
  MdParserCaches? caches,
  MdBlockWorkCounter? work,
}) {
  final memo = caches ?? MdParserCaches();
  final counter = work ?? MdBlockWorkCounter();
  final limit = endOffset ?? source.length;
  final lines = scanMarkdownLines(
    source,
    baseOffset: baseOffset,
    startOffset: startOffset,
    endOffset: limit,
    work: counter,
  );
  final nextNonBlank = computeNextNonBlankLines(lines, work: counter);
  final htmlState = MdHtmlScanState();
  final (refs, foundLinkDefs) = _collectLinkDefs(
    source,
    lines,
    depth: depth,
    startOffset: startOffset,
    endOffset: limit,
    inheritedRefs: inheritedRefs,
    work: counter,
  );
  final spans = <MdSpanBlock>[];
  var renderedCount = 0;
  var cleanSplitOffset = 0;
  var cleanBlockCount = 0;
  var i = 0;

  while (i < lines.length) {
    counter.steps++;
    final line = lines[i];
    if (line.isBlank) {
      if (spans.isNotEmpty) {
        final lastKind = spans.last.content.kind;
        if (lastKind != MdSpanKind.indentedCode &&
            lastKind != MdSpanKind.list) {
          cleanSplitOffset = line.endOffset - baseOffset;
          cleanBlockCount = renderedCount;
        }
      }
      i++;
      continue;
    }
    if (line.firstNonSpaceChar == 0x5B &&
        line.leadingCols <= 3 &&
        _kRefDefPattern.hasMatch(line.text)) {
      i++;
      continue;
    }
    final (span, nextIndex) = _dispatchBlock(
      source,
      lines,
      i,
      nextNonBlank: nextNonBlank,
      htmlState: htmlState,
      depth: depth,
      baseOffset: baseOffset,
      refs: refs,
      caches: memo,
      work: counter,
    );
    spans.add(span);
    if (span.content.block != null) renderedCount++;
    i = nextIndex;
  }

  if (depth == 0) _lastBlockParseWorkSteps = counter.steps;
  return ParsedSpanBlocksResult(
    spans: spans,
    refs: refs,
    cleanSplitOffset: cleanSplitOffset,
    cleanBlockCount: cleanBlockCount,
    foundLinkDefs: foundLinkDefs,
  );
}

bool _hasRefDefMarker(String source, int startOffset, int endOffset) {
  final idx = source.indexOf(']:', startOffset);
  return idx >= 0 && idx + 2 <= endOffset;
}

(Map<String, MdLinkDef>, bool) _collectLinkDefs(
  String source,
  List<MdScannedLine> lines, {
  required int depth,
  required int startOffset,
  required int endOffset,
  required Map<String, MdLinkDef>? inheritedRefs,
  required MdBlockWorkCounter work,
}) {
  if (depth != 0 || !_hasRefDefMarker(source, startOffset, endOffset)) {
    return (inheritedRefs ?? const <String, MdLinkDef>{}, false);
  }
  Map<String, MdLinkDef>? refs = inheritedRefs == null
      ? null
      : <String, MdLinkDef>{...inheritedRefs};
  var found = false;
  var inFenceCu = 0;
  var inFenceLen = 0;
  for (final line in lines) {
    work.steps++;
    if (inFenceCu != 0) {
      if (isClosingFenceScanned(line, inFenceCu, inFenceLen)) {
        inFenceCu = 0;
        inFenceLen = 0;
      }
      continue;
    }
    final fence = matchFenceOpen(line);
    if (fence != null) {
      inFenceCu = fence.fenceCodeUnit;
      inFenceLen = fence.fenceLen;
      continue;
    }
    if (line.firstNonSpaceChar != 0x5B || line.leadingCols > 3) continue;
    final dm = _kRefDefPattern.firstMatch(line.text);
    if (dm == null) continue;
    refs ??= <String, MdLinkDef>{};
    final key = normalizeLinkLabel(dm.group(1)!);
    final url = decodeHtmlEntities(dm.group(2)!);
    final title = dm.group(3) ?? dm.group(4) ?? dm.group(5);
    refs.putIfAbsent(
      key,
      () => MdLinkDef(
        url: url,
        title: title == null ? null : decodeHtmlEntities(title),
      ),
    );
    found = true;
  }
  return (refs ?? const <String, MdLinkDef>{}, found);
}

(MdSpanBlock, int) _dispatchBlock(
  String source,
  List<MdScannedLine> lines,
  int i, {
  required List<int> nextNonBlank,
  required MdHtmlScanState htmlState,
  required int depth,
  required int baseOffset,
  required Map<String, MdLinkDef> refs,
  required MdParserCaches caches,
  required MdBlockWorkCounter work,
}) {
  final line = lines[i];
  if (line.leadingCols >= 4) {
    return _parseIndentedCode(source, lines, i, baseOffset, caches);
  }
  bool startsOther(int idx) => _startsOtherBlockScanned(lines, idx, caches);
  switch (line.firstNonSpaceChar) {
    case 0x60 || 0x7E:
      final fence = matchFenceOpen(line);
      if (fence != null) {
        return _parseFencedCode(source, lines, i, fence, baseOffset, caches);
      }
    case 0x24:
      if (line.text.startsWith(r'$$', line.firstNonSpaceIdx)) {
        return _parseMathSpan(source, lines, i, r'$$', baseOffset, caches);
      }
    case 0x5C:
      if (line.text.startsWith(r'\[', line.firstNonSpaceIdx)) {
        return _parseMathSpan(source, lines, i, r'\]', baseOffset, caches);
      }
    case 0x3C:
      final html = tryParseHtmlSpan(
        source,
        lines,
        i,
        depth: depth,
        baseOffset: baseOffset,
        refs: refs,
        caches: caches,
        htmlState: htmlState,
        work: work,
      );
      if (html != null) return html;
    case 0x23:
      final heading = matchAtxHeadingScanned(line);
      if (heading != null) {
        return _buildAtxHeadingSpan(
          source,
          line,
          heading,
          baseOffset,
          caches,
          i,
        );
      }
    case 0x2D || 0x2A || 0x5F:
      if (isThematicBreakScanned(line)) {
        return _buildHrSpan(source, line, baseOffset, caches, i);
      }
    case 0x3E:
      return parseBlockquoteSpan(
        source,
        lines,
        i,
        depth: depth,
        baseOffset: baseOffset,
        refs: refs,
        caches: caches,
        startsOtherBlock: startsOther,
        work: work,
      );
  }
  final listMarker = matchListLineScanned(line);
  if (listMarker != null && listMarker.leadingCols <= 3) {
    return parseListSpan(
      source,
      lines,
      i,
      listMarker,
      nextNonBlank: nextNonBlank,
      depth: depth,
      baseOffset: baseOffset,
      refs: refs,
      caches: caches,
      startsOtherBlock: startsOther,
      work: work,
    );
  }
  final table = tryParseTableSpan(
    source,
    lines,
    i,
    baseOffset: baseOffset,
    caches: caches,
    startsOtherBlock: startsOther,
    work: work,
  );
  if (table != null) return table;
  return _parseParagraphOrSetext(source, lines, i, baseOffset, caches);
}

(MdSpanBlock, int) _buildAtxHeadingSpan(
  String source,
  MdScannedLine line,
  ({int level, String text}) heading,
  int baseOffset,
  MdParserCaches caches,
  int index,
) {
  final raw = source.substring(
    line.startOffset - baseOffset,
    line.endOffset - baseOffset,
  );
  final content = caches.internContent(
    MdSpanKind.heading,
    raw,
    (heading.level,),
    () => MdBlockContent(
      kind: MdSpanKind.heading,
      raw: raw,
      meta: (heading.level,),
      block: MdHeading(level: heading.level, text: heading.text),
      inlineFlags: caches.inlineFlagsFor(heading.text),
      closed: true,
    ),
  );
  return (
    caches.internSpanBlock(line.startOffset, line.endOffset, content),
    index + 1,
  );
}

(MdSpanBlock, int) _buildHrSpan(
  String source,
  MdScannedLine line,
  int baseOffset,
  MdParserCaches caches,
  int index,
) {
  final raw = source.substring(
    line.startOffset - baseOffset,
    line.endOffset - baseOffset,
  );
  final content = caches.internContent(
    MdSpanKind.hr,
    raw,
    null,
    () => MdBlockContent(
      kind: MdSpanKind.hr,
      raw: raw,
      meta: null,
      block: const MdRule(),
      inlineFlags: MdInlineFlags.plain,
      closed: true,
    ),
  );
  return (
    caches.internSpanBlock(line.startOffset, line.endOffset, content),
    index + 1,
  );
}

(MdSpanBlock, int) _parseIndentedCode(
  String source,
  List<MdScannedLine> lines,
  int startIndex,
  int baseOffset,
  MdParserCaches caches,
) {
  var lastIndented = startIndex;
  var i = startIndex + 1;
  while (i < lines.length) {
    if (lines[i].isBlank) {
      i++;
      continue;
    }
    if (lines[i].leadingCols >= 4) {
      lastIndented = i;
      i++;
      continue;
    }
    break;
  }
  final codeLines = <String>[
    for (var k = startIndex; k <= lastIndented; k++)
      lines[k].isBlank ? '' : dedentColumns(lines[k].text, 4),
  ];
  final start = lines[startIndex].startOffset;
  final end = lines[lastIndented].endOffset;
  final raw = source.substring(start - baseOffset, end - baseOffset);
  final content = caches.internContent(
    MdSpanKind.indentedCode,
    raw,
    const ('indented',),
    () => MdBlockContent(
      kind: MdSpanKind.indentedCode,
      raw: raw,
      meta: const ('indented',),
      block: MdCodeBlock(
        language: '',
        code: codeLines.join('\n'),
        fenceChar: '',
        fenceLen: 0,
      ),
      inlineFlags: MdInlineFlags.plain,
      closed: true,
    ),
  );
  return (caches.internSpanBlock(start, end, content), lastIndented + 1);
}

(MdSpanBlock, int) _parseFencedCode(
  String source,
  List<MdScannedLine> lines,
  int startIndex,
  MdFenceOpenInfo fence,
  int baseOffset,
  MdParserCaches caches,
) {
  final codeLines = <String>[];
  var i = startIndex + 1;
  while (i < lines.length &&
      !isClosingFenceScanned(lines[i], fence.fenceCodeUnit, fence.fenceLen)) {
    codeLines.add(dedentColumns(lines[i].text, fence.leadingCols));
    i++;
  }
  final closed = i < lines.length;
  final endIdx = closed ? i : lines.length - 1;
  final start = lines[startIndex].startOffset;
  final end = lines[endIdx].endOffset;
  final raw = source.substring(start - baseOffset, end - baseOffset);
  final meta = (fence.fenceChar, fence.fenceLen, fence.lang, closed);
  final content = caches.internContent(
    MdSpanKind.fencedCode,
    raw,
    meta,
    () => MdBlockContent(
      kind: MdSpanKind.fencedCode,
      raw: raw,
      meta: meta,
      block: MdCodeBlock(
        language: fence.lang,
        info: fence.info,
        code: codeLines.join('\n'),
        open: !closed,
        fenceChar: fence.fenceChar,
        fenceLen: fence.fenceLen,
      ),
      inlineFlags: MdInlineFlags.plain,
      closed: closed,
    ),
  );
  return (
    caches.internSpanBlock(start, end, content),
    closed ? i + 1 : lines.length,
  );
}

(MdSpanBlock, int) _parseMathSpan(
  String source,
  List<MdScannedLine> lines,
  int startIndex,
  String closeDelim,
  int baseOffset,
  MdParserCaches caches,
) {
  var i = startIndex;
  final trimmed = lines[i].text.trim();
  String latex;
  bool closed;
  int endIdx;
  int nextIndex;
  if (trimmed.length >= 4 && trimmed.endsWith(closeDelim)) {
    latex = trimmed.substring(2, trimmed.length - 2).trim();
    closed = true;
    endIdx = i;
    nextIndex = i + 1;
  } else {
    final mathLines = <String>[];
    final firstRest = trimmed.substring(2).trim();
    if (firstRest.isNotEmpty) mathLines.add(firstRest);
    i++;
    while (i < lines.length && !lines[i].text.trim().endsWith(closeDelim)) {
      mathLines.add(lines[i].text);
      i++;
    }
    closed = i < lines.length;
    if (closed) {
      final tail = lines[i].text.trim();
      final beforeClose = tail.substring(0, tail.length - 2).trim();
      if (beforeClose.isNotEmpty) mathLines.add(beforeClose);
      endIdx = i;
      nextIndex = i + 1;
    } else {
      endIdx = lines.length - 1;
      nextIndex = lines.length;
    }
    latex = mathLines.join('\n').trim();
  }
  final start = lines[startIndex].startOffset;
  final end = lines[endIdx].endOffset;
  final raw = source.substring(start - baseOffset, end - baseOffset);
  final meta = (closed,);
  final content = caches.internContent(
    MdSpanKind.mathBlock,
    raw,
    meta,
    () => MdBlockContent(
      kind: MdSpanKind.mathBlock,
      raw: raw,
      meta: meta,
      block: MdMathBlock(latex: latex, open: !closed),
      inlineFlags: MdInlineFlags.plain,
      closed: closed,
    ),
  );
  return (caches.internSpanBlock(start, end, content), nextIndex);
}

(MdSpanBlock, int) _parseParagraphOrSetext(
  String source,
  List<MdScannedLine> lines,
  int startIndex,
  int baseOffset,
  MdParserCaches caches,
) {
  final paraBuf = StringBuffer();
  var paraLineCount = 0;
  var prevEndedHardBreak = false;
  var setextLevel = 0;
  var i = startIndex;

  while (i < lines.length) {
    final cur = lines[i];
    if (paraLineCount > 0) {
      final level = matchSetextUnderlineScanned(cur);
      if (level > 0) {
        setextLevel = level;
        i++;
        break;
      }
      if (cur.isBlank || _startsOtherBlockScanned(lines, i, caches)) break;
    }
    final rawLine = cur.text;
    if (paraLineCount > 0 && !prevEndedHardBreak) paraBuf.write(' ');
    if (rawLine.endsWith('  ')) {
      paraBuf
        ..write(rawLine.trim())
        ..write('\n');
      prevEndedHardBreak = true;
    } else {
      final tr = rawLine.trimRight();
      if (tr.endsWith(r'\') && !_isEscapedAt(tr, tr.length - 1)) {
        paraBuf
          ..write(tr.substring(0, tr.length - 1).trim())
          ..write('\n');
        prevEndedHardBreak = true;
      } else {
        paraBuf.write(rawLine.trim());
        prevEndedHardBreak = false;
      }
    }
    paraLineCount++;
    i++;
  }

  final start = lines[startIndex].startOffset;
  final end = lines[i - 1].endOffset;
  final raw = source.substring(start - baseOffset, end - baseOffset);
  if (setextLevel > 0) {
    final headingText = paraBuf.toString().trim();
    final meta = (setextLevel,);
    final content = caches.internContent(
      MdSpanKind.heading,
      raw,
      meta,
      () => MdBlockContent(
        kind: MdSpanKind.heading,
        raw: raw,
        meta: meta,
        block: MdHeading(level: setextLevel, text: headingText),
        inlineFlags: caches.inlineFlagsFor(headingText),
        closed: true,
      ),
    );
    return (caches.internSpanBlock(start, end, content), i);
  }
  final text = paraBuf.toString().trimRight();
  final content = caches.internContent(
    MdSpanKind.paragraph,
    raw,
    null,
    () => MdBlockContent(
      kind: MdSpanKind.paragraph,
      raw: raw,
      meta: null,
      block: MdParagraph(text: text),
      inlineFlags: caches.inlineFlagsFor(text),
      closed: true,
    ),
  );
  return (caches.internSpanBlock(start, end, content), i);
}

bool _startsOtherBlockScanned(
  List<MdScannedLine> lines,
  int i,
  MdParserCaches caches,
) {
  final line = lines[i];
  if (line.isBlank) return true;
  if (line.leadingCols <= 3) {
    switch (line.firstNonSpaceChar) {
      case 0x5B:
        if (_kRefDefPattern.hasMatch(line.text)) return true;
      case 0x60 || 0x7E:
        if (matchFenceOpen(line) != null) return true;
      case 0x24:
        if (line.text.startsWith(r'$$', line.firstNonSpaceIdx)) return true;
      case 0x5C:
        if (line.text.startsWith(r'\[', line.firstNonSpaceIdx)) return true;
      case 0x3C:
        if (startsHtmlBlockLine(line)) return true;
      case 0x23:
        if (matchAtxHeadingScanned(line) != null) return true;
      case 0x3E:
        return true;
      case 0x2D || 0x2A || 0x5F:
        if (isThematicBreakScanned(line)) return true;
        if (line.firstNonSpaceChar != 0x5F &&
            matchListLineScanned(line) != null) {
          return true;
        }
      case 0x2B:
        if (matchListLineScanned(line) != null) return true;
      default:
        final ch = line.firstNonSpaceChar;
        if (ch >= 0x30 && ch <= 0x39 && matchListLineScanned(line) != null) {
          return true;
        }
    }
  }
  if (line.text.contains('|') &&
      i + 1 < lines.length &&
      lines[i + 1].text.contains('-')) {
    final aligns = caches.parseTableDelimiter(
      lines[i + 1].text,
      splitGfmTableRow,
    );
    if (aligns != null &&
        aligns.isNotEmpty &&
        aligns.length <= kMaxGfmTableColumns) {
      final headers = caches.splitTableRow(line.text, splitGfmTableRow);
      if (headers.length == aligns.length) return true;
    }
  }
  return false;
}
