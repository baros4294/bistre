import 'dart:ui' show TextAlign;

import 'package:flutter/widgets.dart' show visibleForTesting;

import '../feed/streaming_frame_scheduler.dart' show LiveTextRope;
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

  final bool ordered, tight;
  final int start;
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
    this.sourceRope,
    this.codeStart = 0,
    this.codeEnd = 0,
  }) : _code = code;

  final String language, info, _code, fenceChar;
  final String? sourceBuffer;
  final LiveTextRope? sourceRope;
  final int codeStart, codeEnd, fenceLen;
  final bool open;

  String get code => sourceRope != null
      ? sourceRope!.sliceRange(codeStart, codeEnd)
      : (sourceBuffer != null
            ? sourceBuffer!.substring(codeStart, codeEnd)
            : _code);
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
  final int cleanSplitOffset, cleanBlockCount;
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
  final int cleanSplitOffset, cleanBlockCount;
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
        return internMdRangeSpan(
          source,
          lines,
          i,
          i,
          baseOffset,
          caches,
          kind: MdSpanKind.heading,
          meta: (heading.level,),
          buildBlock: (_) =>
              MdHeading(level: heading.level, text: heading.text),
          inlineFlags: (_) => caches.inlineFlagsFor(heading.text),
        );
      }
    case 0x2D || 0x2A || 0x5F:
      if (isThematicBreakScanned(line)) {
        return internMdRangeSpan(
          source,
          lines,
          i,
          i,
          baseOffset,
          caches,
          kind: MdSpanKind.hr,
          buildBlock: (_) => const MdRule(),
        );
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

/// Shared span-interning helper for block parsers covering `lines[startIndex..endIndex]`.
(MdSpanBlock, int) internMdRangeSpan(
  String source,
  List<MdScannedLine> lines,
  int startIndex,
  int endIndex,
  int baseOffset,
  MdParserCaches caches, {
  required MdSpanKind kind,
  Object? meta,
  required MdBlock? Function(String raw) buildBlock,
  MdInlineFlags Function(String raw)? inlineFlags,
  bool closed = true,
  int? nextIndex,
}) {
  final start = lines[startIndex].startOffset;
  final end = lines[endIndex].endOffset;
  final raw = source.substring(start - baseOffset, end - baseOffset);
  final content = caches.internContent(
    kind,
    raw,
    meta,
    () => MdBlockContent(
      kind: kind,
      raw: raw,
      meta: meta,
      block: buildBlock(raw),
      inlineFlags: inlineFlags?.call(raw) ?? MdInlineFlags.plain,
      closed: closed,
    ),
  );
  return (
    caches.internSpanBlock(start, end, content),
    nextIndex ?? endIndex + 1,
  );
}

(MdSpanBlock, int) _parseIndentedCode(
  String source,
  List<MdScannedLine> lines,
  int startIndex,
  int baseOffset,
  MdParserCaches caches,
) {
  var lastIndented = startIndex, i = startIndex + 1;
  while (i < lines.length && (lines[i].isBlank || lines[i].leadingCols >= 4)) {
    if (!lines[i].isBlank) lastIndented = i;
    i++;
  }
  final codeLines = <String>[
    for (var k = startIndex; k <= lastIndented; k++)
      lines[k].isBlank ? '' : dedentColumns(lines[k].text, 4),
  ];
  return internMdRangeSpan(
    source,
    lines,
    startIndex,
    lastIndented,
    baseOffset,
    caches,
    kind: MdSpanKind.indentedCode,
    meta: const ('indented',),
    buildBlock: (_) => MdCodeBlock(
      language: '',
      code: codeLines.join('\n'),
      fenceChar: '',
      fenceLen: 0,
    ),
  );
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
  return internMdRangeSpan(
    source,
    lines,
    startIndex,
    closed ? i : lines.length - 1,
    baseOffset,
    caches,
    kind: MdSpanKind.fencedCode,
    meta: (fence.fenceChar, fence.fenceLen, fence.lang, closed),
    closed: closed,
    nextIndex: closed ? i + 1 : lines.length,
    buildBlock: (_) => MdCodeBlock(
      language: fence.lang,
      info: fence.info,
      code: codeLines.join('\n'),
      open: !closed,
      fenceChar: fence.fenceChar,
      fenceLen: fence.fenceLen,
    ),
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
  int endIdx, nextIndex;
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
    }
    endIdx = closed ? i : lines.length - 1;
    nextIndex = closed ? i + 1 : lines.length;
    latex = mathLines.join('\n').trim();
  }
  return internMdRangeSpan(
    source,
    lines,
    startIndex,
    endIdx,
    baseOffset,
    caches,
    kind: MdSpanKind.mathBlock,
    meta: (closed,),
    closed: closed,
    nextIndex: nextIndex,
    buildBlock: (_) => MdMathBlock(latex: latex, open: !closed),
  );
}

(MdSpanBlock, int) _parseParagraphOrSetext(
  String source,
  List<MdScannedLine> lines,
  int startIndex,
  int baseOffset,
  MdParserCaches caches,
) {
  final paraBuf = StringBuffer();
  var paraLineCount = 0, setextLevel = 0, i = startIndex;
  var prevEndedHardBreak = false;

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

  final isHeading = setextLevel > 0;
  final text = isHeading
      ? paraBuf.toString().trim()
      : paraBuf.toString().trimRight();
  return internMdRangeSpan(
    source,
    lines,
    startIndex,
    i - 1,
    baseOffset,
    caches,
    kind: isHeading ? MdSpanKind.heading : MdSpanKind.paragraph,
    meta: isHeading ? (setextLevel,) : null,
    nextIndex: i,
    buildBlock: (_) => isHeading
        ? MdHeading(level: setextLevel, text: text)
        : MdParagraph(text: text),
    inlineFlags: (_) => caches.inlineFlagsFor(text),
  );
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
  return startsGfmTableAt(lines, i, caches);
}
