import 'package:flutter/scheduler.dart';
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

/// Throttles code-card header line-count label formatting to ~8 Hz while streaming.
final class CodeLangLabelCache {
  int _lines = -1;
  String _lang = '';
  bool _isRtl = false;
  bool _isRtlLocale = false;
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
    final isRtlLocale = l10n.textDirection == TextDirection.rtl;
    final isolateLang = isRtl || isRtlLocale;
    final staleMeta =
        _lang != language ||
        _isRtl != isRtl ||
        _isRtlLocale != isRtlLocale ||
        _catalog != l10n.currentCatalog ||
        _label.isEmpty;
    final due =
        !isOpen ||
        _lastStamp == null ||
        now < _lastStamp! ||
        now - _lastStamp! >= const Duration(milliseconds: 120);
    if (!staleMeta && (_lines == lineCount || !due)) return _label;
    _lines = lineCount;
    _lang = language;
    _isRtl = isRtl;
    _isRtlLocale = isRtlLocale;
    _catalog = l10n.currentCatalog;
    _lastStamp = now;
    final langToken = language.isEmpty
        ? l10n.t(L10nKey.modeCode)
        : (isolateLang ? l10n.isolateLtr(language) : language);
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

/// Maintains completed immutable code chunks and the live tail widget for `FencedCodeCard`.
final class CodeChunkController {
  final List<String> _completedTexts = [];
  final List<Widget> completedChunks = [];
  final OpenTailHighlightCache _openTailCache = OpenTailHighlightCache();

  Object? _chunkStyleKey;
  LiveTextRope? _lastRope;
  int _lastRopeBase = -1, _completeOffset = 0, lineCount = 1;
  int completedVersion = 0, resetVersion = 0, tailVersion = 0;
  String _tailText = '';
  bool _tailWasOpen = false;
  Widget? tailWidget;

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
    _lastRope = null;
    _lastRopeBase = -1;
    _completeOffset = 0;
    _tailText = '';
    _tailWasOpen = false;
    _openTailCache.reset();
    tailWidget = null;
    completedVersion++;
    resetVersion++;
    tailVersion++;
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
    final prefixOk =
        rope.sameSource(_lastRope) &&
        _lastRopeBase == base &&
        len >= _completeOffset;
    if (completedChunks.isNotEmpty && !prefixOk) reset();
    _lastRope = rope;
    _lastRopeBase = base;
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
    final tail = localStart < fresh.length
        ? (localStart == 0 ? fresh : fresh.substring(localStart))
        : '';
    _updateTail(tail, totalLines, style);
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
