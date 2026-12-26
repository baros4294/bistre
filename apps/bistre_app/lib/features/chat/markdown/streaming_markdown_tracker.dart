import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/widgets.dart' show TextDirection;

import '../feed/content_direction.dart';
import '../feed/streaming_frame_scheduler.dart' show LiveTextRope;

/// A frozen top-level Markdown segment committed during streaming.
sealed class CommittedStreamSegment {
  const CommittedStreamSegment();
}

/// One or more parsed Markdown AST blocks frozen at a safe block boundary.
final class CommittedAstSegment extends CommittedStreamSegment {
  const CommittedAstSegment(this.blocks);
  final List<Map<String, Object?>> blocks;
}

/// A closed top-level fenced code block backed directly by source offsets.
final class CommittedFenceSegment extends CommittedStreamSegment {
  const CommittedFenceSegment({
    required this.language,
    required this.codeStart,
    required this.codeEnd,
  });
  final String language;
  final int codeStart;
  final int codeEnd;
}

/// An unclosed top-level fenced code block in the active streaming tail.
final class OpenFenceTail {
  const OpenFenceTail({
    required this.language,
    required this.codeStart,
    required this.codeEnd,
  });
  final String language;
  final int codeStart;
  final int codeEnd;
}

typedef StreamAstParser = List<Map<String, Object?>> Function(
  String slice, {
  required bool isTail,
});

/// Incrementally freezes completed top-level Markdown blocks and detects open
/// top-level code fences in `O(delta)` per streaming frame without flattening
/// `LiveTextRope`.
final class StreamingMarkdownTracker {
  static final RegExp _kDetailsOpenRe = RegExp(
    r'<details\b',
    caseSensitive: false,
  );
  static final RegExp _kDetailsCloseRe = RegExp(
    r'</details>',
    caseSensitive: false,
  );
  static final RegExp _kListMarkerRe = RegExp(
    r'^[ ]{0,3}(?:[-*+]\s|\d{1,9}[.)]\s)',
  );

  Object? _streamId;
  LiveTextRope? _lastRope;
  int _lastLength = 0;
  String _prefixAnchor = '';

  int _scanOffset = 0;
  int _committedOffset = 0;
  bool _hasNonBlankSinceCommit = false;
  bool _inFence = false;
  bool _fenceIsTopLevelCode = false;
  int _fenceChar = 0;
  int _fenceLen = 0;
  int _fenceCodeStart = 0;
  String _fenceLanguage = '';
  bool _inDisplayMath = false;
  int _detailsDepth = 0;
  bool _inList = false;
  bool _inBlockQuote = false;
  int _pendingListBlankEnd = -1;

  TextDirection? _contentDir;
  String _lastTailSlice = '';
  final List<CommittedStreamSegment> _committed = <CommittedStreamSegment>[];
  List<Map<String, Object?>> _tailBlocks = const <Map<String, Object?>>[];
  OpenFenceTail? _openFenceTail;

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

  List<CommittedStreamSegment> get committedSegments => _committed;
  List<Map<String, Object?>> get tailBlocks => _tailBlocks;
  OpenFenceTail? get openFenceTail => _openFenceTail;
  TextDirection? get contentDir => _contentDir;
  int get committedOffset => _committedOffset;
  bool get isEmpty =>
      _committed.isEmpty && _tailBlocks.isEmpty && _openFenceTail == null;

  void reset() {
    _streamId = null;
    _lastRope = null;
    _lastLength = 0;
    _prefixAnchor = '';
    _scanOffset = 0;
    _committedOffset = 0;
    _resetBlockFlags();
    _inFence = false;
    _fenceIsTopLevelCode = false;
    _fenceChar = 0;
    _fenceLen = 0;
    _fenceCodeStart = 0;
    _fenceLanguage = '';
    _inDisplayMath = false;
    _detailsDepth = 0;
    _contentDir = null;
    _lastTailSlice = '';
    _committed.clear();
    _tailBlocks = const <Map<String, Object?>>[];
    _openFenceTail = null;
  }

  void _resetBlockFlags() {
    _hasNonBlankSinceCommit = false;
    _inList = false;
    _inBlockQuote = false;
    _pendingListBlankEnd = -1;
  }

  /// Synchronizes the tracker with the latest streaming snapshot and returns
  /// whether the stream was reset (requiring committed widgets to rebuild).
  bool sync({
    required Object? streamId,
    required LiveTextRope? rope,
    required String markdown,
    required StreamAstParser parseBlocks,
  }) {
    final totalLen = rope?.length ?? markdown.length;
    final didReset = _ensureStreamContinuity(
      streamId,
      rope,
      markdown,
      totalLen,
    );
    if (totalLen == 0) {
      _tailBlocks = const <Map<String, Object?>>[];
      _openFenceTail = null;
      return didReset;
    }

    final delta = _sliceFrom(rope, markdown, _scanOffset);
    if (_contentDir == null && delta.isNotEmpty) {
      _contentDir = contentDirection(delta);
    }

    var pos = 0;
    while (pos < delta.length) {
      final nl = delta.indexOf('\n', pos);
      if (nl < 0) break;
      final line = delta.substring(pos, nl + 1);
      final lineStart = _scanOffset + pos;
      final lineEnd = _scanOffset + nl + 1;
      _processCompleteLine(
        line,
        lineStart,
        lineEnd,
        rope,
        markdown,
        parseBlocks,
      );
      pos = nl + 1;
    }
    _scanOffset += pos;
    final trailingIncomplete = pos < delta.length ? delta.substring(pos) : '';
    _updateTail(
      rope,
      markdown,
      totalLen,
      trailingIncomplete,
      delta.length,
      parseBlocks,
    );
    return didReset;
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

  String _sliceRange(LiveTextRope? rope, String markdown, int start, int end) {
    if (start >= end) return '';
    if (rope != null) {
      if (start == 0 && end == rope.length && rope.chunkCount > 1) {
        debugFullRopeSliceCount++;
      }
      return rope.sliceRange(start, end);
    }
    return markdown.substring(start, end);
  }

  void _commitAstRange(
    int start,
    int end,
    LiveTextRope? rope,
    String markdown,
    StreamAstParser parseBlocks,
  ) {
    final slice = _sliceRange(rope, markdown, start, end);
    if (slice.trim().isEmpty) return;
    final blocks = parseBlocks(slice, isTail: false);
    if (blocks.isNotEmpty) {
      _committed.add(CommittedAstSegment(blocks));
    }
  }

  void _processCompleteLine(
    String line,
    int lineStart,
    int lineEnd,
    LiveTextRope? rope,
    String markdown,
    StreamAstParser parseBlocks,
  ) {
    if (_inFence) {
      _processFenceLine(line, lineStart, lineEnd, rope, markdown, parseBlocks);
      return;
    }
    if (_isBlankLine(line)) {
      _processBlankLine(lineEnd, rope, markdown, parseBlocks);
      return;
    }
    if (_inList && _pendingListBlankEnd >= 0) {
      if (_isIndentedContinuation(line) || _kListMarkerRe.hasMatch(line)) {
        _pendingListBlankEnd = -1;
      } else {
        _commitAstRange(
          _committedOffset,
          _pendingListBlankEnd,
          rope,
          markdown,
          parseBlocks,
        );
        _committedOffset = _pendingListBlankEnd;
        _resetBlockFlags();
      }
    }
    _updateDetailsDepth(line);
    if (_detailsDepth > 0 || _updateDisplayMath(line)) {
      _hasNonBlankSinceCommit = true;
      return;
    }
    final fence = _parseOpeningFence(line);
    if (fence != null) {
      _openFence(fence, lineStart, lineEnd, rope, markdown, parseBlocks);
      return;
    }
    if (!_hasNonBlankSinceCommit) {
      if (_kListMarkerRe.hasMatch(line)) {
        _inList = true;
      } else if (_isBlockQuoteLine(line)) {
        _inBlockQuote = true;
      }
    } else if (!_inList && _kListMarkerRe.hasMatch(line)) {
      _inList = true;
    }
    _hasNonBlankSinceCommit = true;
  }

  void _processFenceLine(
    String line,
    int lineStart,
    int lineEnd,
    LiveTextRope? rope,
    String markdown,
    StreamAstParser parseBlocks,
  ) {
    if (!_isClosingFence(line, _fenceChar, _fenceLen)) return;
    _inFence = false;
    final wasTopLevel = _fenceIsTopLevelCode;
    _fenceIsTopLevelCode = false;
    if (wasTopLevel) {
      _committed.add(
        CommittedFenceSegment(
          language: _fenceLanguage,
          codeStart: _fenceCodeStart,
          codeEnd: lineStart,
        ),
      );
      _committedOffset = lineEnd;
      _resetBlockFlags();
      return;
    }
    if (_detailsDepth == 0 && !_inList && !_inBlockQuote && !_inDisplayMath) {
      _commitAstRange(_committedOffset, lineEnd, rope, markdown, parseBlocks);
      _committedOffset = lineEnd;
      _resetBlockFlags();
    }
  }

  void _processBlankLine(
    int lineEnd,
    LiveTextRope? rope,
    String markdown,
    StreamAstParser parseBlocks,
  ) {
    if (_detailsDepth > 0 || _inDisplayMath) return;
    if (!_hasNonBlankSinceCommit) {
      _committedOffset = lineEnd;
      return;
    }
    if (_inList) {
      _pendingListBlankEnd = lineEnd;
      return;
    }
    _commitAstRange(_committedOffset, lineEnd, rope, markdown, parseBlocks);
    _committedOffset = lineEnd;
    _resetBlockFlags();
  }

  void _openFence(
    (int, int, String) fence,
    int lineStart,
    int lineEnd,
    LiveTextRope? rope,
    String markdown,
    StreamAstParser parseBlocks,
  ) {
    final canCommitBefore =
        _hasNonBlankSinceCommit &&
        _detailsDepth == 0 &&
        !_inList &&
        !_inBlockQuote &&
        !_inDisplayMath;
    if (canCommitBefore && lineStart > _committedOffset) {
      _commitAstRange(_committedOffset, lineStart, rope, markdown, parseBlocks);
      _committedOffset = lineStart;
      _resetBlockFlags();
    }
    _inFence = true;
    _fenceChar = fence.$1;
    _fenceLen = fence.$2;
    _fenceLanguage = fence.$3;
    _fenceCodeStart = lineEnd;
    _fenceIsTopLevelCode =
        _detailsDepth == 0 &&
        !_inList &&
        !_inBlockQuote &&
        !_inDisplayMath &&
        _committedOffset == lineStart &&
        !_isSpecialFenceLanguage(_fenceLanguage);
    _hasNonBlankSinceCommit = true;
  }

  void _updateTail(
    LiveTextRope? rope,
    String markdown,
    int totalLen,
    String trailingIncomplete,
    int deltaLen,
    StreamAstParser parseBlocks,
  ) {
    if (_inFence && _fenceIsTopLevelCode) {
      final hideClosing =
          trailingIncomplete.isNotEmpty &&
          _isClosingFence(trailingIncomplete, _fenceChar, _fenceLen);
      final codeEnd = hideClosing ? _scanOffset : totalLen;
      _openFenceTail = OpenFenceTail(
        language: _fenceLanguage,
        codeStart: _fenceCodeStart,
        codeEnd: codeEnd,
      );
      _tailBlocks = const <Map<String, Object?>>[];
      _lastTailSlice = '';
      _recordSliceLength(deltaLen);
      return;
    }
    _openFenceTail = null;
    if (_committedOffset >= totalLen) {
      _tailBlocks = const <Map<String, Object?>>[];
      _lastTailSlice = '';
      _recordSliceLength(0);
      return;
    }
    final tailSlice = _sliceFrom(rope, markdown, _committedOffset);
    _recordSliceLength(tailSlice.length);
    if (tailSlice.trim().isEmpty) {
      _tailBlocks = const <Map<String, Object?>>[];
      _lastTailSlice = '';
      return;
    }
    if (tailSlice != _lastTailSlice) {
      _lastTailSlice = tailSlice;
      _tailBlocks = parseBlocks(tailSlice, isTail: true);
    }
  }

  static void _recordSliceLength(int len) {
    debugLastTailSliceLength = len;
    if (len > debugMaxTailSliceLength) debugMaxTailSliceLength = len;
  }

  void _updateDetailsDepth(String line) {
    if (!line.contains('<')) return;
    final opens = _kDetailsOpenRe.allMatches(line).length;
    final closes = _kDetailsCloseRe.allMatches(line).length;
    if (opens > 0 || closes > 0) {
      _detailsDepth = (_detailsDepth + opens - closes).clamp(0, 64);
    }
  }

  bool _updateDisplayMath(String line) {
    final trimmed = line.trim();
    if (_inDisplayMath) {
      if (trimmed.startsWith(r'$$') || trimmed.contains(r'\]')) {
        _inDisplayMath = false;
      }
      return true;
    }
    if (trimmed.startsWith(r'$$')) {
      final closesSameLine = trimmed.length > 2 && trimmed.endsWith(r'$$');
      if (!closesSameLine) {
        _inDisplayMath = true;
        return true;
      }
    }
    if (trimmed.contains(r'\[') && !trimmed.contains(r'\]')) {
      _inDisplayMath = true;
      return true;
    }
    return false;
  }

  static bool _isBlankLine(String line) {
    for (var i = 0; i < line.length; i++) {
      final c = line.codeUnitAt(i);
      if (c != 0x20 && c != 0x09 && c != 0x0A && c != 0x0D) return false;
    }
    return true;
  }

  static bool _isIndentedContinuation(String line) =>
      line.startsWith('  ') || line.startsWith('\t');

  static bool _isBlockQuoteLine(String line) {
    var i = 0;
    while (i < line.length && i < 3 && line.codeUnitAt(i) == 0x20) {
      i++;
    }
    return i < line.length && line.codeUnitAt(i) == 0x3E; // '>'
  }

  static bool _isSpecialFenceLanguage(String lang) {
    final lower = lang.toLowerCase();
    return lower == 'mermaid' ||
        lower == 'math' ||
        lower == 'latex' ||
        lower == 'tex';
  }

  static (int, int, String)? _parseOpeningFence(String line) {
    var i = 0;
    while (i < line.length && i < 3 && line.codeUnitAt(i) == 0x20) {
      i++;
    }
    if (i >= line.length) return null;
    final ch = line.codeUnitAt(i);
    if (ch != 0x60 && ch != 0x7E) return null; // '`' or '~'
    var count = 0;
    while (i + count < line.length && line.codeUnitAt(i + count) == ch) {
      count++;
    }
    if (count < 3) return null;
    final info = line.substring(i + count).trim();
    if (ch == 0x60 && info.contains('`')) return null;
    final ws = info.indexOf(RegExp(r'\s'));
    final lang = ws < 0 ? info : info.substring(0, ws);
    return (ch, count, lang);
  }

  static bool _isClosingFence(String line, int fenceChar, int minLen) {
    var i = 0;
    while (i < line.length && i < 3 && line.codeUnitAt(i) == 0x20) {
      i++;
    }
    var count = 0;
    while (i + count < line.length && line.codeUnitAt(i + count) == fenceChar) {
      count++;
    }
    if (count < minLen) return false;
    for (var j = i + count; j < line.length; j++) {
      final c = line.codeUnitAt(j);
      if (c != 0x20 && c != 0x09 && c != 0x0A && c != 0x0D) return false;
    }
    return true;
  }
}
