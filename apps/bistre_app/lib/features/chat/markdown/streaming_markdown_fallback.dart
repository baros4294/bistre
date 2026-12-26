import 'package:flutter/widgets.dart' show TextDirection;

import '../../../bridge/display_frame.dart';

/// Pure-Dart incremental block-commit projector used only when `libbistre_ffi.so`
/// is unavailable (pure-Dart widget/unit tests). Mirrors Rust `StreamFrameProjector`.
final class DartStreamFallback {
  String _pending = '';
  int _scanPos = 0;
  int _totalUtf16 = 0;
  int _committedUtf16 = 0;
  int _committedCount = 0;
  TextDirection? _contentDir;

  bool _hasNonBlank = false;
  bool _inFence = false;
  bool _fenceTopCode = false;
  int _fenceChar = 0;
  int _fenceLen = 0;
  int _fenceCodeStartUtf16 = 0;
  String _fenceLang = '';
  int _fenceLineCount = 0;
  bool _fenceIsSvg = false;
  bool _inDisplayMath = false;
  int _detailsDepth = 0;
  bool _inList = false;
  bool _inBlockquote = false;
  int? _pendingListBlankEnd;
  int _pendingListBlankUtf16 = 0;

  int get committedCount => _committedCount;
  int get committedUtf16 => _committedUtf16;
  TextDirection? get contentDir => _contentDir;

  void reset() {
    _pending = '';
    _scanPos = 0;
    _totalUtf16 = 0;
    _committedUtf16 = 0;
    _committedCount = 0;
    _contentDir = null;
    _inFence = false;
    _fenceTopCode = false;
    _fenceChar = 0;
    _fenceLen = 0;
    _fenceCodeStartUtf16 = 0;
    _fenceLang = '';
    _fenceLineCount = 0;
    _fenceIsSvg = false;
    _inDisplayMath = false;
    _detailsDepth = 0;
    _resetBlockFlags();
  }

  void _resetBlockFlags() {
    _hasNonBlank = false;
    _inList = false;
    _inBlockquote = false;
    _pendingListBlankEnd = null;
  }

  int pushDelta(String delta, List<DisplayBlock> blocks) {
    final prevCommitted = _committedCount;
    _pending = _pending.isEmpty ? delta : '$_pending$delta';
    final unscannedLen = _pending.length - _scanPos;
    _totalUtf16 += delta.length;
    var cursorUtf16 = _totalUtf16 - unscannedLen;
    var scanPos = _scanPos;

    if (blocks.length > prevCommitted) {
      blocks.removeRange(prevCommitted, blocks.length);
    }

    while (scanPos < _pending.length) {
      final nl = _pending.indexOf('\n', scanPos);
      if (nl < 0) break;
      final lineEnd = nl + 1;
      final line = _pending.substring(scanPos, lineEnd);
      final lineStartUtf16 = cursorUtf16;
      final lineEndUtf16 = cursorUtf16 + line.length;
      final consumed = _processLine(
        line,
        scanPos,
        lineEnd,
        lineStartUtf16,
        lineEndUtf16,
        blocks,
      );
      cursorUtf16 = lineEndUtf16;
      scanPos = lineEnd - consumed;
    }
    _scanPos = scanPos;
    return _appendTail(blocks);
  }

  int _processLine(
    String line,
    int lineStart,
    int lineEnd,
    int lineStartUtf16,
    int lineEndUtf16,
    List<DisplayBlock> blocks,
  ) {
    if (_inFence) {
      return _handleInFence(
        line,
        lineEnd,
        lineStartUtf16,
        lineEndUtf16,
        blocks,
      );
    }
    final trimmed = line.trim();
    if (trimmed.isEmpty) {
      return _handleBlank(lineEnd, lineEndUtf16, blocks);
    }
    var consumed = 0;
    if (_pendingListBlankEnd case final pendingEnd?) {
      if (_isListContinuation(line)) {
        _pendingListBlankEnd = null;
      } else {
        consumed = _commitPrefix(pendingEnd, _pendingListBlankUtf16, blocks);
        _resetBlockFlags();
      }
    }
    final adjStart = lineStart - consumed;
    final adjEnd = lineEnd - consumed;
    if (_inDisplayMath) {
      if (trimmed == r'$$') {
        _inDisplayMath = false;
        consumed += _commitPrefix(adjEnd, lineEndUtf16, blocks);
        _resetBlockFlags();
      }
      return consumed;
    }
    final fence = _parseFenceOpen(line);
    if (fence != null) {
      return consumed +
          _handleFenceOpen(
            fence.$1,
            fence.$2,
            fence.$3,
            adjStart,
            adjEnd,
            lineStartUtf16,
            lineEndUtf16,
            blocks,
          );
    }
    return _updateNonFence(
      line,
      trimmed,
      adjEnd,
      lineEndUtf16,
      consumed,
      blocks,
    );
  }

  int _handleInFence(
    String line,
    int lineEnd,
    int lineStartUtf16,
    int lineEndUtf16,
    List<DisplayBlock> blocks,
  ) {
    if (_isFenceClose(line, _fenceChar, _fenceLen)) {
      final isTopCode = _fenceTopCode;
      _inFence = false;
      _fenceTopCode = false;
      if (isTopCode) {
        blocks.add(
          CodeDisplayBlock(
            id: 'c:$_fenceCodeStartUtf16',
            language: _fenceLang,
            code: '',
            lineCount: _fenceLineCount < 1 ? 1 : _fenceLineCount,
            isOpen: false,
            isSvg: _fenceIsSvg,
            codeStartUtf16: _fenceCodeStartUtf16,
            codeEndUtf16: lineStartUtf16,
          ),
        );
        _committedCount = blocks.length;
        final drained = _drainPrefix(lineEnd, lineEndUtf16);
        _resetBlockFlags();
        return drained;
      }
      if (_detailsDepth == 0 && !_inList && !_inBlockquote) {
        final drained = _commitPrefix(lineEnd, lineEndUtf16, blocks);
        _resetBlockFlags();
        return drained;
      }
      return 0;
    }
    if (_fenceTopCode) {
      _fenceLineCount++;
      if (_fenceLineCount == 1 && !_fenceIsSvg) {
        _fenceIsSvg = line.trimLeft().toLowerCase().startsWith('<svg');
      }
      return _drainPrefix(lineEnd, lineEndUtf16);
    }
    return 0;
  }

  int _handleBlank(int lineEnd, int lineEndUtf16, List<DisplayBlock> blocks) {
    if (_inDisplayMath || _detailsDepth > 0) return 0;
    if (_inList) {
      _pendingListBlankEnd = lineEnd;
      _pendingListBlankUtf16 = lineEndUtf16;
      return 0;
    }
    if (_hasNonBlank) {
      final drained = _commitPrefix(lineEnd, lineEndUtf16, blocks);
      _resetBlockFlags();
      return drained;
    }
    return _drainPrefix(lineEnd, lineEndUtf16);
  }

  int _handleFenceOpen(
    int fChar,
    int fLen,
    String info,
    int lineStart,
    int lineEnd,
    int lineStartUtf16,
    int lineEndUtf16,
    List<DisplayBlock> blocks,
  ) {
    var consumed = 0;
    final topLevel = _detailsDepth == 0 && !_inList && !_inBlockquote;
    final lang = info.isEmpty ? '' : info.split(RegExp(r'\s+')).first;
    final lowerLang = lang.toLowerCase();
    const special = <String>{'mermaid', 'svg', 'math', 'latex', 'tex'};
    if (topLevel && _hasNonBlank && lineStart > 0) {
      consumed = _commitPrefix(lineStart, lineStartUtf16, blocks);
      _resetBlockFlags();
    }
    _inFence = true;
    _fenceChar = fChar;
    _fenceLen = fLen;
    _fenceTopCode = topLevel && !special.contains(lowerLang);
    _fenceLang = lang;
    _fenceCodeStartUtf16 = lineEndUtf16;
    _fenceLineCount = 0;
    _fenceIsSvg = lowerLang == 'svg';
    _hasNonBlank = true;
    if (_fenceTopCode) {
      consumed += _drainPrefix(lineEnd - consumed, lineEndUtf16);
    }
    return consumed;
  }

  int _updateNonFence(
    String line,
    String trimmed,
    int lineEnd,
    int lineEndUtf16,
    int consumed,
    List<DisplayBlock> blocks,
  ) {
    if (trimmed == r'$$') {
      _inDisplayMath = true;
      _hasNonBlank = true;
      return consumed;
    }
    final lower = trimmed.toLowerCase();
    if (lower.contains('<details')) _detailsDepth++;
    if (lower.contains('</details>')) {
      if (_detailsDepth > 0) _detailsDepth--;
      if (_detailsDepth == 0 && !_inList && !_inBlockquote) {
        final drained = _commitPrefix(lineEnd, lineEndUtf16, blocks);
        _resetBlockFlags();
        return consumed + drained;
      }
    }
    if (!_hasNonBlank) {
      _inList = _isListMarker(line);
      _inBlockquote = trimmed.startsWith('>');
    }
    _hasNonBlank = true;
    return consumed;
  }

  int _commitPrefix(int prefixLen, int targetUtf16, List<DisplayBlock> blocks) {
    final slice = _pending.substring(0, prefixLen);
    if (slice.trim().isNotEmpty) {
      final frame = projectDisplayFrame(slice);
      _contentDir ??= frame.contentDir;
      for (var i = 0; i < frame.blocks.length; i++) {
        blocks.add(
          _rekeyFallbackBlock(frame.blocks[i], 'b:$_committedUtf16:$i'),
        );
      }
      _committedCount = blocks.length;
    }
    return _drainPrefix(prefixLen, targetUtf16);
  }

  int _drainPrefix(int prefixLen, int targetUtf16) {
    final clamped = prefixLen > _pending.length ? _pending.length : prefixLen;
    _pending = _pending.substring(clamped);
    _committedUtf16 = targetUtf16;
    return clamped;
  }

  int _appendTail(List<DisplayBlock> blocks) {
    if (_inFence && _fenceTopCode) {
      final extra = _pending.substring(_scanPos).trim().isNotEmpty ? 1 : 0;
      final lineCount = _fenceLineCount + extra;
      blocks.add(
        CodeDisplayBlock(
          id: 'c:$_fenceCodeStartUtf16',
          language: _fenceLang,
          code: '',
          lineCount: lineCount < 1 ? 1 : lineCount,
          isOpen: true,
          isSvg: _fenceIsSvg,
          codeStartUtf16: _fenceCodeStartUtf16,
          codeEndUtf16: _totalUtf16,
        ),
      );
      return 0;
    }
    if (_pending.trim().isEmpty) return 0;
    final frame = projectDisplayFrame(_pending, isStreaming: true);
    _contentDir ??= frame.contentDir;
    for (var i = 0; i < frame.blocks.length; i++) {
      blocks.add(_rekeyFallbackBlock(frame.blocks[i], 't:$_committedUtf16:$i'));
    }
    return _pending.length;
  }
}

DisplayBlock _rekeyFallbackBlock(DisplayBlock block, String id) =>
    switch (block) {
      ParagraphDisplayBlock(:final dir, :final runs, :final plain) =>
        ParagraphDisplayBlock(id: id, dir: dir, runs: runs, plain: plain),
      HeadingDisplayBlock(
        :final level,
        :final dir,
        :final runs,
        :final plain,
      ) =>
        HeadingDisplayBlock(
          id: id,
          level: level,
          dir: dir,
          runs: runs,
          plain: plain,
        ),
      _ => block,
    };

(int, int, String)? _parseFenceOpen(String line) {
  final trimmed = _trimLineEnd(line);
  var indent = 0;
  while (indent < 3 &&
      indent < trimmed.length &&
      trimmed.codeUnitAt(indent) == 0x20) {
    indent++;
  }
  if (indent >= trimmed.length) return null;
  final ch = trimmed.codeUnitAt(indent);
  if (ch != 0x60 && ch != 0x7E) return null;
  var len = 0;
  while (indent + len < trimmed.length &&
      trimmed.codeUnitAt(indent + len) == ch) {
    len++;
  }
  if (len < 3) return null;
  final info = trimmed.substring(indent + len).trim();
  if (ch == 0x60 && info.contains('`')) return null;
  return (ch, len, info);
}

bool _isFenceClose(String line, int fenceChar, int fenceLen) {
  final trimmed = _trimLineEnd(line);
  var indent = 0;
  while (indent < 3 &&
      indent < trimmed.length &&
      trimmed.codeUnitAt(indent) == 0x20) {
    indent++;
  }
  var count = 0;
  while (indent + count < trimmed.length &&
      trimmed.codeUnitAt(indent + count) == fenceChar) {
    count++;
  }
  if (count < fenceLen) return false;
  return trimmed.substring(indent + count).trim().isEmpty;
}

String _trimLineEnd(String line) {
  var end = line.length;
  while (end > 0) {
    final c = line.codeUnitAt(end - 1);
    if (c != 0x0A && c != 0x0D) break;
    end--;
  }
  return line.substring(0, end);
}

bool _isListMarker(String line) {
  var i = 0;
  while (i < 3 && i < line.length && line.codeUnitAt(i) == 0x20) {
    i++;
  }
  if (i >= line.length) return false;
  final first = line.codeUnitAt(i);
  if (first == 0x2D || first == 0x2A || first == 0x2B) {
    return i + 1 < line.length && line.codeUnitAt(i + 1) <= 0x20;
  }
  if (first >= 0x30 && first <= 0x39) {
    var digits = 0;
    while (digits < 9 && i + digits < line.length) {
      final c = line.codeUnitAt(i + digits);
      if (c < 0x30 || c > 0x39) break;
      digits++;
    }
    if (i + digits + 1 >= line.length) return false;
    final punct = line.codeUnitAt(i + digits);
    return (punct == 0x2E || punct == 0x29) &&
        line.codeUnitAt(i + digits + 1) <= 0x20;
  }
  return false;
}

bool _isListContinuation(String line) =>
    _isListMarker(line) || line.startsWith('  ') || line.startsWith('\t');
