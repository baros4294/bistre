/// Deterministic work/step counter for Markdown block and streaming parsers.
final class MdBlockWorkCounter {
  int steps = 0;
}

/// Inline syntax presence flags computed during block scanning with an O(1) plain early exit.
final class MdInlineFlags {
  const MdInlineFlags({
    required this.hasCode,
    required this.hasMath,
    required this.hasLink,
    required this.hasEscape,
  });

  static const MdInlineFlags plain = MdInlineFlags(
    hasCode: false,
    hasMath: false,
    hasLink: false,
    hasEscape: false,
  );

  final bool hasCode;
  final bool hasMath;
  final bool hasLink;
  final bool hasEscape;

  bool get isPlain => !hasCode && !hasMath && !hasLink && !hasEscape;

  @override
  bool operator ==(Object other) =>
      other is MdInlineFlags &&
      hasCode == other.hasCode &&
      hasMath == other.hasMath &&
      hasLink == other.hasLink &&
      hasEscape == other.hasEscape;

  @override
  int get hashCode => Object.hash(hasCode, hasMath, hasLink, hasEscape);
}

/// Scans [raw] once for inline delimiter characters (`\``, `$`, `[`, `\`).
MdInlineFlags scanInlineFlags(String raw) {
  var hasCode = false;
  var hasMath = false;
  var hasLink = false;
  var hasEscape = false;
  for (var i = 0; i < raw.length; i++) {
    switch (raw.codeUnitAt(i)) {
      case 0x60:
        hasCode = true;
      case 0x24:
        hasMath = true;
      case 0x5B:
        hasLink = true;
      case 0x5C:
        hasEscape = true;
    }
  }
  if (!hasCode && !hasMath && !hasLink && !hasEscape) {
    return MdInlineFlags.plain;
  }
  return MdInlineFlags(
    hasCode: hasCode,
    hasMath: hasMath,
    hasLink: hasLink,
    hasEscape: hasEscape,
  );
}

/// Immutable line slice plus precomputed O(1) leading-column and first-character classification.
final class MdScannedLine {
  const MdScannedLine({
    required this.startOffset,
    required this.endOffset,
    required this.contentEnd,
    required this.text,
    required this.leadingCols,
    required this.firstNonSpaceIdx,
    required this.firstNonSpaceChar,
  });

  final int startOffset;
  final int endOffset;
  final int contentEnd;
  final String text;
  final int leadingCols;
  final int firstNonSpaceIdx;
  final int firstNonSpaceChar;

  bool get isBlank => firstNonSpaceChar == 0;
}

/// Single-pass line scanner supporting `\n`, `\r\n`, and bare `\r` with 4-column tab stops.
List<MdScannedLine> scanMarkdownLines(
  String text, {
  int baseOffset = 0,
  int startOffset = 0,
  int? endOffset,
  MdBlockWorkCounter? work,
}) {
  final len = endOffset ?? text.length;
  if (startOffset >= len) return const <MdScannedLine>[];
  final lines = <MdScannedLine>[];
  var pos = startOffset;
  while (pos < len) {
    final start = pos;
    var contentEnd = pos;
    while (contentEnd < len) {
      final cu = text.codeUnitAt(contentEnd);
      if (cu == 0x0A || cu == 0x0D) break;
      contentEnd++;
    }
    var end = contentEnd;
    if (end < len) {
      final nl = text.codeUnitAt(end);
      end++;
      if (nl == 0x0D && end < len && text.codeUnitAt(end) == 0x0A) {
        end++;
      }
    }
    work?.steps += (end - start) + 1;
    lines.add(
      _classifyScannedLine(
        baseOffset + start,
        baseOffset + end,
        baseOffset + contentEnd,
        text.substring(start, contentEnd),
      ),
    );
    pos = end;
  }
  return lines;
}

MdScannedLine _classifyScannedLine(
  int startOffset,
  int endOffset,
  int contentEnd,
  String lineText,
) {
  if (lineText.isEmpty) {
    return MdScannedLine(
      startOffset: startOffset,
      endOffset: endOffset,
      contentEnd: contentEnd,
      text: lineText,
      leadingCols: 0,
      firstNonSpaceIdx: 0,
      firstNonSpaceChar: 0,
    );
  }
  final first = lineText.codeUnitAt(0);
  if (first != 0x20 && first != 0x09) {
    return MdScannedLine(
      startOffset: startOffset,
      endOffset: endOffset,
      contentEnd: contentEnd,
      text: lineText,
      leadingCols: 0,
      firstNonSpaceIdx: 0,
      firstNonSpaceChar: first,
    );
  }
  var cols = 0;
  var idx = 0;
  while (idx < lineText.length) {
    final cu = lineText.codeUnitAt(idx);
    if (cu == 0x20) {
      cols++;
    } else if (cu == 0x09) {
      cols += 4 - (cols & 3);
    } else {
      return MdScannedLine(
        startOffset: startOffset,
        endOffset: endOffset,
        contentEnd: contentEnd,
        text: lineText,
        leadingCols: cols,
        firstNonSpaceIdx: idx,
        firstNonSpaceChar: cu,
      );
    }
    idx++;
  }
  return MdScannedLine(
    startOffset: startOffset,
    endOffset: endOffset,
    contentEnd: contentEnd,
    text: lineText,
    leadingCols: cols,
    firstNonSpaceIdx: idx,
    firstNonSpaceChar: 0,
  );
}

/// Strips up to [targetCols] leading visual columns (expanding 4-col tab stops when present).
String dedentColumns(String line, int targetCols) {
  if (targetCols <= 0 || line.isEmpty) return line;
  var cols = 0;
  var idx = 0;
  while (idx < line.length && cols < targetCols) {
    final cu = line.codeUnitAt(idx);
    if (cu == 0x20) {
      cols++;
      idx++;
    } else if (cu == 0x09) {
      final nextCols = cols + (4 - (cols & 3));
      idx++;
      if (nextCols > targetCols) {
        return '${' ' * (nextCols - targetCols)}${line.substring(idx)}';
      }
      cols = nextCols;
    } else {
      break;
    }
  }
  return line.substring(idx);
}

/// Parsed fenced-code opening line metadata.
final class MdFenceOpenInfo {
  const MdFenceOpenInfo({
    required this.leadingCols,
    required this.fenceChar,
    required this.fenceCodeUnit,
    required this.fenceLen,
    required this.info,
    required this.lang,
  });

  final int leadingCols;
  final String fenceChar;
  final int fenceCodeUnit;
  final int fenceLen;
  final String info;
  final String lang;
}

/// Matches a CommonMark fenced code opener (`>= 3` backticks or tildes at `cols <= 3`).
MdFenceOpenInfo? matchFenceOpen(MdScannedLine line) {
  final ch = line.firstNonSpaceChar;
  if (line.leadingCols > 3 || (ch != 0x60 && ch != 0x7E)) return null;
  final s = line.text;
  var end = line.firstNonSpaceIdx;
  while (end < s.length && s.codeUnitAt(end) == ch) {
    end++;
  }
  final fenceLen = end - line.firstNonSpaceIdx;
  if (fenceLen < 3) return null;
  final rawInfo = s.substring(end);
  if (ch == 0x60 && rawInfo.contains('`')) return null;
  final info = rawInfo.trim();
  return MdFenceOpenInfo(
    leadingCols: line.leadingCols,
    fenceChar: ch == 0x60 ? '`' : '~',
    fenceCodeUnit: ch,
    fenceLen: fenceLen,
    info: info,
    lang: _firstWord(info),
  );
}

String _firstWord(String info) {
  if (info.isEmpty) return '';
  for (var i = 0; i < info.length; i++) {
    final cu = info.codeUnitAt(i);
    if (cu == 0x20 || cu == 0x09) return info.substring(0, i);
  }
  return info;
}

/// Checks a closing fence line for [fenceCodeUnit] of length `>= fenceLen` at `cols <= 3`.
bool isClosingFenceScanned(
  MdScannedLine line,
  int fenceCodeUnit,
  int fenceLen,
) {
  if (line.leadingCols > 3 || line.firstNonSpaceChar != fenceCodeUnit) {
    return false;
  }
  final s = line.text;
  var idx = line.firstNonSpaceIdx;
  while (idx < s.length && s.codeUnitAt(idx) == fenceCodeUnit) {
    idx++;
  }
  if (idx - line.firstNonSpaceIdx < fenceLen) return false;
  while (idx < s.length) {
    final cu = s.codeUnitAt(idx);
    if (cu != 0x20 && cu != 0x09) return false;
    idx++;
  }
  return true;
}

/// Matches an ATX heading (`1..6` `#` followed by space/tab/EOL) and strips closing `#` runs.
({int level, String text})? matchAtxHeadingScanned(MdScannedLine line) {
  if (line.leadingCols > 3 || line.firstNonSpaceChar != 0x23) return null;
  final s = line.text;
  var idx = line.firstNonSpaceIdx;
  while (idx < s.length && s.codeUnitAt(idx) == 0x23) {
    idx++;
  }
  final level = idx - line.firstNonSpaceIdx;
  if (level < 1 || level > 6) return null;
  if (idx < s.length) {
    final next = s.codeUnitAt(idx);
    if (next != 0x20 && next != 0x09) return null;
  }
  return (level: level, text: _stripClosingHashes(s.substring(idx).trim()));
}

String _stripClosingHashes(String raw) {
  if (raw.isEmpty || raw.codeUnitAt(raw.length - 1) != 0x23) return raw;
  var end = raw.length;
  while (end > 0 && raw.codeUnitAt(end - 1) == 0x23) {
    end--;
  }
  if (end == 0) return '';
  final before = raw.codeUnitAt(end - 1);
  if (before != 0x20 && before != 0x09) return raw;
  return raw.substring(0, end).trimRight();
}

/// Matches a thematic break (`>= 3` matching `-`/`*`/`_` ignoring spaces/tabs at `cols <= 3`).
bool isThematicBreakScanned(MdScannedLine line) {
  final ch = line.firstNonSpaceChar;
  if (line.leadingCols > 3 || (ch != 0x2D && ch != 0x2A && ch != 0x5F)) {
    return false;
  }
  final s = line.text;
  var count = 0;
  for (var i = line.firstNonSpaceIdx; i < s.length; i++) {
    final cu = s.codeUnitAt(i);
    if (cu == ch) {
      count++;
    } else if (cu != 0x20 && cu != 0x09) {
      return false;
    }
  }
  return count >= 3;
}

/// Returns `1` for Setext `===`, `2` for Setext `---`, or `0` otherwise.
int matchSetextUnderlineScanned(MdScannedLine line) {
  final ch = line.firstNonSpaceChar;
  if (line.leadingCols > 3 || (ch != 0x3D && ch != 0x2D)) return 0;
  final s = line.text;
  var i = line.firstNonSpaceIdx;
  while (i < s.length && s.codeUnitAt(i) == ch) {
    i++;
  }
  while (i < s.length) {
    final cu = s.codeUnitAt(i);
    if (cu != 0x20 && cu != 0x09) return 0;
    i++;
  }
  return ch == 0x3D ? 1 : 2;
}

/// Parsed list marker with exact CommonMark `contentCol` clamping (`> 4` spaces after marker).
final class MdListMarkerInfo {
  const MdListMarkerInfo({
    required this.leadingCols,
    required this.contentCol,
    required this.ordered,
    required this.markerChar,
    required this.displayMarker,
    required this.orderNumber,
    required this.rest,
  });

  final int leadingCols;
  final int contentCol;
  final bool ordered;
  final String markerChar;
  final String displayMarker;
  final int orderNumber;
  final String rest;
}

/// Matches an unordered (`-`/`*`/`+`) or ordered (`0-9{1,9}[.)]`) list marker at any indent.
MdListMarkerInfo? matchListLineScanned(MdScannedLine line) {
  final ch = line.firstNonSpaceChar;
  if (ch == 0) return null;
  if (ch == 0x2D || ch == 0x2A || ch == 0x2B) {
    return _finishListMarker(
      line,
      markerEndIdx: line.firstNonSpaceIdx + 1,
      ordered: false,
      markerChar: String.fromCharCode(ch),
      displayMarker: '•',
      orderNumber: 0,
    );
  }
  if (ch < 0x30 || ch > 0x39) return null;
  final s = line.text;
  var idx = line.firstNonSpaceIdx;
  while (idx < s.length &&
      s.codeUnitAt(idx) >= 0x30 &&
      s.codeUnitAt(idx) <= 0x39) {
    idx++;
  }
  final digitsLen = idx - line.firstNonSpaceIdx;
  if (digitsLen < 1 || digitsLen > 9 || idx >= s.length) return null;
  final punct = s.codeUnitAt(idx);
  if (punct != 0x2E && punct != 0x29) return null;
  final digits = s.substring(line.firstNonSpaceIdx, idx);
  return _finishListMarker(
    line,
    markerEndIdx: idx + 1,
    ordered: true,
    markerChar: punct == 0x2E ? '.' : ')',
    displayMarker: '$digits.',
    orderNumber: int.tryParse(digits) ?? 1,
  );
}

MdListMarkerInfo? _finishListMarker(
  MdScannedLine line, {
  required int markerEndIdx,
  required bool ordered,
  required String markerChar,
  required String displayMarker,
  required int orderNumber,
}) {
  final s = line.text;
  final markerEndCol =
      line.leadingCols + (markerEndIdx - line.firstNonSpaceIdx);
  if (markerEndIdx >= s.length) {
    return MdListMarkerInfo(
      leadingCols: line.leadingCols,
      contentCol: markerEndCol + 1,
      ordered: ordered,
      markerChar: markerChar,
      displayMarker: displayMarker,
      orderNumber: orderNumber,
      rest: '',
    );
  }
  final next = s.codeUnitAt(markerEndIdx);
  if (next != 0x20 && next != 0x09) return null;
  var col = markerEndCol;
  var idx = markerEndIdx;
  while (idx < s.length) {
    final cu = s.codeUnitAt(idx);
    if (cu == 0x20) {
      col++;
    } else if (cu == 0x09) {
      col += 4 - (col & 3);
    } else {
      break;
    }
    idx++;
  }
  final spacesAfter = col - markerEndCol;
  final useClamped = idx >= s.length || spacesAfter > 4;
  final contentCol = useClamped ? markerEndCol + 1 : col;
  final rest = idx >= s.length
      ? ''
      : (spacesAfter > 4
            ? '${' ' * (spacesAfter - 1)}${s.substring(idx)}'
            : s.substring(idx));
  return MdListMarkerInfo(
    leadingCols: line.leadingCols,
    contentCol: contentCol,
    ordered: ordered,
    markerChar: markerChar,
    displayMarker: displayMarker,
    orderNumber: orderNumber,
    rest: rest,
  );
}
