import 'dart:collection' show ListBase;

import 'package:flutter/widgets.dart' show visibleForTesting;

import 'markdown_block_parser.dart' show parseMarkdownSpanBlocks;
import 'markdown_inline_parser.dart' show MdLinkDef;
import 'markdown_parser_caches.dart';

export 'markdown_line_scanner.dart';
export 'markdown_parser_caches.dart';

/// O(1) immutable composite view over frozen prefix spans and active tail spans.
final class _JoinedSpanList extends ListBase<MdSpanBlock> {
  _JoinedSpanList(this._prefix, this._prefixLen, this._tail);

  final List<MdSpanBlock> _prefix;
  final int _prefixLen;
  final List<MdSpanBlock> _tail;

  @override
  int get length => _prefixLen + _tail.length;

  @override
  set length(int _) => throw UnsupportedError('unmodifiable span list');

  @override
  MdSpanBlock operator [](int index) =>
      index < _prefixLen ? _prefix[index] : _tail[index - _prefixLen];

  @override
  void operator []=(int index, MdSpanBlock value) =>
      throw UnsupportedError('unmodifiable span list');
}

/// Incremental Markdown block parser with O(1) prefix reuse, explicit monotonic
/// append-delta updates, CRLF-split protection, and bounded per-session caches.
class IncrementalMarkdownParser {
  final MdParserCaches caches = MdParserCaches();
  List<MdSpanBlock> _frozenBlocks = <MdSpanBlock>[];
  List<MdSpanBlock> _lastAllBlocks = const <MdSpanBlock>[];
  int _frozenOffset = 0;
  Map<String, MdLinkDef> _frozenRefs = const <String, MdLinkDef>{};
  Map<String, MdLinkDef> _refs = const <String, MdLinkDef>{};
  String? _fullText;
  final List<String> _frozenChunks = <String>[];
  final StringBuffer _tailBuf = StringBuffer();
  Object? _streamId;
  int _streamVersion = -1;
  int _streamLength = 0;
  int _lastWorkSteps = 0;
  int _totalWorkSteps = 0;

  List<MdSpanBlock> get frozenBlocks => _frozenBlocks;
  int get frozenOffset => _frozenOffset;
  Map<String, MdLinkDef> get refs => _refs;
  String get text => _prevFullText();

  @visibleForTesting
  int get debugLastWorkSteps => _lastWorkSteps;

  @visibleForTesting
  int get debugTotalWorkSteps => _totalWorkSteps;

  void reset() {
    _frozenBlocks = <MdSpanBlock>[];
    _lastAllBlocks = const <MdSpanBlock>[];
    _frozenOffset = 0;
    _frozenRefs = const <String, MdLinkDef>{};
    _refs = const <String, MdLinkDef>{};
    _fullText = null;
    _frozenChunks.clear();
    _tailBuf.clear();
    _streamId = null;
    _streamVersion = -1;
    _streamLength = 0;
    _lastWorkSteps = 0;
    _totalWorkSteps = 0;
    caches.clear();
  }

  /// Appends [delta] for monotonic `(streamId, version)` using only the unfrozen tail buffer.
  List<MdSpanBlock> appendDelta({
    required Object streamId,
    required int version,
    required String delta,
  }) {
    final isMonotonic = _streamId == streamId && version > _streamVersion;
    if (!isMonotonic) {
      reset();
      _streamId = streamId;
    } else if (_fullText != null) {
      _seedBuffersFromFullText(_fullText!);
      _fullText = null;
    }
    _tailBuf.write(delta);
    _streamVersion = version;
    _streamLength += delta.length;
    final tail = _tailBuf.toString();
    final work = MdBlockWorkCounter()..steps = tail.length;
    final oldFrozenOffset = _frozenOffset;
    final parsedTail = parseMarkdownSpanBlocks(
      tail,
      baseOffset: oldFrozenOffset,
      inheritedRefs: _frozenRefs.isEmpty ? null : _frozenRefs,
      caches: caches,
      work: work,
    );
    _refs = parsedTail.refs;
    final safeTail = _findSafeTailCut(
      parsedTail.spans,
      tail,
      baseOffset: oldFrozenOffset,
    );
    if (safeTail > 0) {
      _freezeTailFromDelta(
        parsedTail.spans,
        safeTail,
        tail,
        oldFrozenOffset: oldFrozenOffset,
        foundLinkDefs: parsedTail.foundLinkDefs,
        work: work,
      );
    }
    final remaining = safeTail == 0
        ? parsedTail.spans
        : parsedTail.spans.sublist(safeTail);
    _recordWork(work.steps);
    _lastAllBlocks = _composeResult(remaining);
    return _lastAllBlocks;
  }

  /// Updates the document using monotonic `(streamId, version, length)` tracking and
  /// zero-substring cursor offsets while guarding CRLF and frozen-prefix integrity.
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
    final needsRewind =
        !isMonotonicAppend ||
        _splitsCrlfBoundary(text, _frozenOffset) ||
        (_frozenOffset > 0 &&
            !_matchesFrozenPrefixFast(text, _prevFullText(), _frozenOffset));
    if (needsRewind) {
      _rewindFrozenForEdit(text);
    }
    _frozenChunks.clear();
    _tailBuf.clear();
    return _parseFullTextFromFrozen(text);
  }

  /// Full-string update entry point with mid-document edit fallback and CRLF split guard.
  List<MdSpanBlock> update(String text) {
    final prev = _prevFullText();
    if (identical(text, prev) || text == prev) {
      return _lastAllBlocks;
    }
    _streamId = null;
    _streamVersion = -1;
    _streamLength = text.length;
    _rewindFrozenForEdit(text);
    _frozenChunks.clear();
    _tailBuf.clear();
    return _parseFullTextFromFrozen(text);
  }

  String _prevFullText() {
    if (_fullText != null) return _fullText!;
    if (_frozenChunks.isEmpty && _tailBuf.isEmpty) return '';
    final buf = StringBuffer();
    for (final chunk in _frozenChunks) {
      buf.write(chunk);
    }
    buf.write(_tailBuf.toString());
    return buf.toString();
  }

  void _seedBuffersFromFullText(String full) {
    _frozenChunks.clear();
    _tailBuf.clear();
    if (_frozenOffset > 0) {
      _frozenChunks.add(full.substring(0, _frozenOffset));
    }
    if (_frozenOffset < full.length) {
      _tailBuf.write(full.substring(_frozenOffset));
    }
  }

  void _freezeTailFromDelta(
    List<MdSpanBlock> tailSpans,
    int safeTail,
    String tail, {
    required int oldFrozenOffset,
    required bool foundLinkDefs,
    required MdBlockWorkCounter work,
  }) {
    _frozenBlocks.addAll(tailSpans.take(safeTail));
    _frozenOffset = _frozenBlocks.last.end;
    final localCut = _frozenOffset - oldFrozenOffset;
    final frozenDelta = tail.substring(0, localCut);
    _frozenChunks.add(frozenDelta);
    _tailBuf
      ..clear()
      ..write(tail.substring(localCut));
    if (foundLinkDefs && frozenDelta.contains(']:')) {
      _frozenRefs = parseMarkdownSpanBlocks(
        frozenDelta,
        baseOffset: oldFrozenOffset,
        inheritedRefs: _frozenRefs.isEmpty ? null : _frozenRefs,
        caches: caches,
        work: work,
      ).refs;
    }
  }

  void _rewindFrozenForEdit(String text) {
    if (_frozenBlocks.isEmpty) {
      _frozenOffset = 0;
      return;
    }
    final cpLen = _commonPrefixLen(_prevFullText(), text);
    var keep = 0;
    while (keep < _frozenBlocks.length) {
      final blk = _frozenBlocks[keep];
      if (blk.end > cpLen || _splitsCrlfBoundary(text, blk.end)) break;
      keep++;
    }
    if (keep == 0) {
      _frozenBlocks = <MdSpanBlock>[];
      _frozenOffset = 0;
      _frozenRefs = const <String, MdLinkDef>{};
    } else if (keep < _frozenBlocks.length) {
      _frozenBlocks = _frozenBlocks.sublist(0, keep);
      _frozenOffset = _frozenBlocks.last.end;
      if (_frozenRefs.isNotEmpty) {
        _frozenRefs = parseMarkdownSpanBlocks(
          text,
          endOffset: _frozenOffset,
          caches: caches,
        ).refs;
      }
    }
  }

  List<MdSpanBlock> _parseFullTextFromFrozen(String fullText) {
    final work = MdBlockWorkCounter();
    final oldFrozenOffset = _frozenOffset;
    final parsedTail = parseMarkdownSpanBlocks(
      fullText,
      startOffset: oldFrozenOffset,
      inheritedRefs: _frozenRefs.isEmpty ? null : _frozenRefs,
      caches: caches,
      work: work,
    );
    _refs = parsedTail.refs;
    final safeTail = _findSafeTailCut(
      parsedTail.spans,
      fullText,
      baseOffset: 0,
    );
    if (safeTail > 0) {
      _frozenBlocks.addAll(parsedTail.spans.take(safeTail));
      _frozenOffset = _frozenBlocks.last.end;
      if (parsedTail.foundLinkDefs &&
          _containsRefDefInRange(fullText, oldFrozenOffset, _frozenOffset)) {
        _frozenRefs = parseMarkdownSpanBlocks(
          fullText,
          startOffset: oldFrozenOffset,
          endOffset: _frozenOffset,
          inheritedRefs: _frozenRefs.isEmpty ? null : _frozenRefs,
          caches: caches,
          work: work,
        ).refs;
      }
    }
    final remaining = safeTail == 0
        ? parsedTail.spans
        : parsedTail.spans.sublist(safeTail);
    _fullText = fullText;
    _recordWork(work.steps);
    _lastAllBlocks = _composeResult(remaining);
    return _lastAllBlocks;
  }

  List<MdSpanBlock> _composeResult(List<MdSpanBlock> remaining) =>
      _frozenBlocks.isEmpty
      ? remaining
      : _JoinedSpanList(_frozenBlocks, _frozenBlocks.length, remaining);

  void _recordWork(int steps) {
    _lastWorkSteps = steps;
    _totalWorkSteps += steps;
  }

  int _findSafeTailCut(
    List<MdSpanBlock> tailSpans,
    String text, {
    required int baseOffset,
  }) {
    final m = tailSpans.length;
    if (m == 0) return 0;
    final lastEnd = tailSpans[m - 1].end - baseOffset;
    if (!_endsWithBareCrAtEof(text, lastEnd) &&
        _hasTrailingBlankLine(text, lastEnd) &&
        _canFreezeOnTrailingBlank(tailSpans[m - 1].content)) {
      return m;
    }
    for (var idx = m - 1; idx >= 1; idx--) {
      final prev = tailSpans[idx - 1];
      final prevEnd = prev.end - baseOffset;
      if (_endsWithBareCrAtEof(text, prevEnd)) continue;
      if (_isSelfTerminating(prev.content) ||
          _hasBlankLineBetween(
            text,
            prevEnd,
            tailSpans[idx].start - baseOffset,
          )) {
        return idx;
      }
    }
    return 0;
  }
}

bool _containsRefDefInRange(String text, int start, int end) {
  final idx = text.indexOf(']:', start);
  return idx >= 0 && idx + 2 <= end;
}

bool _matchesFrozenPrefixFast(String next, String prev, int prefixLen) {
  if (next.length < prefixLen || prev.length < prefixLen) return false;
  if (prefixLen <= 96) {
    for (var i = 0; i < prefixLen; i++) {
      if (next.codeUnitAt(i) != prev.codeUnitAt(i)) return false;
    }
    return true;
  }
  const sample = 32;
  final mid = prefixLen >> 1;
  return _rangeEquals(next, prev, 0, sample) &&
      _rangeEquals(next, prev, mid, sample) &&
      _rangeEquals(next, prev, prefixLen - sample, sample);
}

bool _rangeEquals(String a, String b, int start, int len) {
  for (var i = 0; i < len; i++) {
    if (a.codeUnitAt(start + i) != b.codeUnitAt(start + i)) return false;
  }
  return true;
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

int _backtickRunLength(String text, int start) {
  var run = 0;
  while (start + run < text.length && text.codeUnitAt(start + run) == 0x60) {
    run++;
  }
  return run;
}

bool _isEscapedMathStart(String text, int index) {
  if (index + 1 >= text.length) return false;
  final next = text.codeUnitAt(index + 1);
  return next == 0x28 || next == 0x5B;
}

/// Checks whether [text] contains math delimiters (`$`, `$$`, `\(`, `\[`) outside inline
/// code spans (`` `...` ``), so shell/code literals never trigger math parsing.
bool textContainsMathDelimiter(String text) {
  var openTicks = 0;
  var i = 0;
  while (i < text.length) {
    final cu = text.codeUnitAt(i);
    if (cu == 0x60) {
      final run = _backtickRunLength(text, i);
      openTicks = openTicks == 0 ? run : (openTicks == run ? 0 : openTicks);
      i += run;
      continue;
    }
    if (openTicks == 0 &&
        (cu == 0x24 || (cu == 0x5C && _isEscapedMathStart(text, i)))) {
      return true;
    }
    i++;
  }
  return false;
}

/// True iff any non-code span from [startIndex] onward is a math block or carries math delimiters.
bool spansContainMath(List<MdSpanBlock> spans, {int startIndex = 0}) {
  for (var i = startIndex; i < spans.length; i++) {
    final content = spans[i].content;
    if (content.kind == MdSpanKind.fencedCode ||
        content.kind == MdSpanKind.indentedCode) {
      continue;
    }
    if (content.kind == MdSpanKind.mathBlock) return true;
    if (textContainsMathDelimiter(content.raw)) return true;
  }
  return false;
}
