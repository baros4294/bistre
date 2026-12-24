import 'dart:math' as math;

import '../feed/content_direction.dart';
import '../feed/streaming_frame_scheduler.dart' show LiveTextRope;
import 'markdown_block_parser.dart';
import 'markdown_streaming.dart';
import 'markdown_streaming_fast_paths.dart';

/// Bounded LRU and prefix-freeze streaming parse cache shared by `MarkdownFolioView`.
abstract final class MarkdownStreamCache {
  static final List<_OpenFenceMemo> _openFenceMemos = [];
  static final List<ProseStreamMemo> _proseStreamMemos = [];
  static final List<_RopeStreamMemo> _ropeStreamMemos = [];
  static final Map<String, ParsedMarkdownDoc> _parsedBlocks = {};

  static const int _kParsedCacheEntries = 96;
  static const int parseCacheMaxChars = 1024 * 1024;
  static int _parsedChars = 0;

  static int get debugCacheEntries => _parsedBlocks.length;
  static int get debugCacheChars => _parsedChars;
  static int get debugProseMemoCount => _proseStreamMemos.length;
  static int get debugOpenFenceMemoCount => _openFenceMemos.length;
  static int get debugRopeMemoCount => _ropeStreamMemos.length;

  static void releaseStream(Object? streamId) {
    if (streamId == null) return;
    _ropeStreamMemos.removeWhere((m) {
      if (m.streamId != streamId) return false;
      m.parser.reset();
      return true;
    });
  }

  static void clear() {
    for (final memo in _proseStreamMemos) {
      memo.parser.reset();
    }
    for (final memo in _ropeStreamMemos) {
      memo.parser.reset();
    }
    _parsedBlocks.clear();
    _openFenceMemos.clear();
    _proseStreamMemos.clear();
    _ropeStreamMemos.clear();
    _parsedChars = 0;
  }

  static void _evictParsed(String key) {
    if (_parsedBlocks.remove(key) != null) _parsedChars -= key.length;
  }

  /// Parses a streaming [LiveTextRope] incrementally in `O(delta)` via `appendDelta`,
  /// never flattening the entire message prefix into a single `String`.
  static ParsedMarkdownDoc parseRopeStreaming({
    required Object streamId,
    required int version,
    required LiveTextRope rope,
  }) {
    final existingIdx = _ropeStreamMemos.indexWhere(
      (m) => m.streamId == streamId,
    );
    _RopeStreamMemo memo;
    if (existingIdx >= 0) {
      memo = _ropeStreamMemos[existingIdx];
      if (memo.version == version && memo.consumedLength == rope.length) {
        return memo.doc;
      }
      if (version < memo.version || rope.length < memo.consumedLength) {
        memo.parser.reset();
        _ropeStreamMemos.removeAt(existingIdx);
        memo = _createRopeMemo(streamId);
      }
    } else {
      memo = _createRopeMemo(streamId);
    }
    final delta = rope.sliceFrom(memo.consumedLength);
    final openFast = _tryRopeOpenFenceFastPath(memo, rope, delta, version);
    if (openFast != null) return openFast;
    final parserDelta = memo.parserConsumedLength == memo.consumedLength
        ? delta
        : rope.sliceFrom(memo.parserConsumedLength);
    final prevFrozen = memo.parser.frozenBlocks.length;
    final spans = memo.parser.appendDelta(
      streamId: streamId,
      version: version,
      delta: parserDelta,
    );
    final doc = _buildStreamDoc(
      memo.doc,
      spans,
      memo.parser,
      prevFrozen,
      delta,
    );
    memo
      ..version = version
      ..consumedLength = rope.length
      ..parserConsumedLength = rope.length
      ..openFenceCodeStart = _detectRopeOpenFenceStart(rope, doc.blocks)
      ..doc = doc;
    return doc;
  }

  static ParsedMarkdownDoc _buildStreamDoc(
    ParsedMarkdownDoc prev,
    List<MdSpanBlock> spans,
    IncrementalMarkdownParser parser,
    int prevFrozen,
    String directionSample,
  ) {
    final rawBlocks = <MdBlock>[
      for (final s in spans)
        if (s.content.block != null) s.content.block!,
    ];
    return ParsedMarkdownDoc(
      reconcileMarkdownBlocks(prev.blocks, rawBlocks),
      parser.refs,
      prev.direction ?? contentDirection(directionSample),
      prev.hasMath || spansContainMath(spans, startIndex: prevFrozen),
    );
  }

  static ParsedMarkdownDoc _replaceOpenFenceDoc(
    ParsedMarkdownDoc prev,
    MdCodeBlock open, {
    LiveTextRope? sourceRope,
    String? sourceBuffer,
    required int codeStart,
    required int codeEnd,
  }) => ParsedMarkdownDoc(
    <MdBlock>[
      ...prev.blocks.sublist(0, prev.blocks.length - 1),
      MdCodeBlock(
        language: open.language,
        info: open.info,
        open: true,
        fenceChar: open.fenceChar,
        fenceLen: open.fenceLen,
        sourceRope: sourceRope,
        sourceBuffer: sourceBuffer,
        codeStart: codeStart,
        codeEnd: codeEnd,
      ),
    ],
    prev.refs,
    prev.direction,
    prev.hasMath,
  );
  static int _detectRopeOpenFenceStart(
    LiveTextRope rope,
    List<MdBlock> blocks,
  ) {
    if (blocks.isEmpty) return -1;
    final last = blocks.last;
    if (last is! MdCodeBlock || !last.open) return -1;
    final len = rope.length;
    final trailingNl = len > 0 && rope.codeUnitAt(len - 1) == 0x0A ? 1 : 0;
    final candidate = len - trailingNl - last.code.length;
    if (candidate <= 0 || rope.codeUnitAt(candidate - 1) != 0x0A) return -1;
    return candidate;
  }

  static ParsedMarkdownDoc? _tryRopeOpenFenceFastPath(
    _RopeStreamMemo memo,
    LiveTextRope rope,
    String delta,
    int version,
  ) {
    final codeStart = memo.openFenceCodeStart;
    if (codeStart < 0 || memo.doc.blocks.isEmpty) return null;
    final last = memo.doc.blocks.last;
    if (last is! MdCodeBlock || !last.open) {
      memo.openFenceCodeStart = -1;
      return null;
    }
    var hitFence = delta.contains('\r');
    if (!hitFence && delta.contains(last.fenceChar)) {
      final marker = last.fenceLen == 3 && last.fenceChar == '`'
          ? '```'
          : last.fenceChar * last.fenceLen;
      final start = math.max(
        codeStart,
        memo.consumedLength - last.fenceLen + 1,
      );
      hitFence = (start < memo.consumedLength ? rope.sliceFrom(start) : delta)
          .contains(marker);
    }
    if (hitFence) {
      memo.openFenceCodeStart = -1;
      return null;
    }
    final len = rope.length;
    final codeEnd = len > codeStart && rope.codeUnitAt(len - 1) == 0x0A
        ? len - 1
        : len;
    final doc = _replaceOpenFenceDoc(
      memo.doc,
      last,
      sourceRope: rope,
      codeStart: codeStart,
      codeEnd: codeEnd,
    );
    memo
      ..version = version
      ..consumedLength = len
      ..doc = doc;
    return doc;
  }

  static _RopeStreamMemo _createRopeMemo(Object streamId) {
    if (_ropeStreamMemos.length >= 4) {
      _ropeStreamMemos.removeAt(0).parser.reset();
    }
    final memo = _RopeStreamMemo(
      streamId: streamId,
      parser: IncrementalMarkdownParser(),
    );
    _ropeStreamMemos.add(memo);
    return memo;
  }

  static ParsedMarkdownDoc? _tryOpenFenceFastPath(String source) {
    for (var i = 0; i < _openFenceMemos.length; i++) {
      final memo = _openFenceMemos[i];
      if (identical(memo.source, source) || memo.source == source) {
        return memo.doc;
      }
      if (source.length <= memo.source.length ||
          !matchesMarkdownPrefixFast(source, memo.source)) {
        continue;
      }
      final open = memo.doc.blocks.last as MdCodeBlock;
      final marker = open.fenceChar * open.fenceLen;
      final rescanFrom = math.max(
        memo.codeStart,
        memo.source.length - (open.fenceLen - 1),
      );
      if (source.contains(marker, rescanFrom) ||
          source.contains('\r', memo.source.length)) {
        _openFenceMemos.removeAt(i);
        return null;
      }
      final codeEnd =
          source.length > memo.codeStart &&
              source.codeUnitAt(source.length - 1) == 0x0A
          ? source.length - 1
          : source.length;
      // Code inside an open fence never introduces math delimiters.
      final doc = _replaceOpenFenceDoc(
        memo.doc,
        open,
        sourceBuffer: source,
        codeStart: memo.codeStart,
        codeEnd: codeEnd,
      );
      _openFenceMemos[i] = _OpenFenceMemo(source, doc, memo.codeStart);
      return doc;
    }
    return null;
  }

  static ParsedMarkdownDoc? _tryProseStreamFastPath(String source) {
    for (var i = 0; i < _proseStreamMemos.length; i++) {
      final memo = _proseStreamMemos[i];
      if (identical(memo.source, source) || memo.source == source) {
        return memo.doc;
      }
      if (source.length <= memo.source.length ||
          !matchesMarkdownPrefixFast(source, memo.source)) {
        continue;
      }
      final nextVersion = memo.version + 1;
      final prevFrozen = memo.parser.frozenBlocks.length;
      final spans = memo.parser.updateStream(
        streamId: memo.streamId,
        version: nextVersion,
        text: source,
      );
      final doc = _buildStreamDoc(
        memo.doc,
        spans,
        memo.parser,
        prevFrozen,
        source,
      );
      final codeStart = openFenceCodeStartOffset(source, doc.blocks);
      if (codeStart >= 0) {
        _proseStreamMemos.removeAt(i).parser.reset();
        if (_openFenceMemos.length >= 4) _openFenceMemos.removeAt(0);
        _openFenceMemos.add(_OpenFenceMemo(source, doc, codeStart));
        return doc;
      }
      _proseStreamMemos[i] = ProseStreamMemo(
        source,
        doc,
        memo.parser,
        memo.streamId,
        nextVersion,
      );
      return doc;
    }
    return null;
  }

  /// Parses [source] via open-fence fast path, incremental prose memo, or bounded LRU cache.
  /// When [isStreaming] is false, skips allocating an incremental parser for static messages.
  static ParsedMarkdownDoc parseStreaming(
    String source, {
    bool isStreaming = true,
  }) {
    if (isStreaming) {
      final fast =
          _tryOpenFenceFastPath(source) ?? _tryProseStreamFastPath(source);
      if (fast != null) return fast;
    }
    final cached = _parsedBlocks.remove(source);
    if (cached != null) {
      _parsedBlocks[source] = cached;
      return cached;
    }
    final parsedFull = parseMarkdownBlocksWithBoundary(source);
    final blocks = parsedFull.blocks;
    final doc = ParsedMarkdownDoc(
      blocks,
      parsedFull.refs,
      contentDirection(source),
      blocksContainMath(blocks),
    );
    if (_parsedBlocks.isNotEmpty) {
      final newest = _parsedBlocks.keys.last;
      if (newest.length < source.length &&
          matchesMarkdownPrefixFast(source, newest)) {
        _evictParsed(newest);
      }
    }
    _parsedBlocks[source] = doc;
    _parsedChars += source.length;
    while (_parsedBlocks.length > 1 &&
        (_parsedBlocks.length > _kParsedCacheEntries ||
            _parsedChars > parseCacheMaxChars)) {
      _evictParsed(_parsedBlocks.keys.first);
    }
    if (!isStreaming) return doc;
    final codeStart = openFenceCodeStartOffset(source, blocks);
    if (codeStart >= 0) {
      if (_openFenceMemos.length >= 4) _openFenceMemos.removeAt(0);
      _openFenceMemos.add(_OpenFenceMemo(source, doc, codeStart));
    } else {
      final parser = IncrementalMarkdownParser();
      final streamId = Object();
      parser.updateStream(streamId: streamId, version: 1, text: source);
      if (_proseStreamMemos.length >= 4) {
        _proseStreamMemos.removeAt(0).parser.reset();
      }
      _proseStreamMemos.add(ProseStreamMemo(source, doc, parser, streamId, 1));
    }
    return doc;
  }
}

final class _OpenFenceMemo {
  const _OpenFenceMemo(this.source, this.doc, this.codeStart);
  final String source;
  final ParsedMarkdownDoc doc;
  final int codeStart;
}

final class _RopeStreamMemo {
  _RopeStreamMemo({required this.streamId, required this.parser});

  final Object streamId;
  final IncrementalMarkdownParser parser;
  int version = -1;
  int consumedLength = 0, parserConsumedLength = 0;
  int openFenceCodeStart = -1;
  ParsedMarkdownDoc doc = const ParsedMarkdownDoc(<MdBlock>[], {}, null, false);
}
