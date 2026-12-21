import 'dart:math' as math;

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../feed/streaming_frame_scheduler.dart' show LiveTextRope;
import 'code_syntax_highlighter.dart';
import 'code_wrap_scope.dart';

/// Line-incremental syntax highlight cache for an open streaming code fence (`A-098`):
/// appends only newly completed lines on `\n` in `O(delta)` and paints the active partial line in base style.
final class OpenTailHighlightCache {
  String _linesText = '';
  final List<InlineSpan> _lineSpans = <InlineSpan>[];
  TextSpan? _linesSpan;
  Object? _styleKey;

  void reset() {
    _linesText = '';
    _lineSpans.clear();
    _linesSpan = null;
    _styleKey = null;
  }

  TextSpan build(
    String text,
    BistreThemeData theme, {
    required String language,
    required bool isOpen,
  }) {
    final painted = text.endsWith('\n')
        ? text.substring(0, text.length - 1)
        : text;
    if (!isOpen) {
      reset();
      return highlightCodeSpans(painted, theme, language: language);
    }
    final lastNl = painted.lastIndexOf('\n');
    if (lastNl < 0) {
      return TextSpan(text: painted, style: resolveCodeBaseStyle(theme));
    }
    final key = (theme, language);
    if (_styleKey != key) {
      reset();
      _styleKey = key;
    }
    final completeLines = painted.substring(0, lastNl + 1);
    final activeLine = painted.substring(lastNl + 1);
    if (completeLines != _linesText || _linesSpan == null) {
      if (_linesText.isNotEmpty &&
          completeLines.length > _linesText.length &&
          completeLines.startsWith(_linesText)) {
        final deltaLines = completeLines.substring(_linesText.length);
        _lineSpans.add(
          highlightCodeSpans(
            deltaLines,
            theme,
            language: language,
            cacheResult: false,
          ),
        );
      } else {
        _lineSpans
          ..clear()
          ..add(
            highlightCodeSpans(
              completeLines,
              theme,
              language: language,
              cacheResult: false,
            ),
          );
      }
      _linesText = completeLines;
      _linesSpan = _lineSpans.length == 1
          ? _lineSpans.first as TextSpan
          : TextSpan(
              children: List<InlineSpan>.of(_lineSpans, growable: false),
            );
    }
    return activeLine.isEmpty
        ? _linesSpan!
        : TextSpan(
            children: <InlineSpan>[
              _linesSpan!,
              TextSpan(text: activeLine, style: resolveCodeBaseStyle(theme)),
            ],
          );
  }
}

/// Counts non-trailing-whitespace lines in the active streaming code fence tail.
int countCodeTailLines(String tail) {
  var trimmedEnd = tail.length;
  while (trimmedEnd > 0 && tail.codeUnitAt(trimmedEnd - 1) <= 0x20) {
    trimmedEnd--;
  }
  if (trimmedEnd == 0) return 0;
  var newlines = 0;
  for (var i = 0; i < trimmedEnd; i++) {
    if (tail.codeUnitAt(i) == 0x0A) newlines++;
  }
  return newlines + 1;
}

/// Throttles code-card header line-count label formatting to ~8 Hz while streaming.
final class CodeLangLabelCache {
  int _lines = -1;
  String _lang = '';
  bool _isolateLtr = false;
  BistreLocaleCatalog? _catalog;
  String _label = '';
  Duration? _lastStamp;

  String resolve(
    BistreLocalizationController l10n, {
    required String language,
    required int lineCount,
    required bool isOpen,
    bool isRtl = false,
  }) {
    final now = SchedulerBinding.instance.currentFrameTimeStamp;
    final isolateLang = isRtl || l10n.textDirection == TextDirection.rtl;
    final staleMeta =
        _lang != language ||
        _isolateLtr != isolateLang ||
        _catalog != l10n.currentCatalog ||
        _label.isEmpty;
    final due =
        !isOpen ||
        lineCount <= 20 ||
        _lastStamp == null ||
        now < _lastStamp! ||
        now - _lastStamp! >= const Duration(milliseconds: 120);
    if (!staleMeta && (_lines == lineCount || !due)) return _label;
    _lines = lineCount;
    _lang = language;
    _isolateLtr = isolateLang;
    _catalog = l10n.currentCatalog;
    _lastStamp = now;
    final langToken = language.isEmpty
        ? l10n.t(L10nKey.modeCode)
        : (isolateLang ? l10n.isolateLtr(language) : language);
    return _label = l10n.t(L10nKey.chatCodeHeader, <String, Object?>{
      'language': langToken,
      'count': lineCount,
    });
  }
}

/// Maintains completed immutable code chunks and the live tail widget for `FencedCodeCard`.
final class CodeChunkController {
  final List<String> _completedTexts = <String>[];
  final List<Widget> completedChunks = <Widget>[];
  final OpenTailHighlightCache _openTailCache = OpenTailHighlightCache();

  Object? _chunkStyleKey;
  LiveTextRope? _lastRope;
  int _lastRopeBase = -1;
  int _completeOffset = 0;
  String _completeHead = '';
  String _completeTail = '';
  int lineCount = 1;
  int completedVersion = 0;
  int tailVersion = 0;
  String _tailText = '';
  bool _tailWasOpen = false;
  Widget? tailWidget;

  bool _canResumeCompletePrefix(String buf, int base, int len) =>
      completedChunks.isNotEmpty &&
      len >= _completeOffset &&
      (_completeHead.isEmpty || buf.startsWith(_completeHead, base)) &&
      (_completeTail.isEmpty ||
          buf.startsWith(
            _completeTail,
            base + _completeOffset - _completeTail.length,
          ));

  void reset() {
    _completedTexts.clear();
    completedChunks.clear();
    _lastRope = null;
    _lastRopeBase = -1;
    _completeOffset = 0;
    _completeHead = '';
    _completeTail = '';
    _tailText = '';
    _tailWasOpen = false;
    _openTailCache.reset();
    tailWidget = null;
    completedVersion++;
    tailVersion++;
  }

  void _ensureStyle(BistreThemeData theme, bool wrap, String language) {
    final styleKey = (theme, wrap, language);
    if (styleKey != _chunkStyleKey) {
      _chunkStyleKey = styleKey;
      reset();
    }
  }

  (int consumed, int totalLines, bool changed) _appendCompletedChunks(
    String source,
    int scanStart,
    int scanEnd,
    int initialLines, {
    required BistreThemeData theme,
    required bool wrap,
    required String language,
  }) {
    var chunkStart = scanStart;
    var lines = 0;
    var totalLines = initialLines;
    var changed = false;
    for (var i = scanStart; i < scanEnd; i++) {
      if (source.codeUnitAt(i) != 0x0A) continue;
      if (++lines == kCodeChunkLines) {
        final chunkText = source.substring(chunkStart, i + 1);
        _completedTexts.add(chunkText);
        completedChunks.add(
          _buildChunk(chunkText, theme, wrap, language: language),
        );
        changed = true;
        chunkStart = i + 1;
        totalLines += kCodeChunkLines;
        lines = 0;
      }
    }
    return (chunkStart - scanStart, totalLines, changed);
  }

  void syncFromString(
    String buf,
    int base,
    int end,
    BistreThemeData theme,
    bool wrap, {
    required String language,
    required bool isOpen,
  }) {
    final len = end - base;
    _ensureStyle(theme, wrap, language);
    var keep = 0;
    var offset = 0;
    if (_canResumeCompletePrefix(buf, base, len)) {
      keep = completedChunks.length;
      offset = _completeOffset;
    } else {
      while (keep < _completedTexts.length) {
        final chunk = _completedTexts[keep];
        if (offset + chunk.length > len ||
            !buf.startsWith(chunk, base + offset)) {
          break;
        }
        offset += chunk.length;
        keep++;
      }
    }
    var completedChanged = false;
    if (keep < _completedTexts.length) {
      _completedTexts.removeRange(keep, _completedTexts.length);
      completedChunks.removeRange(keep, completedChunks.length);
      completedChanged = true;
    }
    final (consumed, totalLines, appended) = _appendCompletedChunks(
      buf,
      base + offset,
      end,
      keep * kCodeChunkLines,
      theme: theme,
      wrap: wrap,
      language: language,
    );
    if (completedChanged || appended) completedVersion++;
    final start = offset + consumed;
    _completeOffset = start;
    if (start > 0) {
      final sample = math.min(32, start);
      _completeHead = buf.substring(base, base + sample);
      _completeTail = buf.substring(base + start - sample, base + start);
    } else {
      _completeHead = '';
      _completeTail = '';
    }
    final tail = start < len ? buf.substring(base + start, end) : '';
    _updateTail(
      tail,
      totalLines,
      theme,
      wrap,
      language: language,
      isOpen: isOpen,
    );
  }

  void syncFromRope(
    LiveTextRope rope,
    int base,
    int end,
    BistreThemeData theme,
    bool wrap, {
    required String language,
    required bool isOpen,
  }) {
    final len = end - base;
    _ensureStyle(theme, wrap, language);
    final prefixOk =
        identical(_lastRope, rope) &&
        _lastRopeBase == base &&
        len >= _completeOffset &&
        (_completeHead.isEmpty ||
            rope.sliceRange(base, base + _completeHead.length) ==
                _completeHead) &&
        (_completeTail.isEmpty ||
            rope.sliceRange(
                  base + _completeOffset - _completeTail.length,
                  base + _completeOffset,
                ) ==
                _completeTail);
    if (completedChunks.isNotEmpty && !prefixOk) {
      reset();
    }
    _lastRope = rope;
    _lastRopeBase = base;
    final fresh = rope.sliceRange(base + _completeOffset, end);
    final (localStart, totalLines, appended) = _appendCompletedChunks(
      fresh,
      0,
      fresh.length,
      completedChunks.length * kCodeChunkLines,
      theme: theme,
      wrap: wrap,
      language: language,
    );
    if (appended) completedVersion++;
    _completeOffset += localStart;
    if (_completeOffset > 0) {
      final sample = math.min(32, _completeOffset);
      _completeHead = rope.sliceRange(base, base + sample);
      _completeTail = rope.sliceRange(
        base + _completeOffset - sample,
        base + _completeOffset,
      );
    } else {
      _completeHead = '';
      _completeTail = '';
    }
    final tail = localStart < fresh.length
        ? (localStart == 0 ? fresh : fresh.substring(localStart))
        : '';
    _updateTail(
      tail,
      totalLines,
      theme,
      wrap,
      language: language,
      isOpen: isOpen,
    );
  }

  void _updateTail(
    String tail,
    int completedLines,
    BistreThemeData theme,
    bool wrap, {
    required String language,
    required bool isOpen,
  }) {
    var totalLines = completedLines;
    if (tail.isNotEmpty) {
      if (tail != _tailText || _tailWasOpen != isOpen || tailWidget == null) {
        _tailText = tail;
        _tailWasOpen = isOpen;
        tailWidget = CodeChunkRichText(
          span: _openTailCache.build(
            tail,
            theme,
            language: language,
            isOpen: isOpen,
          ),
          softWrap: wrap,
        );
        tailVersion++;
      }
      totalLines += countCodeTailLines(tail);
    } else if (tailWidget != null) {
      _tailText = '';
      _openTailCache.reset();
      tailWidget = null;
      tailVersion++;
    }
    lineCount = totalLines > 0 ? totalLines : 1;
  }

  Widget _buildChunk(
    String text,
    BistreThemeData theme,
    bool wrap, {
    required String language,
  }) {
    final painted = text.endsWith('\n')
        ? text.substring(0, text.length - 1)
        : text;
    return CodeChunkRichText(
      span: highlightCodeSpans(painted, theme, language: language),
      softWrap: wrap,
    );
  }
}
