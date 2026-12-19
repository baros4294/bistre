import 'dart:ui' show TextAlign;

import 'markdown_block_parser.dart' show MdBlock, parseMarkdownSpanBlocks;
import 'markdown_inline_parser.dart' show MdLinkDef;
import 'markdown_line_scanner.dart';

export 'markdown_line_scanner.dart';

/// High-level structural kind tracked by the incremental Markdown block parser.
enum MdSpanKind {
  heading,
  hr,
  fencedCode,
  indentedCode,
  mathBlock,
  htmlBlock,
  blockquote,
  list,
  table,
  paragraph,
}

/// Immutable block content deduplicated by `(kind, raw, meta)` across streaming updates.
final class MdBlockContent {
  const MdBlockContent({
    required this.kind,
    required this.raw,
    required this.meta,
    required this.block,
    required this.inlineFlags,
    required this.closed,
  });

  final MdSpanKind kind;
  final String raw;
  final Object? meta;
  final MdBlock? block;
  final MdInlineFlags inlineFlags;
  final bool closed;
}

/// Offset-anchored Markdown block span referencing reusable [MdBlockContent].
final class MdSpanBlock {
  const MdSpanBlock({
    required this.start,
    required this.end,
    required this.content,
  });

  final int start;
  final int end;
  final MdBlockContent content;
}

/// Bounded per-session memoization tables for incremental Markdown parsing (evicted on cap/reset).
final class MdParserCaches {
  static const int maxContentEntries = 512;
  static const int maxBlockEntries = 512;
  static const int maxInlineFlagEntries = 512;
  static const int maxTableRowEntries = 256;
  static const int maxTableDelimiterEntries = 128;
  static const int maxChildBlockEntries = 128;

  final Map<(MdSpanKind, String, Object?), MdBlockContent> _content =
      <(MdSpanKind, String, Object?), MdBlockContent>{};
  final Map<(int, int, MdBlockContent), MdSpanBlock> _blocks =
      <(int, int, MdBlockContent), MdSpanBlock>{};
  final Map<String, MdInlineFlags> _inlineFlags = <String, MdInlineFlags>{};
  final Map<String, List<String>> _tableRows = <String, List<String>>{};
  final Map<String, List<TextAlign>?> _tableDelimiters =
      <String, List<TextAlign>?>{};
  final Map<(String, int), List<MdSpanBlock>> _childBlocks =
      <(String, int), List<MdSpanBlock>>{};

  int get totalEntries =>
      _content.length +
      _blocks.length +
      _inlineFlags.length +
      _tableRows.length +
      _tableDelimiters.length +
      _childBlocks.length;

  MdBlockContent internContent(
    MdSpanKind kind,
    String raw,
    Object? meta,
    MdBlockContent Function() build,
  ) {
    final key = (kind, raw, meta);
    final hit = _lruGet(_content, key);
    if (hit != null) return hit;
    final built = build();
    _lruPut(_content, key, built, maxContentEntries);
    return built;
  }

  MdSpanBlock internSpanBlock(int start, int end, MdBlockContent content) {
    final key = (start, end, content);
    final hit = _lruGet(_blocks, key);
    if (hit != null) return hit;
    final built = MdSpanBlock(start: start, end: end, content: content);
    _lruPut(_blocks, key, built, maxBlockEntries);
    return built;
  }

  MdInlineFlags inlineFlagsFor(String raw) {
    final hit = _lruGet(_inlineFlags, raw);
    if (hit != null) return hit;
    final computed = scanInlineFlags(raw);
    _lruPut(_inlineFlags, raw, computed, maxInlineFlagEntries);
    return computed;
  }

  List<String> splitTableRow(
    String line,
    List<String> Function(String) slowSplit,
  ) {
    final hit = _lruGet(_tableRows, line);
    if (hit != null) return hit;
    final parsed = _hasTableSpecialChars(line)
        ? slowSplit(line)
        : _fastPipeSplit(line);
    _lruPut(_tableRows, line, parsed, maxTableRowEntries);
    return parsed;
  }

  List<TextAlign>? parseTableDelimiter(
    String line,
    List<String> Function(String) slowSplit,
  ) {
    if (_tableDelimiters.containsKey(line)) {
      final hit = _tableDelimiters.remove(line);
      _tableDelimiters[line] = hit;
      return hit;
    }
    final parsed = _computeTableDelimiter(line, slowSplit);
    _lruPut(_tableDelimiters, line, parsed, maxTableDelimiterEntries);
    return parsed;
  }

  List<MdSpanBlock>? getChildBlocks(String inner, int depth) =>
      _lruGet(_childBlocks, (inner, depth));

  void putChildBlocks(String inner, int depth, List<MdSpanBlock> blocks) =>
      _lruPut(_childBlocks, (inner, depth), blocks, maxChildBlockEntries);

  void clear() {
    _content.clear();
    _blocks.clear();
    _inlineFlags.clear();
    _tableRows.clear();
    _tableDelimiters.clear();
    _childBlocks.clear();
  }
}

bool _hasTableSpecialChars(String line) {
  for (var i = 0; i < line.length; i++) {
    final cu = line.codeUnitAt(i);
    if (cu == 0x5C || cu == 0x60 || cu == 0x24) return true;
  }
  return false;
}

List<String> _fastPipeSplit(String line) {
  var s = line.trim();
  if (s.startsWith('|')) s = s.substring(1);
  if (s.endsWith('|')) s = s.substring(0, s.length - 1);
  final parts = s.split('|');
  return <String>[for (final p in parts) p.trim()];
}

List<TextAlign>? _computeTableDelimiter(
  String line,
  List<String> Function(String) slowSplit,
) {
  final trimmed = line.trim();
  if (!trimmed.contains('-')) return null;
  final cells = _hasTableSpecialChars(trimmed)
      ? slowSplit(trimmed)
      : _fastPipeSplit(trimmed);
  if (cells.isEmpty) return null;
  final aligns = <TextAlign>[];
  for (final cell in cells) {
    final align = _parseDelimiterCell(cell);
    if (align == null) return null;
    aligns.add(align);
  }
  return List<TextAlign>.unmodifiable(aligns);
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

V? _lruGet<K, V>(Map<K, V> map, K key) {
  final v = map.remove(key);
  if (v != null) map[key] = v;
  return v;
}

void _lruPut<K, V>(Map<K, V> map, K key, V value, int maxEntries) {
  map.remove(key);
  while (map.length >= maxEntries) {
    map.remove(map.keys.first);
  }
  map[key] = value;
}

/// Incremental Markdown block parser with minimal-lookahead prefix freezing, explicit
/// monotonic append-delta updates, CRLF-split protection, and bounded per-session caches.
class IncrementalMarkdownParser {
  final MdParserCaches caches = MdParserCaches();
  List<MdSpanBlock> _frozenBlocks = const <MdSpanBlock>[];
  List<MdSpanBlock> _lastAllBlocks = const <MdSpanBlock>[];
  int _frozenOffset = 0;
  Map<String, MdLinkDef> _frozenRefs = const <String, MdLinkDef>{};
  Map<String, MdLinkDef> _refs = const <String, MdLinkDef>{};
  String _prevText = '';
  final StringBuffer _streamBuf = StringBuffer();
  Object? _streamId;
  int _streamVersion = -1;
  int _streamLength = 0;

  List<MdSpanBlock> get frozenBlocks => _frozenBlocks;
  int get frozenOffset => _frozenOffset;
  Map<String, MdLinkDef> get refs => _refs;
  String get text => _prevText;

  void reset() {
    _frozenBlocks = const <MdSpanBlock>[];
    _lastAllBlocks = const <MdSpanBlock>[];
    _frozenOffset = 0;
    _frozenRefs = const <String, MdLinkDef>{};
    _refs = const <String, MdLinkDef>{};
    _prevText = '';
    _streamBuf.clear();
    _streamId = null;
    _streamVersion = -1;
    _streamLength = 0;
    caches.clear();
  }

  /// Appends [delta] for monotonic `(streamId, version)` without full-prefix string scans.
  List<MdSpanBlock> appendDelta({
    required Object streamId,
    required int version,
    required String delta,
  }) {
    final isMonotonic = _streamId == streamId && version > _streamVersion;
    if (!isMonotonic) {
      reset();
      _streamId = streamId;
    }
    _streamBuf.write(delta);
    _streamVersion = version;
    final fullText = _streamBuf.toString();
    _streamLength = fullText.length;
    return _parseFromFrozen(fullText, canReuseFrozen: isMonotonic);
  }

  /// Updates the document using explicit monotonic `(streamId, version, length)` tracking,
  /// avoiding O(N) full-prefix equality checks during streaming appends.
  List<MdSpanBlock> updateStream({
    required Object streamId,
    required int version,
    required String text,
  }) {
    final isMonotonicAppend =
        _streamId == streamId &&
        version > _streamVersion &&
        text.length >= _streamLength;
    _streamId = streamId;
    _streamVersion = version;
    _streamLength = text.length;
    _streamBuf
      ..clear()
      ..write(text);
    if (!isMonotonicAppend) {
      _rewindFrozenForEdit(text);
    }
    return _parseFromFrozen(text, canReuseFrozen: true);
  }

  /// Full-string update entry point with mid-document edit fallback and CRLF split guard.
  List<MdSpanBlock> update(String text) {
    if (identical(text, _prevText) || text == _prevText) {
      return _lastAllBlocks;
    }
    _streamId = null;
    _streamVersion = -1;
    _streamLength = text.length;
    _rewindFrozenForEdit(text);
    return _parseFromFrozen(text, canReuseFrozen: true);
  }

  void _rewindFrozenForEdit(String text) {
    if (_frozenBlocks.isEmpty) {
      _frozenOffset = 0;
      return;
    }
    final cpLen = _commonPrefixLen(_prevText, text);
    var keep = 0;
    while (keep < _frozenBlocks.length) {
      final blk = _frozenBlocks[keep];
      if (blk.end > cpLen || _splitsCrlfBoundary(text, blk.end)) break;
      keep++;
    }
    if (keep == 0) {
      _frozenBlocks = const <MdSpanBlock>[];
      _frozenOffset = 0;
      _frozenRefs = const <String, MdLinkDef>{};
    } else if (keep < _frozenBlocks.length) {
      _frozenBlocks = _frozenBlocks.sublist(0, keep);
      _frozenOffset = _frozenBlocks.last.end;
      if (_frozenRefs.isNotEmpty) {
        _frozenRefs = parseMarkdownSpanBlocks(
          text.substring(0, _frozenOffset),
          caches: caches,
        ).refs;
      }
    }
  }

  List<MdSpanBlock> _parseFromFrozen(
    String fullText, {
    required bool canReuseFrozen,
  }) {
    if (!canReuseFrozen) {
      _frozenBlocks = const <MdSpanBlock>[];
      _frozenOffset = 0;
      _frozenRefs = const <String, MdLinkDef>{};
    }
    final oldFrozenOffset = _frozenOffset;
    final tail = oldFrozenOffset == 0
        ? fullText
        : fullText.substring(oldFrozenOffset);
    final parsedTail = parseMarkdownSpanBlocks(
      tail,
      baseOffset: oldFrozenOffset,
      inheritedRefs: _frozenRefs.isEmpty ? null : _frozenRefs,
      caches: caches,
    );
    _refs = parsedTail.refs;
    final allBlocks = _frozenBlocks.isEmpty
        ? parsedTail.spans
        : <MdSpanBlock>[..._frozenBlocks, ...parsedTail.spans];
    final safeCount = _findSafeCut(allBlocks, fullText);
    if (safeCount > _frozenBlocks.length) {
      _frozenBlocks = allBlocks.sublist(0, safeCount);
      _frozenOffset = _frozenBlocks.last.end;
      if (parsedTail.foundLinkDefs) {
        final frozenDelta = fullText.substring(oldFrozenOffset, _frozenOffset);
        if (frozenDelta.contains(']:')) {
          _frozenRefs = parseMarkdownSpanBlocks(
            frozenDelta,
            baseOffset: oldFrozenOffset,
            inheritedRefs: _frozenRefs.isEmpty ? null : _frozenRefs,
            caches: caches,
          ).refs;
        }
      }
    }
    _prevText = fullText;
    _lastAllBlocks = allBlocks;
    return allBlocks;
  }

  int _findSafeCut(List<MdSpanBlock> allBlocks, String text) {
    final n = allBlocks.length;
    if (n == 0) return 0;
    final last = allBlocks[n - 1];
    if (!_endsWithBareCrAtEof(text, last.end) &&
        _hasTrailingBlankLine(text, last.end) &&
        _canFreezeOnTrailingBlank(last.content)) {
      return n;
    }
    for (var idx = n - 1; idx >= 1; idx--) {
      final prev = allBlocks[idx - 1];
      if (_endsWithBareCrAtEof(text, prev.end)) continue;
      if (_isSelfTerminating(prev.content) ||
          _hasBlankLineBetween(text, prev.end, allBlocks[idx].start)) {
        return idx;
      }
    }
    return 0;
  }
}

/// Rejects reusing any frozen block ending in `\r` when the edited character at `end` is `\n`.
bool _splitsCrlfBoundary(String text, int end) =>
    end > 0 &&
    end < text.length &&
    text.codeUnitAt(end - 1) == 0x0D &&
    text.codeUnitAt(end) == 0x0A;

bool _endsWithBareCrAtEof(String text, int end) =>
    end > 0 && end == text.length && text.codeUnitAt(end - 1) == 0x0D;

/// Never freezes `indentedCode` or `list` on trailing blank lines alone so double-blank
/// indented-code and double-blank loose-list continuations remain exact.
bool _canFreezeOnTrailingBlank(MdBlockContent content) =>
    switch (content.kind) {
      MdSpanKind.heading ||
      MdSpanKind.hr ||
      MdSpanKind.table ||
      MdSpanKind.blockquote ||
      MdSpanKind.paragraph => true,
      MdSpanKind.fencedCode ||
      MdSpanKind.mathBlock ||
      MdSpanKind.htmlBlock => content.closed,
      MdSpanKind.indentedCode || MdSpanKind.list => false,
    };

bool _isSelfTerminating(MdBlockContent content) => switch (content.kind) {
  MdSpanKind.heading || MdSpanKind.hr => true,
  MdSpanKind.fencedCode ||
  MdSpanKind.mathBlock ||
  MdSpanKind.htmlBlock => content.closed,
  _ => false,
};

bool _hasTrailingBlankLine(String text, int fromOffset) {
  if (fromOffset >= text.length) return false;
  var sawNewline = false;
  for (var i = fromOffset; i < text.length; i++) {
    final cu = text.codeUnitAt(i);
    if (cu == 0x0A || cu == 0x0D) {
      sawNewline = true;
    } else if (cu != 0x20 && cu != 0x09) {
      return false;
    }
  }
  return sawNewline;
}

bool _hasBlankLineBetween(String text, int prevEnd, int nextStart) {
  if (nextStart <= prevEnd) return false;
  for (var i = prevEnd; i < nextStart; i++) {
    final cu = text.codeUnitAt(i);
    if (cu == 0x0A || cu == 0x0D) return true;
  }
  return false;
}

int _commonPrefixLen(String a, String b) {
  final limit = a.length < b.length ? a.length : b.length;
  var i = 0;
  while (i < limit && a.codeUnitAt(i) == b.codeUnitAt(i)) {
    i++;
  }
  return i;
}
