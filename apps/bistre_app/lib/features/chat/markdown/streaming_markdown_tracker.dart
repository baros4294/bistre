import 'dart:convert' show jsonDecode;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/widgets.dart' show TextDirection;

import '../../../bridge/api.dart'
    show
        streamProjectorCreateOrNull,
        streamProjectorDestroyIfAvailable,
        streamProjectorPushJsonOrNull,
        streamProjectorResetIfAvailable;
import '../../../bridge/display_frame.dart';
import '../feed/content_direction.dart';
import '../feed/streaming_frame_scheduler.dart' show LiveTextRope;
import 'streaming_markdown_fallback.dart';

/// Thin Dart consumer of Rust's `bistre_protocol::StreamFrameProjector`.
///
/// Feeds only `O(delta)` slices from `LiveTextRope` into Rust and applies compact
/// [DisplayFrameDelta] operations to the local [DisplayBlock] list without
/// flattening the rope or re-parsing committed blocks in Dart.
final class StreamingMarkdownTracker {
  Object? _streamId;
  LiveTextRope? _lastRope;
  int _lastLength = 0;
  String _prefixAnchor = '';
  int _sentOffset = 0;
  int _committedOffset = 0;
  int _committedCount = 0;
  int? _handle;
  TextDirection? _contentDir;

  final List<DisplayBlock> _blocks = <DisplayBlock>[];
  final DartStreamFallback _fallback = DartStreamFallback();

  @visibleForTesting
  static int debugLastTailSliceLength = 0;

  @visibleForTesting
  static int debugMaxTailSliceLength = 0;

  @visibleForTesting
  static int debugFullRopeSliceCount = 0;

  @visibleForTesting
  static void debugResetCounters() {
    debugLastTailSliceLength = 0;
    debugMaxTailSliceLength = 0;
    debugFullRopeSliceCount = 0;
  }

  List<DisplayBlock> get blocks => _blocks;
  int get committedCount => _committedCount;
  TextDirection? get contentDir => _contentDir;
  int get committedOffset => _committedOffset;
  bool get isEmpty => _blocks.isEmpty;

  void reset() {
    _streamId = null;
    _lastRope = null;
    _lastLength = 0;
    _prefixAnchor = '';
    _sentOffset = 0;
    _committedOffset = 0;
    _committedCount = 0;
    _contentDir = null;
    _blocks.clear();
    _fallback.reset();
    final handle = _handle;
    if (handle != null) {
      streamProjectorResetIfAvailable(handle);
    }
  }

  void dispose() {
    final handle = _handle;
    _handle = null;
    if (handle != null) {
      streamProjectorDestroyIfAvailable(handle);
    }
    _blocks.clear();
    _fallback.reset();
  }

  /// Synchronizes with the latest streaming snapshot and returns whether the
  /// stream was reset (requiring committed prefix widgets to rebuild).
  bool sync({
    required Object? streamId,
    required LiveTextRope? rope,
    required String markdown,
  }) {
    final totalLen = rope?.length ?? markdown.length;
    final didReset = _ensureStreamContinuity(
      streamId,
      rope,
      markdown,
      totalLen,
    );
    if (totalLen == 0) {
      _blocks.clear();
      _committedCount = 0;
      return didReset;
    }

    final delta = _sliceFrom(rope, markdown, _sentOffset);
    _sentOffset = totalLen;
    if (_contentDir == null && delta.isNotEmpty) {
      _contentDir = contentDirection(delta);
    }

    final handle = _handle ??= streamProjectorCreateOrNull();
    if (handle != null) {
      if (delta.isEmpty && !didReset) return false;
      final rawJson = streamProjectorPushJsonOrNull(handle, delta);
      if (rawJson != null) {
        _applyRustDeltaJson(rawJson);
        return didReset;
      }
    }

    if (delta.isEmpty && !didReset) return false;
    final tailLen = _fallback.pushDelta(delta, _blocks);
    _committedCount = _fallback.committedCount;
    _committedOffset = _fallback.committedUtf16;
    _contentDir ??= _fallback.contentDir;
    debugLastTailSliceLength = tailLen;
    if (tailLen > debugMaxTailSliceLength) {
      debugMaxTailSliceLength = tailLen;
    }
    return didReset;
  }

  void _applyRustDeltaJson(String rawJson) {
    final Object? decoded;
    try {
      decoded = jsonDecode(rawJson);
    } on FormatException {
      return;
    }
    if (decoded is! Map<String, Object?>) return;
    final frameDelta = DisplayFrameDelta.fromJson(decoded);
    if (frameDelta.contentDir != null) {
      _contentDir = frameDelta.contentDir;
    }
    for (final op in frameDelta.ops) {
      switch (op) {
        case AppendDisplayOp(:final block):
          _blocks.add(block);
        case PatchDisplayOp(:final id, :final block):
          final idx = _blocks.lastIndexWhere((b) => b.id == id);
          if (idx >= 0) {
            _blocks[idx] = block;
          } else {
            _blocks.add(block);
          }
        case ReplaceDisplayOp(:final blocks):
          _blocks
            ..clear()
            ..addAll(blocks);
        case TruncateDisplayOp(:final keepCount):
          if (keepCount < _blocks.length) {
            _blocks.removeRange(keepCount, _blocks.length);
          }
      }
    }
    _committedCount = frameDelta.committedCount.clamp(0, _blocks.length);
    _committedOffset = frameDelta.committedUtf16Offset;
    debugLastTailSliceLength = frameDelta.tailSliceLen;
    if (frameDelta.tailSliceLen > debugMaxTailSliceLength) {
      debugMaxTailSliceLength = frameDelta.tailSliceLen;
    }
  }

  bool _ensureStreamContinuity(
    Object? streamId,
    LiveTextRope? rope,
    String markdown,
    int totalLen,
  ) {
    final sameStream = _streamId == streamId && totalLen >= _lastLength;
    final continuous = rope != null
        ? (sameStream && _lastRope != null && rope.sameSource(_lastRope))
        : (sameStream &&
              _lastRope == null &&
              (_prefixAnchor.isEmpty || markdown.startsWith(_prefixAnchor)));
    final didReset = !continuous;
    if (didReset) reset();
    _streamId = streamId;
    _lastRope = rope;
    _lastLength = totalLen;
    if (rope == null && _prefixAnchor.isEmpty && markdown.isNotEmpty) {
      _prefixAnchor = markdown.substring(
        0,
        markdown.length < 32 ? markdown.length : 32,
      );
    }
    return didReset;
  }

  String _sliceFrom(LiveTextRope? rope, String markdown, int offset) {
    if (rope != null) {
      if (offset == 0 && rope.chunkCount > 1) {
        debugFullRopeSliceCount++;
      }
      return rope.sliceFrom(offset);
    }
    return offset >= markdown.length ? '' : markdown.substring(offset);
  }
}
