import 'dart:math' as math;

import 'package:flutter/rendering.dart';

import '../../../design/theme/bistre_theme.dart';
import 'code_block_bands.dart' show CodeLineBand;
import 'code_block_controller.dart';
import 'streaming_code_block_paint.dart' show StreamingCodeMetrics;

void _layoutNumberText(
  TextPainter painter,
  int startLine,
  int lineCount,
  TextStyle style,
  TextScaler scaler,
  double minWidth,
) {
  final buf = StringBuffer();
  for (var i = 0; i < lineCount; i++) {
    if (i > 0) buf.write('\n');
    buf.write(startLine + i);
  }
  painter
    ..text = TextSpan(text: buf.toString(), style: style)
    ..textScaler = scaler
    ..layout(minWidth: minWidth);
}

TextPainter _createWrappedLinePainter(
  int lineNumber,
  TextStyle style,
  TextScaler scaler,
  double minWidth,
) => TextPainter(textAlign: TextAlign.end, textDirection: TextDirection.ltr)
  ..text = TextSpan(text: '$lineNumber', style: style)
  ..textScaler = scaler
  ..layout(minWidth: minWidth);

/// A single laid-out line-number gutter band aligned to a [CodeLineBand].
/// Supports both unwrapped multi-line `TextPainter` bands and wrapped logical
/// line-number bands aligned via `CodeLineBand.painter.getOffsetForCaret`.
final class GutterBand {
  GutterBand({required this.startLine, required this.lineCount});

  int startLine;
  int lineCount;
  TextPainter? painter;
  List<double>? wrappedLineDys;
  List<TextPainter?>? _wrappedPainters;
  double width = 0.0;
  double height = 0.0;
  bool dirty = true;
  bool wrapped = false;

  void layoutUnwrapped(TextStyle style, TextScaler scaler, double minWidth) {
    disposeWrappedPainters();
    wrappedLineDys = null;
    final p = painter ??= TextPainter(
      textAlign: TextAlign.end,
      textDirection: TextDirection.ltr,
    );
    _layoutNumberText(p, startLine, lineCount, style, scaler, minWidth);
    width = p.width;
    height = p.height;
    wrapped = false;
    dirty = false;
  }

  void layoutWrapped(
    CodeLineBand codeBand,
    double minWidth, {
    required bool resetPainters,
  }) {
    painter?.dispose();
    painter = null;
    if (resetPainters) disposeWrappedPainters();
    final dys = List<double>.filled(lineCount, 0.0);
    final cp = codeBand.painter;
    if (cp != null && lineCount > 0) {
      final text = codeBand.text;
      var offset = 0;
      for (var i = 0; i < lineCount; i++) {
        dys[i] = cp
            .getOffsetForCaret(TextPosition(offset: offset), Rect.zero)
            .dy;
        if (i + 1 < lineCount) {
          final nl = text.indexOf('\n', offset);
          if (nl < 0) break;
          offset = nl + 1;
        }
      }
    }
    wrappedLineDys = dys;
    width = minWidth;
    height = codeBand.height;
    wrapped = true;
    dirty = false;
  }

  void paintWrapped(
    Canvas canvas, {
    required double x,
    required double bandY,
    required double clipTop,
    required double clipBottom,
    required TextStyle style,
    required TextScaler scaler,
    required double minWidth,
  }) {
    final dys = wrappedLineDys;
    if (dys == null || dys.isEmpty) return;
    var painters = _wrappedPainters;
    if (painters == null || painters.length != lineCount) {
      disposeWrappedPainters();
      painters = _wrappedPainters = List<TextPainter?>.filled(lineCount, null);
    }
    for (var i = 0; i < dys.length; i++) {
      final lineY = bandY + dys[i];
      if (lineY > clipBottom) break;
      final nextY = i + 1 < dys.length ? bandY + dys[i + 1] : bandY + height;
      if (nextY < clipTop) continue;
      final p = painters[i] ??= _createWrappedLinePainter(
        startLine + i,
        style,
        scaler,
        minWidth,
      );
      p.paint(canvas, Offset(x, lineY));
    }
  }

  void disposeWrappedPainters() {
    final painters = _wrappedPainters;
    if (painters != null) {
      for (final p in painters) {
        p?.dispose();
      }
      _wrappedPainters = null;
    }
  }

  void dispose() {
    painter?.dispose();
    painter = null;
    disposeWrappedPainters();
    wrappedLineDys = null;
    wrapped = false;
    dirty = true;
  }
}

/// Incremental line-number gutter layout aligned to [CodeLineBand] chunks across
/// both unwrapped (desktop) and wrapped (mobile/desktop) modes.
final class CodeGutterLayout {
  final List<GutterBand> bands = <GutterBand>[];
  TextPainter? activePainter;
  TextPainter? _digitMeasurePainter;

  int _digits = -1;
  BistreThemeData? _theme;
  Color? _gutterInk;
  TextScaler _textScaler = TextScaler.noScaling;
  TextStyle? _style;
  double _minWidth = 0.0;
  bool _pendingGlobalDirty = true;
  int _activeStart = -1;
  int _activeLines = 0;
  double activeHeight = 0.0;
  double _activeWidth = 0.0;
  double width = 0.0;

  bool get hasActive => _activeLines > 0;
  double get minWidth => _minWidth;
  TextScaler get textScaler => _textScaler;
  TextStyle get style =>
      _style ??
      BistreTypography.codeBlock(const Color(0xFF000000)).copyWith(
        fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
      );

  double _measureMinWidth(
    int digits,
    int totalLineCount,
    TextStyle style,
    TextScaler scaler,
  ) {
    final probe = _digitMeasurePainter ??= TextPainter(
      textDirection: TextDirection.ltr,
    );
    probe
      ..text = TextSpan(text: '0' * digits, style: style)
      ..textScaler = scaler
      ..layout();
    var minW = probe.width;
    final maxLabel = '$totalLineCount';
    if (maxLabel != '0' * digits) {
      probe
        ..text = TextSpan(text: maxLabel, style: style)
        ..textScaler = scaler
        ..layout();
      if (probe.width > minW) minW = probe.width;
    }
    return minW.ceilToDouble();
  }

  /// Phase 1: Computes compact gutter column width solely from line-count digits
  /// so [CodeBandStore] can lay out code against the remaining viewport width.
  void prepareWidth({
    required CodeSurfaceEnv env,
    required Color gutterInk,
    required int totalLineCount,
    required bool visible,
    required bool forceRelayout,
  }) {
    if (!visible) {
      width = 0.0;
      _pendingGlobalDirty = false;
      return;
    }
    final digits = math.max(1, totalLineCount.toString().length);
    final globalDirty =
        forceRelayout ||
        _digits != digits ||
        _theme != env.theme ||
        _gutterInk != gutterInk ||
        _textScaler != env.textScaler ||
        _style == null;
    if (globalDirty || _minWidth <= 0.0) {
      final nextStyle =
          BistreTypography.codeBlock(
            gutterInk,
            config: env.theme.typography,
          ).copyWith(
            fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
          );
      _style = nextStyle;
      _minWidth = _measureMinWidth(
        digits,
        totalLineCount,
        nextStyle,
        env.textScaler,
      );
      _digits = digits;
      _theme = env.theme;
      _gutterInk = gutterInk;
      _textScaler = env.textScaler;
    }
    _pendingGlobalDirty = globalDirty;
    width =
        StreamingCodeMetrics.gutterPadL +
        _minWidth +
        StreamingCodeMetrics.gutterPadR;
  }

  /// Phase 2: Synchronizes gutter bands against already laid-out [codeBands].
  void layoutBands({
    required List<CodeLineBand> codeBands,
    required int totalLineCount,
    required bool visible,
    required bool wrap,
    required bool wrappedGeometryChanged,
  }) {
    if (!visible) {
      width = 0.0;
      return;
    }
    final globalDirty = _pendingGlobalDirty;
    _pendingGlobalDirty = false;
    final st = style;

    while (bands.length > codeBands.length) {
      bands.removeLast().dispose();
    }
    var maxW = _minWidth;
    for (var i = 0; i < codeBands.length; i++) {
      final cb = codeBands[i];
      final gb = i < bands.length
          ? bands[i]
          : (GutterBand(startLine: cb.startLine, lineCount: cb.lineCount)
              ..dirty = true);
      if (i == bands.length) bands.add(gb);
      if (gb.startLine != cb.startLine || gb.lineCount != cb.lineCount) {
        gb
          ..startLine = cb.startLine
          ..lineCount = cb.lineCount
          ..disposeWrappedPainters()
          ..dirty = true;
      }
      if (wrap) {
        if (globalDirty ||
            gb.dirty ||
            !gb.wrapped ||
            wrappedGeometryChanged ||
            (gb.height - cb.height).abs() > 0.01) {
          gb.layoutWrapped(cb, _minWidth, resetPainters: globalDirty);
        }
      } else if (globalDirty || gb.dirty || gb.wrapped || gb.painter == null) {
        gb.layoutUnwrapped(st, _textScaler, _minWidth);
      }
      if (gb.width > maxW) maxW = gb.width;
    }

    final activeW = _layoutActive(
      codeBands: codeBands,
      totalLineCount: totalLineCount,
      style: st,
      scaler: _textScaler,
      globalDirty: globalDirty,
    );
    if (activeW > maxW) maxW = activeW;
    width =
        StreamingCodeMetrics.gutterPadL +
        maxW +
        StreamingCodeMetrics.gutterPadR;
  }

  double _layoutActive({
    required List<CodeLineBand> codeBands,
    required int totalLineCount,
    required TextStyle style,
    required TextScaler scaler,
    required bool globalDirty,
  }) {
    final completedLines = codeBands.isEmpty
        ? 0
        : codeBands.last.startLine + codeBands.last.lineCount - 1;
    final tailLines = math.max(0, totalLineCount - completedLines);
    if (tailLines <= 0) {
      _activeStart = -1;
      _activeLines = 0;
      activeHeight = 0.0;
      _activeWidth = 0.0;
      return 0.0;
    }
    final tailStart = completedLines + 1;
    if (globalDirty ||
        activePainter == null ||
        _activeStart != tailStart ||
        _activeLines != tailLines) {
      final p = activePainter ??= TextPainter(
        textAlign: TextAlign.end,
        textDirection: TextDirection.ltr,
      );
      _layoutNumberText(p, tailStart, tailLines, style, scaler, _minWidth);
      _activeStart = tailStart;
      _activeLines = tailLines;
      activeHeight = p.height;
      _activeWidth = p.width;
    }
    return _activeWidth;
  }

  void dispose() {
    for (final gb in bands) {
      gb.dispose();
    }
    bands.clear();
    activePainter?.dispose();
    activePainter = null;
    _digitMeasurePainter?.dispose();
    _digitMeasurePainter = null;
  }
}
