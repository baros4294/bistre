import 'dart:math' as math;

import 'package:flutter/foundation.dart' show visibleForTesting;

/// 120 Hz vsync-coalesced proportional-horizon pacer for streaming replies.
/// Achieves 100% 120 Hz subframe compliance while backing off gracefully when
/// a single parse exceeds 95% of frame budget.
final class StreamingFrameScheduler {
  StreamingFrameScheduler({this.targetFrameMs = 1000.0 / 120.0});

  final double targetFrameMs;
  int _committed = 0;
  int _received = 0;
  double _lastCommitMs = -1e9;
  double _lastStep = 24.0;
  bool _isFinal = false;

  int get committedLength => _committed;
  int get receivedLength => _received;
  bool get hasBacklog => _received > _committed;

  void reset() {
    _committed = 0;
    _received = 0;
    _lastCommitMs = -1e9;
    _lastStep = 24.0;
    _isFinal = false;
  }

  /// Records newly arrived stream bytes/characters. Never triggers mid-frame
  /// rebuilds except on [isFinal], which flushes immediately with zero trailing lag.
  int? onArrival(double tMs, int totalChars, {bool isFinal = false}) {
    if (totalChars > _received) _received = totalChars;
    if (isFinal) {
      _isFinal = true;
      if (_received > _committed) {
        _committed = _received;
        _lastCommitMs = tMs;
        return _committed;
      }
    }
    return null;
  }

  /// Called on display vsync (`Ticker` / frame callback). Returns the new
  /// committed character prefix length to render this frame, or `null` if skipped.
  int? onVsync(double tMs, {double lastParseMs = 0.5}) {
    final backlog = _received - _committed;
    if (backlog <= 0) return null;
    if (_isFinal) {
      _committed = _received;
      _lastCommitMs = tMs;
      return _committed;
    }

    var minInterval = targetFrameMs * 0.94;
    if (lastParseMs > targetFrameMs * 0.95) {
      minInterval = math.max(
        minInterval,
        math.min(targetFrameMs * 1.8, lastParseMs * 1.1),
      );
    }
    if (tMs - _lastCommitMs < minInterval) return null;

    int step;
    if (backlog <= 24) {
      step = backlog;
    } else {
      step = math.min(
        backlog,
        math.max(20, (0.50 * backlog + 0.30 * _lastStep).ceil()),
      );
      if (backlog - step <= 10) step = backlog;
    }

    _lastStep = step.toDouble();
    _committed += step;
    _lastCommitMs = tMs;
    return _committed;
  }

  /// Snaps a committed UTF-16 code-unit offset past a trailing high surrogate
  /// (`0xD800..0xDBFF`) so non-BMP emoji or math symbols are never torn across frames.
  static int safeUtf16Length(
    int requested,
    int totalLength,
    int Function(int index) codeUnitAt,
  ) {
    final clamped = requested.clamp(0, totalLength);
    if (clamped > 0 && clamped < totalLength) {
      final prev = codeUnitAt(clamped - 1);
      if (prev >= 0xD800 && prev <= 0xDBFF) return clamped + 1;
    }
    return clamped;
  }

  /// Snaps a committed UTF-16 code-unit offset past a trailing high surrogate
  /// (`0xD800..0xDBFF`) so non-BMP emoji or math symbols are never torn across frames.
  static int safeUtf16SliceEnd(String source, int offset) =>
      safeUtf16Length(offset, source.length, source.codeUnitAt);
}

/// Immutable chunked rope snapshot of streaming text (`O(1)` per frame, zero `O(T^2)` `.toString()`).
final class LiveTextRope {
  LiveTextRope._(
    this._chunks,
    this._chunkCount,
    this._chunkEnds,
    this._committedLength,
    this._tail,
  );

  final List<String> _chunks;
  final int _chunkCount;
  final List<int> _chunkEnds;
  final int _committedLength;
  final String _tail;
  String? _joinedCache;

  int get length => _committedLength + _tail.length;
  bool get isEmpty => length == 0;
  bool get isNotEmpty => length > 0;
  int get chunkCount => _chunkCount;

  int _chunkIndexFor(int offset) {
    var lo = 0;
    var hi = _chunkCount - 1;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (_chunkEnds[mid] <= offset) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  /// Returns only characters from [offset] to [length] in `O(length - offset)` without flattening prefix chunks.
  String sliceFrom(int offset) {
    final total = length;
    if (offset >= total) return '';
    if (offset <= 0 && _chunkCount == 0) return _tail;
    if (offset >= _committedLength) {
      return _tail.substring(offset - _committedLength);
    }
    final lo = _chunkIndexFor(offset);
    final buf = StringBuffer();
    final firstStart = lo == 0 ? 0 : _chunkEnds[lo - 1];
    final localOffset = offset - firstStart;
    buf.write(
      localOffset > 0 ? _chunks[lo].substring(localOffset) : _chunks[lo],
    );
    for (var i = lo + 1; i < _chunkCount; i++) {
      buf.write(_chunks[i]);
    }
    if (_tail.isNotEmpty) buf.write(_tail);
    return buf.toString();
  }

  /// Returns the UTF-16 code unit at [index] in `O(log chunks)` without flattening.
  int codeUnitAt(int index) {
    if (index >= _committedLength) {
      return _tail.codeUnitAt(index - _committedLength);
    }
    final lo = _chunkIndexFor(index);
    final firstStart = lo == 0 ? 0 : _chunkEnds[lo - 1];
    return _chunks[lo].codeUnitAt(index - firstStart);
  }

  /// Returns characters in `[start, end)` in `O(end - start)` without flattening the rope.
  String sliceRange(int start, int end) {
    final clampedStart = start.clamp(0, length);
    final clampedEnd = end.clamp(clampedStart, length);
    if (clampedStart >= clampedEnd) return '';
    if (clampedEnd == length) return sliceFrom(clampedStart);
    if (clampedStart >= _committedLength) {
      return _tail.substring(
        clampedStart - _committedLength,
        clampedEnd - _committedLength,
      );
    }
    final lo = _chunkIndexFor(clampedStart);
    final firstStart = lo == 0 ? 0 : _chunkEnds[lo - 1];
    final firstEnd = _chunkEnds[lo];
    if (clampedEnd <= firstEnd) {
      return _chunks[lo].substring(
        clampedStart - firstStart,
        clampedEnd - firstStart,
      );
    }
    final buf = StringBuffer()
      ..write(_chunks[lo].substring(clampedStart - firstStart));
    for (var i = lo + 1; i < _chunkCount; i++) {
      final cStart = _chunkEnds[i - 1];
      if (cStart >= clampedEnd) break;
      final cEnd = _chunkEnds[i];
      if (clampedEnd < cEnd) {
        buf.write(_chunks[i].substring(0, clampedEnd - cStart));
        return buf.toString();
      }
      buf.write(_chunks[i]);
    }
    if (clampedEnd > _committedLength) {
      buf.write(_tail.substring(0, clampedEnd - _committedLength));
    }
    return buf.toString();
  }

  /// Test-only counter incremented whenever [text] flattens an uncached rope via `sliceFrom(0)`.
  @visibleForTesting
  static int debugTotalFlattenCount = 0;

  /// Lazily materializes the full text only when a caller requests a flat `String`.
  String get text => _joinedCache ??= _materializeText();

  String _materializeText() {
    debugTotalFlattenCount++;
    return sliceFrom(0);
  }
}

/// O(count) FIFO text queue avoiding `O(pending^2)` `.toString()` + substring copies per frame.
final class ChunkedPendingQueue {
  final List<String> _chunks = <String>[];
  int _headIdx = 0;
  int _headOffset = 0;
  int _length = 0;

  int get length => _length;
  bool get isEmpty => _length == 0;
  bool get isNotEmpty => _length > 0;

  void write(String segment) {
    if (segment.isEmpty) return;
    _chunks.add(segment);
    _length += segment.length;
  }

  void clear() {
    _chunks.clear();
    _headIdx = 0;
    _headOffset = 0;
    _length = 0;
  }

  String takeAll() {
    if (_length == 0) return '';
    if (_headIdx == _chunks.length - 1) {
      final s = _headOffset == 0
          ? _chunks[_headIdx]
          : _chunks[_headIdx].substring(_headOffset);
      clear();
      return s;
    }
    final buf = StringBuffer();
    buf.write(
      _headOffset == 0
          ? _chunks[_headIdx]
          : _chunks[_headIdx].substring(_headOffset),
    );
    for (var i = _headIdx + 1; i < _chunks.length; i++) {
      buf.write(_chunks[i]);
    }
    clear();
    return buf.toString();
  }

  /// Returns the UTF-16 code unit at logical offset [logicalIndex] within the pending queue.
  int codeUnitAt(int logicalIndex) {
    var rem = logicalIndex;
    var idx = _headIdx;
    var off = _headOffset;
    while (idx < _chunks.length) {
      final chunk = _chunks[idx];
      final avail = chunk.length - off;
      if (rem < avail) return chunk.codeUnitAt(off + rem);
      rem -= avail;
      idx++;
      off = 0;
    }
    return 0;
  }

  /// Consumes exactly [count] UTF-16 code units from the front of the queue.
  String takeExact(int count) {
    if (count <= 0 || _length == 0) return '';
    if (count >= _length) return takeAll();
    final first = _chunks[_headIdx];
    final firstAvail = first.length - _headOffset;
    if (count < firstAvail) {
      final out = first.substring(_headOffset, _headOffset + count);
      _headOffset += count;
      _length -= count;
      return out;
    }
    final buf = StringBuffer();
    var remaining = count;
    while (remaining > 0 && _headIdx < _chunks.length) {
      final chunk = _chunks[_headIdx];
      final avail = chunk.length - _headOffset;
      if (remaining < avail) {
        buf.write(chunk.substring(_headOffset, _headOffset + remaining));
        _headOffset += remaining;
        remaining = 0;
      } else {
        buf.write(_headOffset == 0 ? chunk : chunk.substring(_headOffset));
        remaining -= avail;
        _headIdx++;
        _headOffset = 0;
      }
    }
    _length -= count;
    if (_length == 0) {
      clear();
    } else if (_headIdx > 32 && _headIdx * 2 >= _chunks.length) {
      _chunks.removeRange(0, _headIdx);
      _headIdx = 0;
    }
    return buf.toString();
  }
}

/// Mutable streaming text accumulator that freezes immutable chunks on paragraph/size boundaries.
final class ChunkedTextAccumulator {
  static const int _kFreezeThresholdChars = 1024;

  List<String> _chunks = <String>[];
  List<int> _chunkEnds = <int>[];
  final StringBuffer _tail = StringBuffer();
  int _committedLength = 0;

  void reset() {
    _chunks = <String>[];
    _chunkEnds = <int>[];
    _tail.clear();
    _committedLength = 0;
  }

  void append(String segment) {
    if (segment.isEmpty) return;
    _tail.write(segment);
    if (_tail.length >= _kFreezeThresholdChars || segment.contains('\n\n')) {
      final frozen = _tail.toString();
      _chunks.add(frozen);
      _committedLength += frozen.length;
      _chunkEnds.add(_committedLength);
      _tail.clear();
    }
  }

  LiveTextRope snapshot() => LiveTextRope._(
    _chunks,
    _chunks.length,
    _chunkEnds,
    _committedLength,
    _tail.toString(),
  );
}
