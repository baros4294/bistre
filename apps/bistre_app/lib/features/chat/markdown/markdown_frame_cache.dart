import 'dart:math' show min;
import 'dart:typed_data' show Uint8List;

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:flutter/painting.dart'
    show TextDirection, TextPainter, TextScaler, TextSpan, TextStyle;

import '../../../bridge/display_frame.dart';
import '../../../bridge/engine_render_projection.dart'
    show EngineRenderProjection;
import '../../../platform/host_memory.dart'
    show BoundedByteLruCache, IdleMemoryManager;

/// Bounded LRU cache for Rust-projected [DisplayFrame] values and lazily
/// decoded pre-projected binary frame payloads.
abstract final class MarkdownFrameCache {
  static const int kMaxCacheEntries = 24;
  static const int kMaxCacheBytes = 256 * 1024;
  static const int kMaxRawCacheEntries = 48;
  static const int kMaxRawCacheBytes = 128 * 1024;
  static const int _kMaxCacheableSourceChars = 32768;

  static final BoundedByteLruCache<String, DisplayFrame> _frameCache =
      BoundedByteLruCache<String, DisplayFrame>(
        name: 'markdown_frame',
        maxEntries: kMaxCacheEntries,
        maxBytes: kMaxCacheBytes,
      );

  static final BoundedByteLruCache<String, Uint8List> _rawFrameCache =
      BoundedByteLruCache<String, Uint8List>(
        name: 'markdown_raw_frame',
        maxEntries: kMaxRawCacheEntries,
        maxBytes: kMaxRawCacheBytes,
      );

  @visibleForTesting
  static DisplayFrame Function(Uint8List bytes)? debugDecodeOverride;

  @visibleForTesting
  static DisplayFrame Function(String source)? debugProjectOverride;

  @visibleForTesting
  static int get debugFrameCacheLength => _frameCache.length;

  @visibleForTesting
  static int get debugRawFrameCacheLength => _rawFrameCache.length;

  @visibleForTesting
  static int get debugRawFrameCacheBytes => _rawFrameCache.currentBytes;

  static void clear() {
    _frameCache.clear();
    _rawFrameCache.clear();
  }

  /// Stages pre-projected `DisplayFrame` binary payloads attached to
  /// [projection] rows into [_rawFrameCache] newest-first and detaches them
  /// from every row so uncached rows never pin binary blobs outside
  /// `IdleMemoryManager`. Payloads decode lazily on first [resolve].
  static void hydrateFromProjection(EngineRenderProjection projection) {
    final rows = projection.rows;
    if (rows.isEmpty) return;
    final byteBudget = min(
      kMaxRawCacheBytes,
      IdleMemoryManager.instance.effectiveTransientPoolMaxBytes,
    );
    final staged = <({String source, Uint8List raw, int bytes})>[];
    final seenSources = <String>{};
    var stagedBytes = 0;
    var budgetExhausted = false;

    for (var i = rows.length - 1; i >= 0; i--) {
      final raw = rows[i].takeDisplayFrameBin();
      if (budgetExhausted || raw == null || raw.isEmpty) continue;
      final source = rows[i].body;
      if (source.isEmpty ||
          source.length > _kMaxCacheableSourceChars ||
          _frameCache.containsKey(source) ||
          _rawFrameCache.containsKey(source) ||
          !seenSources.add(source)) {
        continue;
      }
      final entryBytes = raw.length + 64;
      if (entryBytes > byteBudget) continue;
      if (staged.length >= kMaxRawCacheEntries ||
          stagedBytes + entryBytes > byteBudget) {
        budgetExhausted = true;
        continue;
      }
      final owned = raw.buffer.lengthInBytes == raw.lengthInBytes
          ? raw
          : Uint8List.fromList(raw);
      staged.add((source: source, raw: owned, bytes: entryBytes));
      stagedBytes += entryBytes;
    }

    for (var i = staged.length - 1; i >= 0; i--) {
      final entry = staged[i];
      _rawFrameCache.put(entry.source, entry.raw, bytes: entry.bytes);
    }
  }

  static DisplayFrame resolve(String source, {bool cacheResult = true}) {
    if (source.isEmpty) return DisplayFrame.empty;
    if (cacheResult) {
      final cached = _frameCache.get(source);
      if (cached != null) return cached;
    }
    final staged = _rawFrameCache.remove(source);
    if (staged != null) {
      try {
        final frame = (debugDecodeOverride ?? decodeDisplayFrameBin)(staged);
        if (cacheResult && source.length <= _kMaxCacheableSourceChars) {
          _insert(source, frame);
        }
        return frame;
      } on FormatException catch (err) {
        debugPrint(
          'MarkdownFrameCache.resolve skipped invalid staged frame: $err',
        );
      }
    }
    final frame = (debugProjectOverride ?? projectDisplayFrame)(source);
    if (cacheResult && source.length <= _kMaxCacheableSourceChars) {
      _insert(source, frame);
    }
    return frame;
  }

  static void _insert(String source, DisplayFrame frame) {
    _frameCache.put(
      source,
      frame,
      bytes: _estimateDisplayFrameBytes(source, frame),
    );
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
          (r.text.length + (r.url?.length ?? 0) + (r.title?.length ?? 0)) * 2;
    }
    return total;
  }

  static int _estimateDiffBytes(DiffDisplayFrame diff) {
    var total = 64 + (diff.lineRange?.length ?? 0) * 2;
    for (final line in diff.lines) {
      total += 32 + line.text.length * 2;
    }
    for (final row in diff.splitRows) {
      total += 48 + ((row.left?.length ?? 0) + (row.right?.length ?? 0)) * 2;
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
      BlockQuoteDisplayBlock(:final blocks) =>
        64 + idBytes + _estimateBlocksBytes(blocks),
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

/// Bounded LRU cache of measured GFM table column widths.
abstract final class MarkdownTableColumnCache {
  static const int _kMaxCacheEntries = 16;
  static const int _kMaxCacheBytes = 16 * 1024;
  static const double _kCellHorizontalPad = 32.0;

  static final BoundedByteLruCache<
    (TableDisplayBlock, double, double, String),
    List<double>
  >
  _cache =
      BoundedByteLruCache<
        (TableDisplayBlock, double, double, String),
        List<double>
      >(
        name: 'markdown_table_columns',
        maxEntries: _kMaxCacheEntries,
        maxBytes: _kMaxCacheBytes,
      );

  static void clear() => _cache.clear();

  static List<double> resolve(
    TableDisplayBlock block, {
    required TextStyle headerStyle,
    required TextStyle cellStyle,
    required double textScale,
    required double maxCellWidth,
    required TextDirection textDirection,
  }) {
    final key = (
      block,
      textScale,
      cellStyle.fontSize ?? 14.0,
      cellStyle.fontFamily ?? '',
    );
    final cached = _cache.get(key);
    if (cached != null) return cached;
    final widths = _measureColumns(
      block,
      headerStyle: headerStyle,
      cellStyle: cellStyle,
      textScale: textScale,
      maxCellWidth: maxCellWidth,
      textDirection: textDirection,
    );
    _cache.put(key, widths, bytes: 64 + widths.length * 8);
    return widths;
  }

  static List<double> _measureColumns(
    TableDisplayBlock block, {
    required TextStyle headerStyle,
    required TextStyle cellStyle,
    required double textScale,
    required double maxCellWidth,
    required TextDirection textDirection,
  }) {
    final colCount = block.header.length;
    final maxColWidth = maxCellWidth + _kCellHorizontalPad;
    final painter = TextPainter(
      textDirection: textDirection,
      textScaler: TextScaler.linear(textScale),
      maxLines: 1,
    );
    final widths = List<double>.filled(colCount, _kCellHorizontalPad);
    try {
      for (var col = 0; col < colCount; col++) {
        var best = _measureSingleLine(
          painter,
          block.header[col].plain,
          headerStyle,
        );
        final (longestA, longestB) = _twoLongestCellTexts(block.rows, col);
        for (final sample in [?longestA, ?longestB]) {
          final w = _measureSingleLine(painter, sample, cellStyle);
          if (w > best) best = w;
        }
        widths[col] = (best + _kCellHorizontalPad).clamp(
          _kCellHorizontalPad,
          maxColWidth,
        );
      }
    } finally {
      painter.dispose();
    }
    return widths;
  }

  static (String?, String?) _twoLongestCellTexts(
    List<List<DisplayTableCell>> rows,
    int col,
  ) {
    String? longestA, longestB;
    for (final row in rows) {
      if (col >= row.length) continue;
      final text = row[col].plain;
      if (longestA == null || text.length > longestA.length) {
        longestB = longestA;
        longestA = text;
      } else if (longestB == null || text.length > longestB.length) {
        longestB = text;
      }
    }
    return (longestA, longestB);
  }

  static double _measureSingleLine(
    TextPainter painter,
    String text,
    TextStyle style,
  ) {
    if (text.isEmpty) return 0.0;
    painter
      ..text = TextSpan(text: text, style: style)
      ..layout();
    return painter.maxIntrinsicWidth;
  }
}
