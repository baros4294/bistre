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
  bool noHtmlCommentClose = false, noDetailsClose = false;
  final Set<String> unclosedGenericTags = <String>{};
}

final RegExp _kHtmlOpenTag = RegExp(r'<([A-Za-z][A-Za-z0-9-]*)(?:[\s/>]|$)');
const String _kVoidHtmlTags =
    '|area|base|br|col|embed|hr|img|input|link|meta|param|source|track|wbr|';

/// Returns true when [line] starts an HTML comment or block tag at `cols <= 3`.
bool startsHtmlBlockLine(MdScannedLine line) {
  if (line.leadingCols > 3 || line.firstNonSpaceChar != 0x3C) return false;
  final idx = line.firstNonSpaceIdx;
  return line.text.startsWith('<!--', idx) ||
      _kHtmlOpenTag.matchAsPrefix(line.text, idx) != null;
}

/// Parses an HTML comment (`<!-- ... -->`), `<details>`, or generic `<tag>...</tag>` block.
(MdSpanBlock, int)? tryParseHtmlSpan(
  MdBlockEnv env,
  int startIndex, {
  MdHtmlScanState? htmlState,
}) {
  final state = htmlState ?? MdHtmlScanState();
  final line = env.lines[startIndex];
  final idx = line.firstNonSpaceIdx;
  if (line.text.startsWith('<!--', idx)) {
    return _parseHtmlComment(env, startIndex, state);
  }
  final m = _kHtmlOpenTag.matchAsPrefix(line.text, idx);
  if (m == null) return null;
  final tag = m.group(1)!.toLowerCase();
  if (tag == 'details' && env.depth < kMaxMarkdownBlockDepth) {
    return _parseDetailsSpan(env, startIndex, state);
  }
  return _parseGenericHtmlTag(env, startIndex, tag, state);
}

(int, int) _scanBalancedHtmlTag(MdBlockEnv env, int startIndex, String tag) {
  var i = startIndex, nesting = 0;
  while (i < env.lines.length) {
    final text = env.lines[i].text;
    env.work?.steps += text.length + 1;
    nesting += _countHtmlTag(text, tag, closing: false);
    nesting -= _countHtmlTag(text, tag, closing: true);
    i++;
    if (nesting <= 0) break;
  }
  return (i, nesting);
}

(MdSpanBlock, int) _parseGenericHtmlTag(
  MdBlockEnv env,
  int startIndex,
  String tag,
  MdHtmlScanState htmlState,
) {
  final lines = env.lines;
  final selfClosed =
      _kVoidHtmlTags.contains('|$tag|') ||
      lines[startIndex].text.trimRight().endsWith('/>');
  final (i, nesting) = selfClosed
      ? (startIndex + 1, 0)
      : htmlState.unclosedGenericTags.contains(tag)
      ? (lines.length, 1)
      : _scanBalancedHtmlTag(env, startIndex, tag);
  if (!selfClosed && nesting > 0) htmlState.unclosedGenericTags.add(tag);
  final closed = selfClosed || nesting <= 0;
  return internMdSpan(
    env,
    startIndex,
    i - 1,
    i,
    kind: MdSpanKind.htmlBlock,
    meta: (tag, closed),
    closed: closed,
    buildBlock: (raw) => MdParagraph(text: raw.trim()),
    inlineFlags: env.caches.inlineFlagsFor,
  );
}

(MdSpanBlock, int) _parseHtmlComment(
  MdBlockEnv env,
  int startIndex,
  MdHtmlScanState htmlState,
) {
  final lines = env.lines;
  var i = startIndex;
  if (htmlState.noHtmlCommentClose) {
    i = lines.length;
  } else {
    while (i < lines.length && !lines[i].text.contains('-->')) {
      env.work?.steps += lines[i].text.length + 1;
      i++;
    }
    if (i >= lines.length) htmlState.noHtmlCommentClose = true;
  }
  final closed = i < lines.length;
  return internMdSpan(
    env,
    startIndex,
    closed ? i : lines.length - 1,
    closed ? i + 1 : lines.length,
    kind: MdSpanKind.htmlBlock,
    meta: ('!--', closed),
    closed: closed,
    buildBlock: (_) => null,
  );
}

(MdSpanBlock, int) _parseDetailsSpan(
  MdBlockEnv env,
  int startIndex,
  MdHtmlScanState htmlState,
) {
  final lines = env.lines;
  final (i, nesting) = htmlState.noDetailsClose
      ? (lines.length, 1)
      : _scanBalancedHtmlTag(env, startIndex, 'details');
  if (nesting > 0) htmlState.noDetailsClose = true;
  final collected = [for (var k = startIndex; k < i; k++) lines[k].text];
  final closed = nesting <= 0;
  return internMdSpan(
    env,
    startIndex,
    i - 1,
    i,
    kind: MdSpanKind.htmlBlock,
    meta: ('details', closed),
    closed: closed,
    inlineFlags: closed ? null : env.caches.inlineFlagsFor,
    buildBlock: (_) {
      if (!closed) return MdParagraph(text: collected.join(' ').trim());
      final (summary, strippedBody) = _extractDetailsSummary(
        _stripOuterDetailsTags(collected.join('\n')),
      );
      return MdDetails(
        summary: summary,
        blocks: parseNestedMdBlocks(strippedBody.trim(), env),
      );
    },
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
  final openStart = _indexOfHtmlTag(body, 'summary', 0, closing: false);
  if (openStart < 0) return ('', body);
  final openEnd = body.indexOf('>', openStart + 8);
  if (openEnd < 0) return ('', body);
  final closeStart = _indexOfHtmlTag(
    body,
    'summary',
    openEnd + 1,
    closing: true,
  );
  if (closeStart < 0) return ('', body);
  final closeEnd = body.indexOf('>', closeStart + 9);
  if (closeEnd < 0) return ('', body);
  final summary = decodeHtmlEntities(
    body.substring(openEnd + 1, closeStart).trim(),
  );
  final rest = body.substring(0, openStart) + body.substring(closeEnd + 1);
  return (summary, rest);
}

int _countHtmlTag(String text, String lowerTag, {required bool closing}) {
  var count = 0, pos = 0;
  final advance = lowerTag.length + (closing ? 2 : 1);
  while (pos < text.length) {
    final idx = _indexOfHtmlTag(text, lowerTag, pos, closing: closing);
    if (idx < 0) break;
    count++;
    pos = idx + advance;
  }
  return count;
}

int _indexOfHtmlTag(
  String text,
  String lowerTag,
  int from, {
  required bool closing,
}) {
  final needle = closing ? '</' : '<';
  var pos = from;
  while (pos < text.length) {
    final idx = text.indexOf(needle, pos);
    if (idx < 0) return -1;
    if (_matchesTagAt(text, idx, lowerTag, closing: closing)) return idx;
    pos = idx + needle.length;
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
