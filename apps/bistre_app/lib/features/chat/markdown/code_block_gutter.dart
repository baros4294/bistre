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

/// A single laid-out line-number gutter band aligned to a [CodeLineBand].
final class GutterBand {
  GutterBand({required this.startLine, required this.lineCount});

  int startLine;
  int lineCount;
  TextPainter? painter;
  double width = 0.0;
  double height = 0.0;
  bool dirty = true;

  void layout(TextStyle style, TextScaler scaler, double minWidth) {
    final p = painter ??= TextPainter(
      textAlign: TextAlign.end,
      textDirection: TextDirection.ltr,
    );
    _layoutNumberText(p, startLine, lineCount, style, scaler, minWidth);
    width = p.width;
    height = p.height;
    dirty = false;
  }

  void dispose() {
    painter?.dispose();
    painter = null;
    dirty = true;
  }
}

/// Incremental line-number gutter layout aligned to [CodeLineBand] chunks.
final class CodeGutterLayout {
  final List<GutterBand> bands = <GutterBand>[];
  TextPainter? activePainter;
  TextPainter? _digitMeasurePainter;

  int _digits = -1;
  BistreThemeData? _theme;
  TextScaler? _textScaler;
  double _minWidth = 0.0;
  int _activeStart = -1;
  int _activeLines = 0;
  double activeHeight = 0.0;
  double _activeWidth = 0.0;
  double width = 0.0;
  int layoutCount = 0;

  bool get hasActive => _activeLines > 0;

  double _measureMinWidth(int digits, TextStyle style, TextScaler scaler) {
    final baseMinW = digits <= 2 ? 22.0 : (digits * 9.0 + 4.0);
    final probe = _digitMeasurePainter ??= TextPainter(
      textDirection: TextDirection.ltr,
    );
    probe
      ..text = TextSpan(text: '0' * digits, style: style)
      ..textScaler = scaler
      ..layout();
    return math.max(baseMinW, probe.width);
  }

  void layout({
    required CodeSurfaceEnv env,
    required Color gutterInk,
    required List<CodeLineBand> codeBands,
    required int totalLineCount,
    required bool visible,
    required bool forceRelayout,
  }) {
    if (!visible) {
      width = 0.0;
      return;
    }
    final digits = totalLineCount.toString().length;
    final globalDirty =
        forceRelayout ||
        _digits != digits ||
        _theme != env.theme ||
        _textScaler != env.textScaler;
    final style = BistreTypography.codeBlock(
      gutterInk,
      config: env.theme.typography,
    ).copyWith(fontFeatures: const <FontFeature>[FontFeature.tabularFigures()]);
    if (globalDirty || _minWidth <= 0.0) {
      _minWidth = _measureMinWidth(digits, style, env.textScaler);
      _digits = digits;
      _theme = env.theme;
      _textScaler = env.textScaler;
    }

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
          ..dirty = true;
      }
      if (globalDirty || gb.dirty || gb.painter == null) {
        gb.layout(style, env.textScaler, _minWidth);
        layoutCount++;
      }
      if (gb.width > maxW) maxW = gb.width;
    }

    final activeW = _layoutActive(
      codeBands: codeBands,
      totalLineCount: totalLineCount,
      style: style,
      scaler: env.textScaler,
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
      layoutCount++;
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
