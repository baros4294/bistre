import 'dart:collection' show LinkedHashMap;

import 'package:flutter/foundation.dart' show debugPrint;

import '../../../bridge/display_frame.dart';
import '../../../bridge/engine_render_projection.dart'
    show EngineRenderProjection;

final class _CachedDisplayFrame {
  const _CachedDisplayFrame(this.frame, this.estimatedBytes);
  final DisplayFrame frame;
  final int estimatedBytes;
}

/// Bounded LRU cache for Rust-projected [DisplayFrame] values.
abstract final class MarkdownFrameCache {
  static const int kMaxCacheEntries = 32;
  static const int kMaxCacheBytes = 512 * 1024;
  static const int _kMaxCacheableSourceChars = 32768;

  static final LinkedHashMap<String, _CachedDisplayFrame> _frameCache =
      LinkedHashMap<String, _CachedDisplayFrame>();
  static int _frameCacheBytes = 0;
  static int _ffiProjectionCount = 0;

  static int get debugEntries => _frameCache.length;

  static int get debugBytes => _frameCacheBytes;

  static int get debugFfiProjectionCount => _ffiProjectionCount;

  static void clear() {
    _frameCache.clear();
    _frameCacheBytes = 0;
    _ffiProjectionCount = 0;
  }

  /// Hydrates the cache from pre-projected `DisplayFrame` binary payloads
  /// attached to [projection] rows so the first ready frame performs zero
  /// synchronous FFI projections.
  static void hydrateFromProjection(EngineRenderProjection projection) {
    for (final row in projection.rows) {
      final raw = row.displayFrameBin;
      if (raw == null || raw.isEmpty) continue;
      final source = row.body;
      if (source.isEmpty ||
          source.length > _kMaxCacheableSourceChars ||
          _frameCache.containsKey(source)) {
        continue;
      }
      try {
        _insert(source, decodeDisplayFrameBin(raw));
      } on FormatException catch (err) {
        debugPrint(
          'MarkdownFrameCache.hydrateFromProjection skipped invalid frame: $err',
        );
      }
    }
  }

  static DisplayFrame resolve(String source, {bool cacheResult = true}) {
    if (source.isEmpty) return DisplayFrame.empty;
    if (cacheResult) {
      final cached = _frameCache.remove(source);
      if (cached != null) {
        _frameCache[source] = cached;
        return cached.frame;
      }
    }
    _ffiProjectionCount++;
    final frame = projectDisplayFrame(source);
    if (cacheResult && source.length <= _kMaxCacheableSourceChars) {
      _insert(source, frame);
    }
    return frame;
  }

  static void _insert(String source, DisplayFrame frame) {
    final entryBytes = _estimateDisplayFrameBytes(source, frame);
    if (entryBytes > kMaxCacheBytes) return;
    while (_frameCache.isNotEmpty &&
        (_frameCache.length >= kMaxCacheEntries ||
            _frameCacheBytes + entryBytes > kMaxCacheBytes)) {
      final evicted = _frameCache.remove(_frameCache.keys.first);
      if (evicted != null) {
        _frameCacheBytes -= evicted.estimatedBytes;
      }
    }
    _frameCache[source] = _CachedDisplayFrame(frame, entryBytes);
    _frameCacheBytes += entryBytes;
  }

  static int _estimateDisplayFrameBytes(String source, DisplayFrame frame) =>
      source.length * 2 + 64 + _estimateBlocksBytes(frame.blocks);

  static int _estimateBlocksBytes(List<DisplayBlock> blocks) {
    var total = 24;
    for (final block in blocks) {
      total += _estimateBlockBytes(block);
    }
    return total;
  }

  static int _estimateRunsBytes(List<DisplayRun> runs) {
    var total = 16;
    for (final r in runs) {
      total +=
          48 +
          (r.kind.length +
                  r.text.length +
                  (r.url?.length ?? 0) +
                  (r.title?.length ?? 0)) *
              2;
    }
    return total;
  }

  static int _estimateDiffBytes(DiffDisplayFrame diff) {
    var total = 64 + (diff.lineRange?.length ?? 0) * 2;
    for (final line in diff.lines) {
      total += 32 + (line.kind.length + line.text.length) * 2;
    }
    for (final row in diff.splitRows) {
      total +=
          48 +
          ((row.left?.length ?? 0) +
                  (row.right?.length ?? 0) +
                  row.leftKind.length +
                  row.rightKind.length) *
              2;
    }
    return total;
  }

  static int _estimateBlockBytes(DisplayBlock block) {
    final idBytes = block.id.length * 2;
    return switch (block) {
      HeadingDisplayBlock(:final plain, :final runs) =>
        64 + idBytes + plain.length * 2 + _estimateRunsBytes(runs),
      ParagraphDisplayBlock(:final plain, :final runs) =>
        64 + idBytes + plain.length * 2 + _estimateRunsBytes(runs),
      CodeDisplayBlock(:final language, :final code) =>
        80 + idBytes + (language.length + code.length) * 2,
      DiffDisplayBlock(:final frame) =>
        64 + idBytes + _estimateDiffBytes(frame),
      MermaidDisplayBlock(:final source) => 48 + idBytes + source.length * 2,
      SvgDisplayBlock(:final source) => 48 + idBytes + source.length * 2,
      LatexDisplayBlock(:final expression) =>
        48 + idBytes + expression.length * 2,
      BlockQuoteDisplayBlock(:final callout, :final blocks) =>
        64 +
            idBytes +
            (callout?.length ?? 0) * 2 +
            _estimateBlocksBytes(blocks),
      DetailsDisplayBlock(:final summary, :final blocks) =>
        64 + idBytes + summary.length * 2 + _estimateBlocksBytes(blocks),
      ListDisplayBlock(:final items) =>
        64 +
            idBytes +
            items.fold<int>(
              0,
              (acc, item) => acc + 32 + _estimateBlocksBytes(item.blocks),
            ),
      TableDisplayBlock(
        :final header,
        :final rows,
        :final csv,
        :final markdown,
      ) =>
        96 +
            idBytes +
            (csv.length + markdown.length) * 2 +
            _estimateTableCellsBytes(header) +
            rows.fold<int>(
              0,
              (acc, row) => acc + 16 + _estimateTableCellsBytes(row),
            ),
      DividerDisplayBlock() => 32 + idBytes,
    };
  }

  static int _estimateTableCellsBytes(List<DisplayTableCell> cells) {
    var total = 16;
    for (final c in cells) {
      total += 48 + c.plain.length * 2 + _estimateRunsBytes(c.runs);
    }
    return total;
  }
}
