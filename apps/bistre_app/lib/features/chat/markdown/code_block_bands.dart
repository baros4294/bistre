import 'dart:math' as math;

import 'package:flutter/rendering.dart';

import '../../../design/theme/bistre_theme.dart' show BistreThemeData;
import '../feed/streaming_frame_scheduler.dart' show LiveTextRope;
import 'code_block_controller.dart';
import 'code_syntax_highlighter.dart';

enum CodeSyncEffect { none, paint, layout }

/// Maximum completed lines stored in a single [CodeLineBand] before sealing.
const int kCodeBandMaxLines = 24;

/// A single laid-out highlighted band of up to [kCodeBandMaxLines] completed
/// code lines. Remains mutable until it reaches capacity, then seals.
final class CodeLineBand {
  CodeLineBand(
    InlineSpan initialSpan,
    String initialText,
    int initialLineCount, {
    required this.startLine,
    required this.baseStyle,
  }) : _spans = <InlineSpan>[initialSpan],
       _textBuf = StringBuffer(initialText),
       _cachedText = initialText,
       _textLength = initialText.length,
       _lineCount = initialLineCount,
       _sealed = initialLineCount >= kCodeBandMaxLines;

  final int startLine;
  final TextStyle baseStyle;
  final List<InlineSpan> _spans;
  final StringBuffer _textBuf;
  String? _cachedText;
  int _textLength;
  int _lineCount;
  bool _sealed;
  bool dirty = true;
  TextPainter? painter;
  double laidOutMaxWidth = double.nan, width = 0.0, height = 0.0, y = 0.0;

  String get text => _cachedText ??= _textBuf.toString();
  int get textLength => _textLength;
  int get lineCount => _lineCount;
  bool get sealed => _sealed;

  void appendChunk(InlineSpan span, String chunk, int addedLines) {
    assert(!_sealed, 'Cannot append to a sealed CodeLineBand');
    _spans
      ..add(const TextSpan(text: '\n'))
      ..add(span);
    _textBuf
      ..write('\n')
      ..write(chunk);
    _textLength += 1 + chunk.length;
    _cachedText = null;
    _lineCount += addedLines;
    if (_lineCount >= kCodeBandMaxLines) _sealed = true;
    dirty = true;
  }

  void layout(TextStyle parentStyle, TextScaler scaler, double maxWidth) {
    final p = painter ??= TextPainter(textDirection: TextDirection.ltr);
    p
      ..text = TextSpan(
        style: parentStyle,
        children: <InlineSpan>[TextSpan(style: baseStyle, children: _spans)],
      )
      ..textScaler = scaler
      ..layout(maxWidth: maxWidth);
    laidOutMaxWidth = maxWidth;
    width = p.width;
    height = p.height;
    dirty = false;
  }

  void dispose() {
    painter?.dispose();
    painter = null;
    laidOutMaxWidth = double.nan;
    dirty = true;
  }
}

/// Manages incremental line bands and the live active tail line for
/// [RenderCodeBlockSurface]. Keeps laid-out [TextPainter]s alive across
/// fence closure (`isOpen: true -> false`).
final class CodeBandStore {
  final List<CodeLineBand> bands = <CodeLineBand>[];
  TextPainter? activePainter;

  LiveTextRope? _lastRope;
  String lastLanguage = '';
  int _lastRopeBase = -1;
  int _completeLineOffset = 0;
  int completedLineCount = 0;
  bool lastIsOpen = true;
  String activeLineText = '';
  double bandsHeight = 0.0;
  double bandsMaxWidth = 0.0;
  double activeHeight = 0.0;
  double activeWidth = 0.0;
  double laidOutContentMaxWidth = double.nan;
  bool bandsNeedRelayout = true;
  bool activeDirty = false;
  bool gutterDirty = true;
  bool _trailingNoNewline = false;
  int painterDisposeCount = 0;
  TextStyle? _cachedActiveParentStyle;
  BistreThemeData? _cachedActiveTheme;
  TextStyle? _cachedActiveMergedStyle;

  bool get hasContent => bands.isNotEmpty || activeLineText.isNotEmpty;

  int get totalLineCount {
    final total = completedLineCount + countCodeTailLines(activeLineText);
    return total > 0 ? total : 1;
  }

  int get totalSelectableChars {
    var total = 0;
    for (var i = 0; i < bands.length; i++) {
      if (i > 0) total++;
      total += bands[i].textLength;
    }
    if (activeLineText.isNotEmpty) {
      if (bands.isNotEmpty) total++;
      total += activeLineText.length;
    }
    return total;
  }

  void reset() {
    for (final band in bands) {
      if (band.painter != null) painterDisposeCount++;
      band.dispose();
    }
    bands.clear();
    _completeLineOffset = completedLineCount = 0;
    activeLineText = '';
    bandsHeight = bandsMaxWidth = activeHeight = activeWidth = 0.0;
    activeDirty = bandsNeedRelayout = gutterDirty = true;
    _trailingNoNewline = false;
  }

  void disposePainters() {
    activePainter?.dispose();
    activePainter = null;
    for (final band in bands) {
      if (band.painter != null) painterDisposeCount++;
      band.dispose();
    }
    bandsNeedRelayout = gutterDirty = true;
    activeDirty = activeLineText.isNotEmpty;
  }

  CodeSyncEffect syncFromController(
    CodeBlockController controller,
    CodeSurfaceEnv env,
    TextStyle parentStyle, {
    required bool initial,
    required bool wrap,
    required bool folded,
    required bool hasBoundedWidth,
    bool highlight = true,
  }) {
    final rope = controller.sourceRope;
    final buf = controller.sourceBuffer;
    final codeStart = rope != null || buf != null ? controller.codeStart : 0;
    final codeEnd = rope != null
        ? controller.codeEnd
        : (buf != null ? controller.codeEnd : controller.code.length);
    final len = math.max(0, codeEnd - codeStart);
    final continuous = _isContinuous(controller.language, rope, codeStart, len);
    if (!continuous && hasContent) reset();
    _lastRope = rope;
    _lastRopeBase = codeStart;
    lastLanguage = controller.language;
    final closingNow = lastIsOpen && !controller.isOpen;
    lastIsOpen = controller.isOpen;
    if (!initial &&
        continuous &&
        !closingNow &&
        !_trailingNoNewline &&
        codeStart + _completeLineOffset >= codeEnd &&
        activeLineText.isEmpty &&
        !activeDirty) {
      return CodeSyncEffect.none;
    }

    var fresh = _sliceFresh(controller, rope, buf, codeStart, codeEnd);
    var needLayout = initial || !continuous;
    if (_trailingNoNewline && fresh.isNotEmpty) {
      if (fresh.codeUnitAt(0) == 0x0A) {
        _completeLineOffset += 1;
        fresh = fresh.substring(1);
        _trailingNoNewline = false;
      } else {
        reset();
        needLayout = true;
        fresh = _sliceFresh(controller, rope, buf, codeStart, codeEnd);
      }
    }
    final lastNl = fresh.lastIndexOf('\n');
    if (lastNl >= 0) {
      _appendSlice(
        fresh.substring(0, lastNl),
        env,
        controller.language,
        highlight: highlight,
      );
      _completeLineOffset += lastNl + 1;
      gutterDirty = true;
      needLayout = true;
    }
    final activeLine = lastNl >= 0 ? fresh.substring(lastNl + 1) : fresh;
    if ((closingNow || !controller.isOpen) && activeLine.isNotEmpty) {
      _appendSlice(activeLine, env, controller.language, highlight: highlight);
      _completeLineOffset += activeLine.length;
      _trailingNoNewline = true;
      activeLineText = '';
      activeHeight = activeWidth = 0.0;
      activeDirty = false;
      gutterDirty = true;
      return CodeSyncEffect.layout;
    }
    final activeEffect = _syncActiveLine(
      activeLine,
      controller,
      env,
      parentStyle,
      canMeasure: !needLayout,
      wrap: wrap,
      folded: folded,
      hasBoundedWidth: hasBoundedWidth,
      highlight: highlight,
    );
    return (needLayout || activeEffect == CodeSyncEffect.layout)
        ? CodeSyncEffect.layout
        : activeEffect;
  }

  bool _isContinuous(
    String language,
    LiveTextRope? rope,
    int codeStart,
    int len,
  ) {
    if (lastLanguage != language || _lastRopeBase != codeStart) return false;
    if (len < _completeLineOffset) return false;
    if (rope != null) return _lastRope != null && rope.sameSource(_lastRope);
    return _lastRope == null;
  }

  String _sliceFresh(
    CodeBlockController controller,
    LiveTextRope? rope,
    String? buf,
    int codeStart,
    int codeEnd,
  ) {
    final start = codeStart + _completeLineOffset;
    if (start >= codeEnd) return '';
    if (rope != null) return rope.sliceRange(start, codeEnd);
    final src = buf ?? controller.code;
    final s = start.clamp(0, src.length);
    return src.substring(s, codeEnd.clamp(s, src.length));
  }

  void _appendSlice(
    String slice,
    CodeSurfaceEnv env,
    String language, {
    bool highlight = true,
  }) {
    final baseStyle = resolveCodeBaseStyle(env.theme);
    var offset = 0;
    while (offset <= slice.length) {
      final openTail = bands.isNotEmpty && !bands.last.sealed
          ? bands.last
          : null;
      final cap = openTail != null
          ? kCodeBandMaxLines - openTail.lineCount
          : kCodeBandMaxLines;
      final split = _splitAtLineCap(slice, offset, cap);
      final chunk = offset == 0 && split.end == slice.length
          ? slice
          : slice.substring(offset, split.end);
      final span = (chunk.isEmpty || !highlight)
          ? TextSpan(text: chunk, style: baseStyle)
          : highlightCodeSpans(
              chunk,
              env.theme,
              language: language,
              cacheResult: false,
            );
      if (openTail != null) {
        openTail.appendChunk(span, chunk, split.lines);
      } else {
        bands.add(
          CodeLineBand(
            span,
            chunk,
            split.lines,
            startLine: completedLineCount + 1,
            baseStyle: baseStyle,
          ),
        );
      }
      completedLineCount += split.lines;
      if (split.end >= slice.length && !split.hitCap) break;
      offset = split.end + 1;
    }
  }

  static ({int end, int lines, bool hitCap}) _splitAtLineCap(
    String slice,
    int start,
    int cap,
  ) {
    var nlCount = 0;
    for (var i = start; i < slice.length; i++) {
      if (slice.codeUnitAt(i) != 0x0A) continue;
      nlCount++;
      if (nlCount == cap) {
        return (end: i, lines: cap, hitCap: true);
      }
    }
    return (end: slice.length, lines: nlCount + 1, hitCap: false);
  }

  CodeSyncEffect _syncActiveLine(
    String activeLine,
    CodeBlockController controller,
    CodeSurfaceEnv env,
    TextStyle parentStyle, {
    required bool canMeasure,
    required bool wrap,
    required bool folded,
    required bool hasBoundedWidth,
    bool highlight = true,
  }) {
    if (activeLine == activeLineText && !activeDirty) {
      return CodeSyncEffect.none;
    }
    activeLineText = activeLine;
    activeDirty = true;
    if (activeLine.isEmpty) {
      final hadSize = activeHeight > 0.0 || activeWidth > 0.0;
      activeHeight = activeWidth = 0.0;
      activeDirty = false;
      return hadSize ? CodeSyncEffect.layout : CodeSyncEffect.none;
    }
    if (!canMeasure || laidOutContentMaxWidth.isNaN || folded) {
      return folded ? CodeSyncEffect.none : CodeSyncEffect.layout;
    }
    final prevH = activeHeight, prevW = activeWidth;
    layoutActivePainter(
      controller,
      env,
      parentStyle,
      laidOutContentMaxWidth,
      wrap: wrap,
      highlight: highlight,
    );
    final heightChanged = (activeHeight - prevH).abs() > 0.01;
    final widthChanged =
        !hasBoundedWidth &&
        (activeWidth > bandsMaxWidth || prevW > bandsMaxWidth) &&
        (activeWidth - prevW).abs() > 0.01;
    return (heightChanged || widthChanged)
        ? CodeSyncEffect.layout
        : CodeSyncEffect.paint;
  }

  void layoutBands({
    required CodeBlockController controller,
    required CodeSurfaceEnv env,
    required TextStyle parentStyle,
    required double viewportCodeW,
    required double baseY,
    required bool wrap,
    bool highlight = true,
  }) {
    final widthChanged =
        wrap &&
        (laidOutContentMaxWidth.isNaN ||
            (laidOutContentMaxWidth - viewportCodeW).abs() > 0.01);
    final bandMaxW = wrap ? viewportCodeW : double.infinity;

    var totalH = 0.0, maxW = 0.0;
    for (final band in bands) {
      if (band.painter == null ||
          band.dirty ||
          bandsNeedRelayout ||
          widthChanged ||
          band.laidOutMaxWidth != bandMaxW) {
        band.layout(parentStyle, env.textScaler, bandMaxW);
      }
      band.y = baseY + totalH;
      totalH += band.height;
      if (band.width > maxW) maxW = band.width;
    }
    bandsHeight = totalH;
    bandsMaxWidth = maxW;
    bandsNeedRelayout = false;
    laidOutContentMaxWidth = viewportCodeW;

    if (activeDirty || widthChanged || activePainter == null) {
      layoutActivePainter(
        controller,
        env,
        parentStyle,
        viewportCodeW,
        wrap: wrap,
        highlight: highlight,
      );
    }
  }

  TextStyle _resolveActiveMergedStyle(
    TextStyle parentStyle,
    BistreThemeData theme,
  ) {
    final cached = _cachedActiveMergedStyle;
    if (cached != null &&
        identical(_cachedActiveTheme, theme) &&
        _cachedActiveParentStyle == parentStyle) {
      return cached;
    }
    _cachedActiveParentStyle = parentStyle;
    _cachedActiveTheme = theme;
    return _cachedActiveMergedStyle = parentStyle.merge(
      resolveCodeBaseStyle(theme),
    );
  }

  void layoutActivePainter(
    CodeBlockController controller,
    CodeSurfaceEnv env,
    TextStyle parentStyle,
    double contentMaxWidth, {
    required bool wrap,
    bool highlight = true,
  }) {
    if (activeLineText.isEmpty) {
      activeHeight = activeWidth = 0.0;
      activeDirty = false;
      return;
    }
    final p = activePainter ??= TextPainter(textDirection: TextDirection.ltr);
    if (controller.isOpen || !highlight) {
      p.text = TextSpan(
        text: activeLineText,
        style: _resolveActiveMergedStyle(parentStyle, env.theme),
      );
    } else {
      final span = highlightCodeSpans(
        activeLineText,
        env.theme,
        language: controller.language,
        cacheResult: false,
      );
      p.text = TextSpan(style: parentStyle, children: <InlineSpan>[span]);
    }
    p
      ..textScaler = env.textScaler
      ..layout(maxWidth: wrap ? contentMaxWidth : double.infinity);
    activeHeight = p.height;
    activeWidth = p.width;
    activeDirty = false;
  }
}
