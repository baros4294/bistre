import 'dart:math' as math;
import 'dart:ui' show TextAlign;

import 'markdown_block_parser.dart' show MdTable;
import 'markdown_parser_caches.dart';

/// Hard GFM table bounds preventing wide-column and tall-row layout amplification.
const int kMaxGfmTableColumns = 64;
const int kMaxGfmTableRows = 500;
const int kMaxGfmTableCells = 4000;

/// Splits a GFM pipe table row into at most `kMaxGfmTableColumns + 1` cells while
/// preserving escaped pipes (`\|`) and pipes inside inline code spans (`` `a | b` ``).
List<String> splitGfmTableRow(String line) {
  final s = _trimOuterTablePipes(line);
  final cells = <String>[];
  final buf = StringBuffer();
  var i = 0;
  var backticks = 0;
  while (i < s.length) {
    final cu = s.codeUnitAt(i);
    if (cu == 0x5C && backticks == 0 && i + 1 < s.length) {
      i = _writeEscapedTableChar(s, i, buf);
      continue;
    }
    if (cu == 0x60) {
      final (nextBackticks, nextIdx) = _writeTableBackticks(
        s,
        i,
        backticks,
        buf,
      );
      backticks = nextBackticks;
      i = nextIdx;
      continue;
    }
    if (cu == 0x7C && backticks == 0) {
      cells.add(buf.toString().trim());
      buf.clear();
      if (cells.length > kMaxGfmTableColumns) return cells;
      i++;
      continue;
    }
    buf.writeCharCode(cu);
    i++;
  }
  cells.add(buf.toString().trim());
  return cells;
}

/// Fast index-based pipe split for plain table rows without escapes, backticks, or `$`.
List<String> fastSplitTablePipeRow(String line) {
  var s = line.trim();
  if (s.startsWith('|')) s = s.substring(1);
  if (s.endsWith('|')) s = s.substring(0, s.length - 1);
  final cells = <String>[];
  var pos = 0;
  while (pos <= s.length) {
    final bar = s.indexOf('|', pos);
    if (bar < 0) {
      cells.add(s.substring(pos).trim());
      break;
    }
    cells.add(s.substring(pos, bar).trim());
    if (cells.length > kMaxGfmTableColumns) return cells;
    pos = bar + 1;
  }
  return cells;
}

/// Returns true when [line] contains characters requiring full table-row lexing.
bool hasTableSpecialChars(String line) {
  for (var i = 0; i < line.length; i++) {
    final cu = line.codeUnitAt(i);
    if (cu == 0x5C || cu == 0x60 || cu == 0x24) return true;
  }
  return false;
}

/// Parses a GFM table delimiter row into unmodifiable column alignments, or `null`.
List<TextAlign>? computeTableDelimiterAlignments(
  String line,
  List<String> Function(String) slowSplit,
) {
  final trimmed = line.trim();
  if (!trimmed.contains('-')) return null;
  final cells = hasTableSpecialChars(trimmed)
      ? slowSplit(trimmed)
      : fastSplitTablePipeRow(trimmed);
  if (cells.isEmpty || cells.length > kMaxGfmTableColumns) return null;
  final aligns = <TextAlign>[];
  for (final cell in cells) {
    final align = _parseDelimiterCell(cell);
    if (align == null) return null;
    aligns.add(align);
  }
  return List<TextAlign>.unmodifiable(aligns);
}

/// Parses a GFM pipe table with bounded column, row, and cell caps.
(MdSpanBlock, int)? tryParseTableSpan(
  String source,
  List<MdScannedLine> lines,
  int startIndex, {
  required int baseOffset,
  required MdParserCaches caches,
  required bool Function(int idx) startsOtherBlock,
  MdBlockWorkCounter? work,
}) {
  final headerLine = lines[startIndex];
  if (!headerLine.text.contains('|') || startIndex + 1 >= lines.length) {
    return null;
  }
  final alignments = caches.parseTableDelimiter(
    lines[startIndex + 1].text,
    splitGfmTableRow,
  );
  if (alignments == null ||
      alignments.isEmpty ||
      alignments.length > kMaxGfmTableColumns) {
    return null;
  }
  final headers = caches.splitTableRow(headerLine.text, splitGfmTableRow);
  if (headers.length != alignments.length) return null;

  final maxRows = math.min(
    kMaxGfmTableRows,
    kMaxGfmTableCells ~/ headers.length,
  );
  final rawTableLines = <String>[headerLine.text, lines[startIndex + 1].text];
  final rows = <List<String>>[];
  var i = startIndex + 2;
  while (i < lines.length &&
      !lines[i].isBlank &&
      lines[i].text.contains('|') &&
      !startsOtherBlock(i)) {
    final rowText = lines[i].text;
    work?.steps += rowText.length + 1;
    if (rows.length < maxRows) {
      rawTableLines.add(rowText);
      rows.add(
        _normalizeTableRow(
          caches.splitTableRow(rowText, splitGfmTableRow),
          headers.length,
        ),
      );
    }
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

String _trimOuterTablePipes(String line) {
  var s = line.trim();
  if (s.startsWith('|')) s = s.substring(1);
  if (s.endsWith('|') && !_isEscapedPipeAt(s, s.length - 1)) {
    s = s.substring(0, s.length - 1);
  }
  return s;
}

int _writeEscapedTableChar(String s, int i, StringBuffer buf) {
  final next = s.codeUnitAt(i + 1);
  if (next == 0x7C) {
    buf.writeCharCode(0x7C);
  } else {
    buf.writeCharCode(0x5C);
    buf.writeCharCode(next);
  }
  return i + 2;
}

(int, int) _writeTableBackticks(
  String s,
  int i,
  int backticks,
  StringBuffer buf,
) {
  var run = 0;
  while (i + run < s.length && s.codeUnitAt(i + run) == 0x60) {
    run++;
  }
  final next = backticks == 0 ? run : (backticks == run ? 0 : backticks);
  buf.write(s.substring(i, i + run));
  return (next, i + run);
}

bool _isEscapedPipeAt(String s, int idx) {
  var slashes = 0;
  var k = idx - 1;
  while (k >= 0 && s.codeUnitAt(k) == 0x5C) {
    slashes++;
    k--;
  }
  return slashes.isOdd;
}

TextAlign? _parseDelimiterCell(String cell) {
  if (cell.isEmpty) return null;
  final startColon = cell.codeUnitAt(0) == 0x3A;
  final endColon = cell.codeUnitAt(cell.length - 1) == 0x3A;
  final from = startColon ? 1 : 0;
  final to = endColon ? cell.length - 1 : cell.length;
  if (to <= from) return null;
  for (var i = from; i < to; i++) {
    if (cell.codeUnitAt(i) != 0x2D) return null;
  }
  if (startColon && endColon) return TextAlign.center;
  if (endColon) return TextAlign.end;
  return TextAlign.start;
}

List<String> _normalizeTableRow(List<String> row, int cols) {
  if (row.length < cols) {
    return <String>[...row, for (var k = row.length; k < cols; k++) ''];
  }
  if (row.length > cols) return row.sublist(0, cols);
  return row;
}

/// Returns true when lines `[i]` and `[i + 1]` form a valid GFM pipe-table header + delimiter pair.
bool startsGfmTableAt(List<MdScannedLine> lines, int i, MdParserCaches caches) {
  final line = lines[i];
  if (!line.text.contains('|') ||
      i + 1 >= lines.length ||
      !lines[i + 1].text.contains('-')) {
    return false;
  }
  final aligns = caches.parseTableDelimiter(
    lines[i + 1].text,
    splitGfmTableRow,
  );
  if (aligns == null || aligns.isEmpty || aligns.length > kMaxGfmTableColumns) {
    return false;
  }
  return caches.splitTableRow(line.text, splitGfmTableRow).length ==
      aligns.length;
}
