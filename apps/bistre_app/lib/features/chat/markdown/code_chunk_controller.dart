import 'package:flutter/widgets.dart';

import '../../../design/layout/formatters.dart' show bidiIsolateRtl;
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../feed/streaming_frame_scheduler.dart' show LiveTextRope;
import 'code_syntax_highlighter.dart';
import 'code_wrap_scope.dart';

/// Line-incremental syntax highlight cache for an open streaming code fence:
/// appends only newly completed lines on `\n` in `O(delta)` and paints the active partial line in base style.
final class OpenTailHighlightCache {
  String _linesText = '';
  final List<InlineSpan> _lineSpans = [];
  TextSpan? _linesSpan;
  Object? _styleKey;

  void reset() {
    _linesText = '';
    _lineSpans.clear();
    _linesSpan = null;
    _styleKey = null;
  }

  TextSpan? takeChunkSpan(
    String painted,
    BistreThemeData theme, {
    required String language,
  }) {
    if (_linesText.isEmpty ||
        _lineSpans.isEmpty ||
        _styleKey != (theme, language) ||
        painted.length < _linesText.length ||
        !painted.startsWith(_linesText)) {
      return null;
    }
    final spans = <InlineSpan>[
      ..._lineSpans,
      if (painted.length > _linesText.length)
        highlightCodeSpans(
          painted.substring(_linesText.length),
          theme,
          language: language,
          cacheResult: false,
        ),
    ];
    reset();
    return spans.length == 1
        ? spans.first as TextSpan
        : TextSpan(style: resolveCodeBaseStyle(theme), children: spans);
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
      final reused = takeChunkSpan(painted, theme, language: language);
      if (reused != null) return reused;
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
      final isAppend =
          _linesText.isNotEmpty &&
          completeLines.length > _linesText.length &&
          completeLines.startsWith(_linesText);
      if (!isAppend) _lineSpans.clear();
      _lineSpans.add(
        highlightCodeSpans(
          isAppend ? completeLines.substring(_linesText.length) : completeLines,
          theme,
          language: language,
          cacheResult: false,
        ),
      );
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
            children: [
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

/// Caches code-card header labels, keeping a stable language label while open
/// and formatting the exact localized line count once the fence closes.
final class CodeLangLabelCache {
  int _lines = -1;
  String _lang = '';
  bool _isOpen = false;
  bool _isRtl = false;
  bool _isRtlLocale = false;
  BistreLocaleCatalog? _catalog;
  String _label = '';

  String resolve(
    BistreLocalizationController l10n, {
    required String language,
    required int lineCount,
    required bool isOpen,
    bool isRtl = false,
  }) {
    final isRtlLocale = l10n.textDirection == TextDirection.rtl;
    final isolateLang = isRtl || isRtlLocale;
    final staleMeta =
        _lang != language ||
        _isOpen != isOpen ||
        _isRtl != isRtl ||
        _isRtlLocale != isRtlLocale ||
        _catalog != l10n.currentCatalog ||
        _label.isEmpty;
    if (!staleMeta && (isOpen || _lines == lineCount)) return _label;
    _lines = lineCount;
    _lang = language;
    _isOpen = isOpen;
    _isRtl = isRtl;
    _isRtlLocale = isRtlLocale;
    _catalog = l10n.currentCatalog;
    final langToken = language.isEmpty
        ? l10n.t(L10nKey.modeCode)
        : (isolateLang ? l10n.isolateLtr(language) : language);
    if (isOpen) return _label = langToken;
    final header = l10n.t(L10nKey.chatCodeHeader, {
      'language': langToken,
      'count': lineCount,
    });
    if (!isRtlLocale) return _label = header;
    final open = header.indexOf('(', langToken.length);
    final close = header.lastIndexOf(')');
    if (open < 0 || close <= open + 1) return _label = header;
    return _label =
        '${header.substring(0, open + 1)}'
        '${bidiIsolateRtl(header.substring(open + 1, close))}'
        '${header.substring(close)}';
  }
}

typedef _ChunkStyle = (BistreThemeData, bool, String, bool);

/// Maintains completed immutable code chunks, frozen open-chunk lines, and the
/// single active typing line for `FencedCodeCard`.
final class CodeChunkController {
  final List<String> _completedTexts = [];
  final List<Widget> completedChunks = [];
  final List<Widget> pendingLines = [];
  final List<InlineSpan> _pendingLineSpans = [];
  final OpenTailHighlightCache _openTailCache = OpenTailHighlightCache();

  Object? _chunkStyleKey;
  LiveTextRope? _lastRope;
  int _lastRopeBase = -1, _completeOffset = 0, _completeLineOffset = 0;
  int _pendingLineCount = 0, lineCount = 1;
  int completedVersion = 0, resetVersion = 0, tailVersion = 0;
  int activeLineVersion = 0;
  String _tailText = '', _activeLineText = '';
  bool _tailWasOpen = false;
  Widget? tailWidget;
  Widget? activeLineWidget;

  bool _canResumeCompletePrefix(String buf, int base, int len) {
    if (completedChunks.isEmpty || len < _completeOffset) return false;
    if (_completedTexts.isNotEmpty) {
      final tail = _completedTexts.last;
      return buf.startsWith(_completedTexts.first, base) &&
          buf.startsWith(tail, base + _completeOffset - tail.length);
    }
    final rope = _lastRope;
    if (rope == null) return false;
    final n = _completeOffset < 32 ? _completeOffset : 32;
    return buf.startsWith(
          rope.sliceRange(_lastRopeBase, _lastRopeBase + n),
          base,
        ) &&
        buf.startsWith(
          rope.sliceRange(
            _lastRopeBase + _completeOffset - n,
            _lastRopeBase + _completeOffset,
          ),
          base + _completeOffset - n,
        );
  }

  void reset() {
    _completedTexts.clear();
    completedChunks.clear();
    pendingLines.clear();
    _pendingLineSpans.clear();
    _lastRope = null;
    _lastRopeBase = -1;
    _completeOffset = 0;
    _completeLineOffset = 0;
    _pendingLineCount = 0;
    _tailText = '';
    _activeLineText = '';
    _tailWasOpen = false;
    _openTailCache.reset();
    tailWidget = null;
    activeLineWidget = null;
    completedVersion++;
    resetVersion++;
    tailVersion++;
    activeLineVersion++;
  }

  void _ensureStyle(BistreThemeData theme, bool wrap, String language) {
    final styleKey = (theme, wrap, language);
    if (styleKey != _chunkStyleKey) {
      final hadStyle = _chunkStyleKey != null;
      _chunkStyleKey = styleKey;
      if (hadStyle) reset();
    }
  }

  (int, int, bool) _appendCompletedChunks(
    String source,
    int scanStart,
    int scanEnd,
    int initialLines,
    _ChunkStyle style, {
    required bool trackTexts,
  }) {
    var chunkStart = scanStart, lines = 0, totalLines = initialLines;
    var changed = false;
    for (var i = scanStart; i < scanEnd; i++) {
      if (source.codeUnitAt(i) != 0x0A) continue;
      if (++lines == kCodeChunkLines) {
        final chunkText = source.substring(chunkStart, i + 1);
        if (trackTexts) _completedTexts.add(chunkText);
        completedChunks.add(_buildChunk(chunkText, style));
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
    final len = end - base, style = (theme, wrap, language, isOpen);
    _ensureStyle(theme, wrap, language);
    var keep = 0, offset = 0;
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
    if (keep < completedChunks.length) {
      if (keep < _completedTexts.length) {
        _completedTexts.removeRange(keep, _completedTexts.length);
      }
      completedChunks.removeRange(keep, completedChunks.length);
      _lastRope = null;
      _lastRopeBase = -1;
      completedChanged = true;
      resetVersion++;
    }
    final (consumed, totalLines, appended) = _appendCompletedChunks(
      buf,
      base + offset,
      end,
      keep * kCodeChunkLines,
      style,
      trackTexts: true,
    );
    if (completedChanged || appended) completedVersion++;
    final start = offset + consumed;
    _completeOffset = start;
    _completeLineOffset = start;
    _pendingLineCount = 0;
    if (pendingLines.isNotEmpty) {
      pendingLines.clear();
      _pendingLineSpans.clear();
      tailVersion++;
    }
    _clearActiveLine();
    final tail = start < len ? buf.substring(base + start, end) : '';
    _updateTail(tail, totalLines, style);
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
    final len = end - base, style = (theme, wrap, language, isOpen);
    _ensureStyle(theme, wrap, language);
    final hasState =
        completedChunks.isNotEmpty ||
        pendingLines.isNotEmpty ||
        activeLineWidget != null ||
        tailWidget != null;
    final prefixOk =
        rope.sameSource(_lastRope) &&
        _lastRopeBase == base &&
        len >= _completeLineOffset;
    if (hasState && !prefixOk) reset();
    _lastRope = rope;
    _lastRopeBase = base;
    if (isOpen) {
      final fresh = rope.sliceRange(base + _completeLineOffset, end);
      _syncOpenSlice(fresh, style);
      return;
    }
    if (pendingLines.isNotEmpty || activeLineWidget != null || _tailWasOpen) {
      final fresh = rope.sliceRange(base + _completeLineOffset, end);
      _closeFromOpenSlice(fresh, style);
      return;
    }
    if (len <= _completeLineOffset && tailWidget != null) return;
    final fresh = rope.sliceRange(base + _completeOffset, end);
    final (localStart, totalLines, appended) = _appendCompletedChunks(
      fresh,
      0,
      fresh.length,
      completedChunks.length * kCodeChunkLines,
      style,
      trackTexts: false,
    );
    if (appended) completedVersion++;
    _completeOffset += localStart;
    _completeLineOffset = len;
    final tail = localStart < fresh.length
        ? (localStart == 0 ? fresh : fresh.substring(localStart))
        : '';
    _updateTail(tail, totalLines, style);
  }

  TextSpan _joinLineSpans(List<InlineSpan> lineSpans, BistreThemeData theme) {
    if (lineSpans.length == 1) return lineSpans.first as TextSpan;
    final nl = TextSpan(text: '\n', style: resolveCodeBaseStyle(theme));
    final children = <InlineSpan>[];
    for (var i = 0; i < lineSpans.length; i++) {
      if (i > 0) children.add(nl);
      children.add(lineSpans[i]);
    }
    return TextSpan(style: resolveCodeBaseStyle(theme), children: children);
  }

  TextSpan _highlightLineBatch(String text, _ChunkStyle style) {
    final (theme, _, language, _) = style;
    return text.isEmpty
        ? TextSpan(text: '', style: resolveCodeBaseStyle(theme))
        : highlightCodeSpans(
            text,
            theme,
            language: language,
            cacheResult: false,
          );
  }

  void _compactPendingToCompleted(_ChunkStyle style) {
    final (theme, wrap, _, _) = style;
    completedChunks.add(
      CodeChunkRichText(
        span: _joinLineSpans(_pendingLineSpans, theme),
        softWrap: wrap,
      ),
    );
    _pendingLineSpans.clear();
    pendingLines.clear();
    _pendingLineCount = 0;
  }

  void _clearActiveLine() {
    if (activeLineWidget != null || _activeLineText.isNotEmpty) {
      _activeLineText = '';
      activeLineWidget = null;
      activeLineVersion++;
    }
  }

  void _updateActiveLine(String activeLine, _ChunkStyle style) {
    if (activeLine.isEmpty) {
      _clearActiveLine();
      return;
    }
    if (activeLine != _activeLineText || activeLineWidget == null) {
      final (theme, wrap, _, _) = style;
      _activeLineText = activeLine;
      activeLineWidget = CodeChunkRichText(
        span: TextSpan(text: activeLine, style: resolveCodeBaseStyle(theme)),
        softWrap: wrap,
      );
      activeLineVersion++;
    }
  }

  (int, bool, bool) _consumeNewlines(
    String fresh,
    _ChunkStyle style, {
    required bool freezePendingWidgets,
  }) {
    final (_, wrap, _, _) = style;
    var batchStart = 0;
    var lastNlEnd = 0;
    var batchLines = 0;
    var completedChanged = false;
    var pendingChanged = false;
    for (var i = 0; i < fresh.length; i++) {
      if (fresh.codeUnitAt(i) != 0x0A) continue;
      batchLines++;
      lastNlEnd = i + 1;
      if (_pendingLineCount + batchLines == kCodeChunkLines) {
        _pendingLineSpans.add(
          _highlightLineBatch(fresh.substring(batchStart, i), style),
        );
        _compactPendingToCompleted(style);
        _completeOffset = _completeLineOffset + lastNlEnd;
        completedChanged = true;
        pendingChanged = true;
        batchStart = lastNlEnd;
        batchLines = 0;
      }
    }
    if (batchLines > 0) {
      final span = _highlightLineBatch(
        fresh.substring(batchStart, lastNlEnd - 1),
        style,
      );
      _pendingLineSpans.add(span);
      _pendingLineCount += batchLines;
      if (freezePendingWidgets) {
        pendingLines.add(CodeChunkRichText(span: span, softWrap: wrap));
      }
      pendingChanged = true;
    }
    _completeLineOffset += lastNlEnd;
    return (lastNlEnd, completedChanged, pendingChanged);
  }

  void _syncOpenSlice(String fresh, _ChunkStyle style) {
    final (lineStart, completedChanged, pendingChanged) = _consumeNewlines(
      fresh,
      style,
      freezePendingWidgets: true,
    );
    if (completedChanged) completedVersion++;
    if (pendingChanged || tailWidget != null) {
      _tailText = '';
      tailWidget = null;
      tailVersion++;
    }
    _tailWasOpen = true;
    final activeLine = lineStart < fresh.length
        ? (lineStart == 0 ? fresh : fresh.substring(lineStart))
        : '';
    _updateActiveLine(activeLine, style);
    final totalLines =
        completedChunks.length * kCodeChunkLines +
        _pendingLineCount +
        countCodeTailLines(activeLine);
    lineCount = totalLines > 0 ? totalLines : 1;
  }

  void _closeFromOpenSlice(String fresh, _ChunkStyle style) {
    final (theme, wrap, language, _) = style;
    final (lineStart, completedChanged, _) = _consumeNewlines(
      fresh,
      style,
      freezePendingWidgets: false,
    );
    if (completedChanged) completedVersion++;
    final rem = lineStart < fresh.length ? fresh.substring(lineStart) : '';
    var remLines = _pendingLineCount;
    if (_pendingLineSpans.isNotEmpty || rem.isNotEmpty) {
      if (rem.isNotEmpty) {
        _pendingLineSpans.add(
          highlightCodeSpans(
            rem,
            theme,
            language: language,
            cacheResult: false,
          ),
        );
        remLines += countCodeTailLines(rem);
      }
      tailWidget = CodeChunkRichText(
        span: _joinLineSpans(_pendingLineSpans, theme),
        softWrap: wrap,
      );
      _pendingLineSpans.clear();
      pendingLines.clear();
      _pendingLineCount = 0;
      _tailText = '';
      tailVersion++;
    } else if (tailWidget != null || pendingLines.isNotEmpty) {
      tailWidget = null;
      pendingLines.clear();
      _pendingLineSpans.clear();
      _pendingLineCount = 0;
      _tailText = '';
      tailVersion++;
    }
    _tailWasOpen = false;
    _completeLineOffset += rem.length;
    _clearActiveLine();
    final totalLines = completedChunks.length * kCodeChunkLines + remLines;
    lineCount = totalLines > 0 ? totalLines : 1;
  }

  void _updateTail(String tail, int completedLines, _ChunkStyle style) {
    final (theme, wrap, language, isOpen) = style;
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

  Widget _buildChunk(String text, _ChunkStyle style) {
    final (theme, wrap, language, isOpen) = style;
    final painted = text.endsWith('\n')
        ? text.substring(0, text.length - 1)
        : text;
    final reused = _openTailCache.takeChunkSpan(
      painted,
      theme,
      language: language,
    );
    return CodeChunkRichText(
      span:
          reused ??
          highlightCodeSpans(
            painted,
            theme,
            language: language,
            cacheResult: !isOpen,
          ),
      softWrap: wrap,
    );
  }
}
