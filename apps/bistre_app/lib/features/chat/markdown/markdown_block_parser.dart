import 'dart:ui' show TextAlign;

import 'markdown_inline_parser.dart';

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
    required this.code,
    this.info = '',
    this.open = false,
    this.fenceChar = '`',
    this.fenceLen = 3,
  });

  final String language;
  final String info;
  final String code;
  final bool open;
  final String fenceChar;
  final int fenceLen;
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

const int _kMaxBlockDepth = 6;
final RegExp _kTableRulePattern = RegExp(r'^:?-{1,}:?$');
final RegExp _kAtxHeadingPattern = RegExp(r'^(#{1,6})(?:[ \t]+(.*?))?[ \t]*$');
final RegExp _kTrailingHashes = RegExp(r'[ \t]+#+[ \t]*$');
final RegExp _kRulePattern = RegExp(r'^([-*_])(?:[ \t]*\1){2,}[ \t]*$');
final RegExp _kSetextH1 = RegExp(r'^=+[ \t]*$');
final RegExp _kSetextH2 = RegExp(r'^-+[ \t]*$');
final RegExp _kFenceOpen = RegExp(r'^([ ]{0,3})(`{3,}|~{3,})(.*)$');
final RegExp _kBulletStart = RegExp(r'^([ ]*)([-*+])(?:[ \t]+(.*)|$)');
final RegExp _kOrderedStart = RegExp(r'^([ ]*)(\d{1,9})([.)])(?:[ \t]+(.*)|$)');
final RegExp _kTaskPrefix = RegExp(r'^\[([ xX])\][ \t]+(.*)$');
final RegExp _kCalloutMarker = RegExp(
  r'^\[!(NOTE|TIP|IMPORTANT|WARNING|CAUTION)\][ \t]*$',
  caseSensitive: false,
);
final RegExp _kRefDefPattern = RegExp(
  r'^[ ]{0,3}\[([^\]\n]+)\]:[ \t]*<?([^\s>]+)>?(?:[ \t]+(?:"([^"\n]*)"|'
  r"'([^'\n]*)'|\(([^)\n]*)\)))?[ \t]*$",
);
final RegExp _kDetailsOpen = RegExp(r'^<details\b[^>]*>', caseSensitive: false);
final RegExp _kDetailsClose = RegExp(r'</details>', caseSensitive: false);
final RegExp _kSummaryTag = RegExp(
  r'<summary\b[^>]*>([\s\S]*?)</summary>',
  caseSensitive: false,
);

/// Splits a GFM pipe table row into cells while preserving escaped pipes (`\|`)
/// and pipes inside inline code spans (`` `a | b` ``).
List<String> splitGfmTableRow(String line) {
  var s = line.trim();
  if (s.startsWith('|')) s = s.substring(1);
  if (s.endsWith('|') && !_isEscapedAt(s, s.length - 1)) {
    s = s.substring(0, s.length - 1);
  }
  final cells = <String>[];
  final buf = StringBuffer();
  var i = 0;
  var backticks = 0;
  while (i < s.length) {
    final cu = s.codeUnitAt(i);
    if (cu == 0x5C /* \ */ && backticks == 0 && i + 1 < s.length) {
      final next = s.codeUnitAt(i + 1);
      if (next == 0x7C /* | */ ) {
        buf.writeCharCode(0x7C);
        i += 2;
        continue;
      }
      buf.writeCharCode(cu);
      buf.writeCharCode(next);
      i += 2;
      continue;
    }
    if (cu == 0x60 /* ` */ ) {
      var run = 0;
      while (i + run < s.length && s.codeUnitAt(i + run) == 0x60) {
        run++;
      }
      if (backticks == 0) {
        backticks = run;
      } else if (backticks == run) {
        backticks = 0;
      }
      buf.write(s.substring(i, i + run));
      i += run;
      continue;
    }
    if (cu == 0x7C /* | */ && backticks == 0) {
      cells.add(buf.toString().trim());
      buf.clear();
      i++;
      continue;
    }
    buf.writeCharCode(cu);
    i++;
  }
  cells.add(buf.toString().trim());
  return cells;
}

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
  final trimmed = line.trim();
  if (!trimmed.contains('|') && !trimmed.contains('-')) return false;
  if (!trimmed.contains('-')) return false;
  final cells = splitGfmTableRow(trimmed);
  if (cells.isEmpty || cells.length != expectedCols) return false;
  return cells.every(_kTableRulePattern.hasMatch);
}

List<TextAlign> parseGfmTableAlignments(String sepLine) =>
    splitGfmTableRow(sepLine)
        .map((c) {
          final start = c.startsWith(':');
          final end = c.endsWith(':');
          if (start && end) return TextAlign.center;
          if (end) return TextAlign.end;
          return TextAlign.start;
        })
        .toList(growable: false);

/// Checks whether [line] is a valid closing fence for [fenceChar] of length >= [fenceLen].
bool isClosingFenceLine(String line, String fenceChar, int fenceLen) {
  final trimmed = line.trimLeft();
  if (line.length - trimmed.length > 3) return false;
  final charCode = fenceChar.codeUnitAt(0);
  var run = 0;
  while (run < trimmed.length && trimmed.codeUnitAt(run) == charCode) {
    run++;
  }
  if (run < fenceLen) return false;
  return trimmed.substring(run).trim().isEmpty;
}

/// Parses [source] into CommonMark + GFM + TeX blocks and records the clean streaming boundary.
ParsedBlocksResult parseMarkdownBlocksWithBoundary(
  String source, {
  int depth = 0,
  Map<String, MdLinkDef>? inheritedRefs,
}) {
  final normalized = source.contains('\r')
      ? source.replaceAll('\r\n', '\n').replaceAll('\r', '\n')
      : source;
  final lines = normalized.split('\n');
  final lineStarts = List<int>.filled(lines.length, 0);
  var pos = 0;
  for (var k = 0; k < lines.length; k++) {
    lineStarts[k] = pos;
    pos += lines[k].length + 1;
  }

  final refs = <String, MdLinkDef>{if (inheritedRefs != null) ...inheritedRefs};
  var foundLinkDefs = false;

  // Pre-scan top-level link reference definitions outside code fences so forward refs resolve.
  if (depth == 0 && normalized.contains(']:')) {
    var inFenceChar = '';
    var inFenceLen = 0;
    for (final line in lines) {
      if (inFenceChar.isNotEmpty) {
        if (isClosingFenceLine(line, inFenceChar, inFenceLen)) {
          inFenceChar = '';
          inFenceLen = 0;
        }
        continue;
      }
      final fm = _kFenceOpen.firstMatch(line);
      if (fm != null) {
        final f = fm.group(2)!;
        final info = fm.group(3)!;
        if (!(f.startsWith('`') && info.contains('`'))) {
          inFenceChar = f[0];
          inFenceLen = f.length;
          continue;
        }
      }
      final dm = _kRefDefPattern.firstMatch(line);
      if (dm != null) {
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
        foundLinkDefs = true;
      }
    }
  }

  final blocks = <MdBlock>[];
  var cleanSplitOffset = 0;
  var cleanBlockCount = 0;
  var i = 0;

  while (i < lines.length) {
    final line = lines[i];
    final trimmed = line.trim();
    if (trimmed.isEmpty) {
      if (blocks.isNotEmpty) {
        final nextStart = i + 1 < lines.length
            ? lineStarts[i + 1]
            : normalized.length;
        cleanSplitOffset = nextStart;
        cleanBlockCount = blocks.length;
      }
      i++;
      continue;
    }

    // Skip consumed link reference definitions.
    if (_kRefDefPattern.hasMatch(line)) {
      i++;
      continue;
    }

    // Block-level HTML comments `<!-- ... -->`.
    if (trimmed.startsWith('<!--')) {
      if (trimmed.contains('-->')) {
        i++;
        continue;
      }
      var end = i + 1;
      while (end < lines.length && !lines[end].contains('-->')) {
        end++;
      }
      if (end < lines.length) {
        i = end + 1;
        continue;
      }
    }

    // Collapsible `<details><summary>...</summary>...</details>` block.
    if (_kDetailsOpen.hasMatch(trimmed) && depth < _kMaxBlockDepth) {
      final parsed = _tryParseDetails(lines, i, depth, refs);
      if (parsed != null) {
        blocks.add(parsed.$1);
        i = parsed.$2;
        continue;
      }
    }

    // Display TeX math: `$$...$$` or `\[...\]`.
    if (trimmed.startsWith(r'$$') || trimmed.startsWith(r'\[')) {
      final isDollar = trimmed.startsWith(r'$$');
      final closeDelim = isDollar ? r'$$' : r'\]';
      final parsed = _parseMathBlock(lines, i, closeDelim);
      blocks.add(parsed.$1);
      i = parsed.$2;
      continue;
    }

    // Code fence (3+ backticks or 3+ tildes, matching fence length).
    final fenceMatch = _kFenceOpen.firstMatch(line);
    if (fenceMatch != null) {
      final indent = fenceMatch.group(1)!.length;
      final marker = fenceMatch.group(2)!;
      final fenceChar = marker[0];
      final fenceLen = marker.length;
      final info = fenceMatch.group(3)!.trim();
      // CommonMark §4.5: info string for backtick fences cannot contain backticks.
      if (!(fenceChar == '`' && info.contains('`'))) {
        final language = info.isEmpty ? '' : info.split(RegExp(r'\s+')).first;
        final codeLines = <String>[];
        i++;
        while (i < lines.length &&
            !isClosingFenceLine(lines[i], fenceChar, fenceLen)) {
          codeLines.add(_stripLeadingSpaces(lines[i], indent));
          i++;
        }
        final isOpen = i >= lines.length;
        if (!isOpen) i++;
        blocks.add(
          MdCodeBlock(
            language: language,
            info: info,
            code: codeLines.join('\n'),
            open: isOpen,
            fenceChar: fenceChar,
            fenceLen: fenceLen,
          ),
        );
        continue;
      }
    }

    // Thematic break (`---`, `***`, `___`).
    if (_kRulePattern.hasMatch(trimmed) &&
        line.length - line.trimLeft().length <= 3) {
      blocks.add(const MdRule());
      i++;
      continue;
    }

    // GFM pipe table: header line + valid separator line with matching column count.
    if (trimmed.contains('|') && i + 1 < lines.length) {
      final headers = splitGfmTableRow(lines[i]);
      if (headers.isNotEmpty &&
          isGfmTableSeparator(lines[i + 1], headers.length)) {
        final rawTableLines = <String>[lines[i], lines[i + 1]];
        final alignments = parseGfmTableAlignments(lines[i + 1]);
        final rows = <List<String>>[];
        i += 2;
        while (i < lines.length &&
            lines[i].trim().isNotEmpty &&
            lines[i].contains('|') &&
            !_startsOtherBlock(lines, i)) {
          rawTableLines.add(lines[i]);
          final row = splitGfmTableRow(lines[i]);
          if (row.length < headers.length) {
            rows.add(<String>[
              ...row,
              for (var k = row.length; k < headers.length; k++) '',
            ]);
          } else if (row.length > headers.length) {
            rows.add(row.sublist(0, headers.length));
          } else {
            rows.add(row);
          }
          i++;
        }
        blocks.add(
          MdTable(
            headers: headers,
            alignments: alignments,
            rows: rows,
            rawMarkdown: rawTableLines.join('\n'),
          ),
        );
        continue;
      }
    }

    // ATX headings (`#` through `######`).
    final headingMatch = _kAtxHeadingPattern.firstMatch(trimmed);
    if (headingMatch != null && line.length - line.trimLeft().length <= 3) {
      final level = headingMatch.group(1)!.length;
      final rawTitle = (headingMatch.group(2) ?? '')
          .replaceFirst(_kTrailingHashes, '')
          .trim();
      blocks.add(MdHeading(level: level, text: rawTitle));
      i++;
      continue;
    }

    // Blockquote (`>`) with recursive inner blocks and GFM callout detection.
    if (trimmed.startsWith('>') && line.length - line.trimLeft().length <= 3) {
      final quoteLines = <String>[];
      while (i < lines.length) {
        final left = lines[i].trimLeft();
        if (left.startsWith('>')) {
          final after = left.substring(1);
          quoteLines.add(after.startsWith(' ') ? after.substring(1) : after);
          i++;
        } else if (left.isNotEmpty &&
            quoteLines.isNotEmpty &&
            quoteLines.last.trim().isNotEmpty &&
            !_startsOtherBlock(lines, i)) {
          // CommonMark lazy continuation line inside blockquote paragraph.
          quoteLines.add(lines[i]);
          i++;
        } else {
          break;
        }
      }

      MdCalloutKind? callout;
      if (quoteLines.isNotEmpty) {
        final cm = _kCalloutMarker.firstMatch(quoteLines.first.trim());
        if (cm != null) {
          callout = _parseCalloutKind(cm.group(1)!);
          quoteLines.removeAt(0);
        }
      }
      final innerSource = quoteLines.join('\n');
      final innerBlocks = depth < _kMaxBlockDepth
          ? parseMarkdownBlocksWithBoundary(
              innerSource,
              depth: depth + 1,
              inheritedRefs: refs,
            ).blocks
          : <MdBlock>[
              if (innerSource.trim().isNotEmpty)
                MdParagraph(text: quoteLines.join(' ').trim()),
            ];
      if (innerBlocks.isNotEmpty || callout != null) {
        blocks.add(MdQuote(blocks: innerBlocks, calloutKind: callout));
      }
      continue;
    }

    // Bullet or ordered list (including nested sublists, multi-block items, and task checkboxes).
    final listMarker = _matchListLine(line);
    if (listMarker != null && listMarker.indent <= 3) {
      final parsed = _parseList(lines, i, listMarker, depth, refs);
      blocks.add(parsed.$1);
      i = parsed.$2;
      continue;
    }

    // Paragraph (also recognizes Setext headings `===` / `---` and hard line breaks).
    final paraBuf = StringBuffer();
    var paraLineCount = 0;
    var prevEndedHardBreak = false;
    var resolvedAsHeading = false;
    while (i < lines.length) {
      final rawLine = lines[i];
      final nextTrim = rawLine.trim();
      if (paraLineCount > 0) {
        // Setext heading underline right after paragraph text.
        if (rawLine.length - rawLine.trimLeft().length <= 3 &&
            (_kSetextH1.hasMatch(nextTrim) || _kSetextH2.hasMatch(nextTrim))) {
          blocks.add(
            MdHeading(
              level: _kSetextH1.hasMatch(nextTrim) ? 1 : 2,
              text: paraBuf.toString().trim(),
            ),
          );
          i++;
          resolvedAsHeading = true;
          break;
        }
        if (nextTrim.isEmpty || _startsOtherBlock(lines, i)) {
          break;
        }
      }
      if (paraLineCount > 0 && !prevEndedHardBreak) {
        paraBuf.write(' ');
      }
      // CommonMark §6.7 hard line breaks: 2+ trailing spaces or trailing `\`.
      if (rawLine.endsWith('  ')) {
        paraBuf
          ..write(rawLine.trim())
          ..write('\n');
        prevEndedHardBreak = true;
      } else if (rawLine.trimRight().endsWith(r'\') &&
          !_isEscapedAt(rawLine.trimRight(), rawLine.trimRight().length - 1)) {
        final tr = rawLine.trimRight();
        paraBuf
          ..write(tr.substring(0, tr.length - 1).trim())
          ..write('\n');
        prevEndedHardBreak = true;
      } else {
        paraBuf.write(nextTrim);
        prevEndedHardBreak = false;
      }
      paraLineCount++;
      i++;
    }
    if (!resolvedAsHeading && paraBuf.isNotEmpty) {
      blocks.add(MdParagraph(text: paraBuf.toString().trimRight()));
    }
  }

  return ParsedBlocksResult(
    blocks: blocks,
    refs: refs,
    cleanSplitOffset: cleanSplitOffset,
    cleanBlockCount: cleanBlockCount,
    foundLinkDefs: foundLinkDefs,
  );
}

bool _startsOtherBlock(List<String> lines, int i) {
  final line = lines[i];
  final trimmed = line.trim();
  if (trimmed.isEmpty) return true;
  if (_kRefDefPattern.hasMatch(line)) return true;
  if (_kDetailsOpen.hasMatch(trimmed)) return true;
  if (trimmed.startsWith(r'$$') || trimmed.startsWith(r'\[')) return true;
  final indent = line.length - line.trimLeft().length;
  if (indent <= 3) {
    if (_kFenceOpen.hasMatch(line)) return true;
    if (_kRulePattern.hasMatch(trimmed)) return true;
    if (_kAtxHeadingPattern.hasMatch(trimmed)) return true;
    if (trimmed.startsWith('>')) return true;
    if (_matchListLine(line) != null) return true;
  }
  if (trimmed.contains('|') && i + 1 < lines.length) {
    final headers = splitGfmTableRow(line);
    if (headers.isNotEmpty &&
        isGfmTableSeparator(lines[i + 1], headers.length)) {
      return true;
    }
  }
  return false;
}

(MdMathBlock, int) _parseMathBlock(
  List<String> lines,
  int startIndex,
  String closeDelim,
) {
  var i = startIndex;
  final trimmed = lines[i].trim();
  if (trimmed.length >= 4 && trimmed.endsWith(closeDelim)) {
    final inner = trimmed.substring(2, trimmed.length - 2).trim();
    return (MdMathBlock(latex: inner), i + 1);
  }
  final mathLines = <String>[];
  final firstRest = trimmed.substring(2).trim();
  if (firstRest.isNotEmpty) mathLines.add(firstRest);
  i++;
  while (i < lines.length && !lines[i].trim().endsWith(closeDelim)) {
    mathLines.add(lines[i]);
    i++;
  }
  final isOpen = i >= lines.length;
  if (!isOpen) {
    final tail = lines[i].trim();
    final beforeClose = tail.substring(0, tail.length - 2).trim();
    if (beforeClose.isNotEmpty) mathLines.add(beforeClose);
    i++;
  }
  return (MdMathBlock(latex: mathLines.join('\n').trim(), open: isOpen), i);
}

(MdDetails, int)? _tryParseDetails(
  List<String> lines,
  int startIndex,
  int depth,
  Map<String, MdLinkDef> refs,
) {
  var i = startIndex;
  var nesting = 0;
  final collected = <String>[];
  while (i < lines.length) {
    final line = lines[i];
    if (_kDetailsOpen.hasMatch(line.trim())) nesting++;
    collected.add(line);
    if (_kDetailsClose.hasMatch(line)) {
      nesting--;
      if (nesting <= 0) {
        i++;
        break;
      }
    }
    i++;
  }
  if (nesting > 0) return null;
  var body = collected.join('\n');
  body = body.replaceFirst(_kDetailsOpen, '');
  final closeIdx = body.lastIndexOf(
    RegExp(r'</details>', caseSensitive: false),
  );
  if (closeIdx >= 0) {
    body = body.substring(0, closeIdx);
  }
  var summary = '';
  final sumMatch = _kSummaryTag.firstMatch(body);
  if (sumMatch != null) {
    summary = decodeHtmlEntities(sumMatch.group(1)!.trim());
    body = body.replaceRange(sumMatch.start, sumMatch.end, '');
  }
  final inner = parseMarkdownBlocksWithBoundary(
    body.trim(),
    depth: depth + 1,
    inheritedRefs: refs,
  ).blocks;
  return (MdDetails(summary: summary, blocks: inner), i);
}

final class _ListLineMatch {
  const _ListLineMatch({
    required this.indent,
    required this.contentIndent,
    required this.ordered,
    required this.marker,
    required this.orderNumber,
    required this.rest,
  });

  final int indent;
  final int contentIndent;
  final bool ordered;
  final String marker;
  final int orderNumber;
  final String rest;
}

_ListLineMatch? _matchListLine(String line) {
  final bm = _kBulletStart.firstMatch(line);
  if (bm != null) {
    final indent = bm.group(1)!.length;
    final rest = bm.group(3) ?? '';
    return _ListLineMatch(
      indent: indent,
      contentIndent: indent + 2,
      ordered: false,
      marker: '•',
      orderNumber: 0,
      rest: rest,
    );
  }
  final om = _kOrderedStart.firstMatch(line);
  if (om != null) {
    final indent = om.group(1)!.length;
    final digits = om.group(2)!;
    final punct = om.group(3)!;
    final rest = om.group(4) ?? '';
    final numVal = int.tryParse(digits) ?? 1;
    return _ListLineMatch(
      indent: indent,
      contentIndent: indent + digits.length + punct.length + 1,
      ordered: true,
      marker: '$digits.',
      orderNumber: numVal,
      rest: rest,
    );
  }
  return null;
}

(MdList, int) _parseList(
  List<String> lines,
  int startIndex,
  _ListLineMatch firstMatch,
  int depth,
  Map<String, MdLinkDef> refs,
) {
  final ordered = firstMatch.ordered;
  final startNum = ordered ? firstMatch.orderNumber : 1;
  final baseIndent = firstMatch.indent;
  final items = <MdListItem>[];
  var tight = true;
  var i = startIndex;

  while (i < lines.length) {
    final cur = _matchListLine(lines[i]);
    if (cur == null || cur.ordered != ordered || cur.indent != baseIndent) {
      break;
    }

    bool? checked;
    var firstRest = cur.rest;
    if (!ordered) {
      final taskMatch = _kTaskPrefix.firstMatch(firstRest);
      if (taskMatch != null) {
        checked = taskMatch.group(1)!.toLowerCase() == 'x';
        firstRest = taskMatch.group(2)!;
      }
    }

    final itemLines = <String>[firstRest];
    final minContentIndent = cur.contentIndent;
    i++;
    var sawBlankInside = false;
    var inFenceChar = '';
    var inFenceLen = 0;

    while (i < lines.length) {
      final raw = lines[i];
      final trimmed = raw.trim();

      if (inFenceChar.isNotEmpty) {
        final dedented = _stripLeadingSpaces(raw, minContentIndent);
        itemLines.add(dedented);
        if (isClosingFenceLine(dedented, inFenceChar, inFenceLen)) {
          inFenceChar = '';
          inFenceLen = 0;
        }
        i++;
        continue;
      }

      if (trimmed.isEmpty) {
        // Look ahead to see if the list continues after blank lines.
        var peek = i + 1;
        while (peek < lines.length && lines[peek].trim().isEmpty) {
          peek++;
        }
        if (peek >= lines.length) {
          i = peek;
          break;
        }
        final nextLine = lines[peek];
        final nextIndent = _leadingSpaces(nextLine);
        final nextMarker = _matchListLine(nextLine);
        if (nextMarker != null &&
            nextMarker.ordered == ordered &&
            nextMarker.indent == baseIndent) {
          tight = false;
          i = peek;
          break;
        }
        if (nextIndent >= minContentIndent) {
          tight = false;
          sawBlankInside = true;
          itemLines.add('');
          i++;
          continue;
        }
        break;
      }

      final leading = _leadingSpaces(raw);
      final nextMarker = _matchListLine(raw);
      if (nextMarker != null &&
          nextMarker.indent <= baseIndent &&
          leading <= baseIndent + 1) {
        break;
      }
      if (leading >= minContentIndent) {
        final dedented = _stripLeadingSpaces(raw, minContentIndent);
        final fm = _kFenceOpen.firstMatch(dedented);
        if (fm != null) {
          final f = fm.group(2)!;
          if (!(f.startsWith('`') && fm.group(3)!.contains('`'))) {
            inFenceChar = f[0];
            inFenceLen = f.length;
          }
        }
        itemLines.add(dedented);
        i++;
        continue;
      }
      // Sublist indented by at least 2 spaces relative to parent marker.
      if (nextMarker != null && nextMarker.indent > baseIndent) {
        itemLines.add(_stripLeadingSpaces(raw, baseIndent + 2));
        i++;
        continue;
      }
      // Lazy continuation line of the current item paragraph (only if no blank line preceded).
      if (!sawBlankInside && !_startsOtherBlock(lines, i)) {
        itemLines.add(trimmed);
        i++;
        continue;
      }
      break;
    }

    final itemSource = itemLines.join('\n');
    final itemBlocks = depth < _kMaxBlockDepth
        ? parseMarkdownBlocksWithBoundary(
            itemSource,
            depth: depth + 1,
            inheritedRefs: refs,
          ).blocks
        : <MdBlock>[
            if (itemSource.trim().isNotEmpty)
              MdParagraph(text: itemSource.trim()),
          ];
    items.add(
      MdListItem(
        marker: cur.marker,
        checked: checked,
        blocks: itemBlocks.isEmpty
            ? const <MdBlock>[MdParagraph(text: '')]
            : itemBlocks,
      ),
    );
  }

  return (
    MdList(ordered: ordered, start: startNum, tight: tight, items: items),
    i,
  );
}

MdCalloutKind _parseCalloutKind(String raw) => switch (raw.toUpperCase()) {
  'TIP' => MdCalloutKind.tip,
  'IMPORTANT' => MdCalloutKind.important,
  'WARNING' => MdCalloutKind.warning,
  'CAUTION' => MdCalloutKind.caution,
  _ => MdCalloutKind.note,
};

int _leadingSpaces(String line) {
  var count = 0;
  while (count < line.length && line.codeUnitAt(count) == 0x20) {
    count++;
  }
  return count;
}

String _stripLeadingSpaces(String line, int maxSpaces) {
  var count = 0;
  while (count < maxSpaces &&
      count < line.length &&
      line.codeUnitAt(count) == 0x20) {
    count++;
  }
  return line.substring(count);
}
