import 'dart:typed_data' show Uint8List;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/widgets.dart' show TextDirection;

import '../../../bridge/api.dart'
    show
        streamProjectorCreateOrNull,
        streamProjectorDestroyIfAvailable,
        streamProjectorPushBinOrNull,
        streamProjectorResetIfAvailable;
import '../../../bridge/display_frame.dart';
import '../../../design/layout/content_direction.dart';
import '../feed/streaming_frame_scheduler.dart' show LiveTextRope;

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
  bool _lastSyncChanged = false;
  int _firstMutatedIndex = 0;

  final List<DisplayBlock> _blocks = <DisplayBlock>[];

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
  bool get lastSyncChanged => _lastSyncChanged;
  int get firstMutatedIndex => _firstMutatedIndex;

  void reset() {
    _streamId = null;
    _lastRope = null;
    _lastLength = 0;
    _prefixAnchor = '';
    _sentOffset = 0;
    _committedOffset = 0;
    _committedCount = 0;
    _contentDir = null;
    _lastSyncChanged = false;
    _firstMutatedIndex = 0;
    _blocks.clear();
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
      final hadBlocks = _blocks.isNotEmpty;
      _blocks.clear();
      _committedCount = 0;
      _lastSyncChanged = didReset || hadBlocks;
      _firstMutatedIndex = 0;
      return didReset;
    }

    if (!didReset && _sentOffset >= totalLen) {
      _lastSyncChanged = false;
      _firstMutatedIndex = _blocks.length;
      return false;
    }

    final delta = _sliceFrom(rope, markdown, _sentOffset);
    _sentOffset = totalLen;
    if (_contentDir == null && delta.isNotEmpty) {
      _contentDir = contentDirection(delta);
    }

    final handle = _handle ??= streamProjectorCreateOrNull();
    if (handle == null) {
      throw StateError(
        'Rust StreamFrameProjector is unavailable (libbistre_ffi not loaded)',
      );
    }
    if (delta.isEmpty && !didReset) {
      _lastSyncChanged = false;
      _firstMutatedIndex = _blocks.length;
      return false;
    }
    final rawBytes = streamProjectorPushBinOrNull(handle, delta);
    if (rawBytes == null || rawBytes.isEmpty) {
      throw StateError(
        'Rust StreamFrameProjector push failed for handle $handle',
      );
    }
    _applyRustDeltaBin(rawBytes);
    if (didReset) {
      _lastSyncChanged = true;
      _firstMutatedIndex = 0;
    }
    return didReset;
  }

  void _applyRustDeltaBin(Uint8List rawBytes) {
    final DisplayFrameDelta frameDelta;
    try {
      frameDelta = decodeDisplayFrameDeltaBin(rawBytes);
    } on FormatException {
      _lastSyncChanged = false;
      _firstMutatedIndex = _blocks.length;
      return;
    }
    final prevCommitted = _committedCount;
    final prevDir = _contentDir;
    var firstMut = _blocks.length;
    var changed = false;
    if (frameDelta.contentDir != null) {
      _contentDir = frameDelta.contentDir;
      if (_contentDir != prevDir) changed = true;
    }
    for (var i = 0; i < frameDelta.ops.length; i++) {
      final op = frameDelta.ops[i];
      switch (op) {
        case AppendDisplayOp(:final block):
          if (_blocks.length < firstMut) firstMut = _blocks.length;
          _blocks.add(block);
          changed = true;
        case PatchDisplayOp(:final id, :final block):
          var idx = _blocks.length - 1;
          while (idx >= 0 && _blocks[idx].id != id) {
            idx--;
          }
          if (idx >= 0) {
            if (idx < firstMut) firstMut = idx;
            _blocks[idx] = block;
          } else {
            if (_blocks.length < firstMut) firstMut = _blocks.length;
            _blocks.add(block);
          }
          changed = true;
        case ReplaceDisplayOp(:final blocks):
          firstMut = 0;
          _blocks
            ..clear()
            ..addAll(blocks);
          changed = true;
        case TruncateDisplayOp(:final keepCount):
          if (keepCount < _blocks.length) {
            if (keepCount < firstMut) firstMut = keepCount;
            _blocks.removeRange(keepCount, _blocks.length);
            changed = true;
          }
      }
    }
    _committedCount = frameDelta.committedCount.clamp(0, _blocks.length);
    if (_committedCount != prevCommitted) changed = true;
    _committedOffset = frameDelta.committedUtf16Offset;
    _lastSyncChanged = changed;
    _firstMutatedIndex = firstMut;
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
