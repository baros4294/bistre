import 'dart:async' show unawaited;
import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:vector_graphics/vector_graphics.dart' show PictureInfo;

import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/engraved_icon.dart';
import '../../../design/primitives/ink_text_style.dart';
import '../../../design/theme/bistre_decorations.dart' show iconScaleOf;
import '../../../design/theme/bistre_theme.dart';
import '../feed/streaming_frame_scheduler.dart' show LiveTextRope;
import 'code_syntax_highlighter.dart';
import 'streaming_block_stack.dart' show StreamingCodeSpanCache;
import 'streaming_code_block_paint.dart';

export 'streaming_block_stack.dart' show StreamingCodeSpanCache;

typedef _StreamingCodeEnv = ({
  BistreThemeData theme,
  TextDirection textDirection,
  TextScaler textScaler,
  double iconScale,
  double dpr,
  bool boldText,
  TextStyle defaultStyle,
});

/// Single `LeafRenderObjectWidget` live surface for an open streaming code fence.
class StreamingCodeBlockView extends LeafRenderObjectWidget {
  const StreamingCodeBlockView({
    super.key,
    required this.language,
    required this.icon,
    required this.headerLabel,
    required this.sourceRope,
    required this.sourceText,
    required this.codeStart,
    required this.codeEnd,
    required this.wrap,
    required this.folded,
    required this.onPromote,
    this.spanCache,
  });

  final String language, headerLabel, sourceText;
  final BistreUiIcon icon;
  final LiveTextRope? sourceRope;
  final int codeStart, codeEnd;
  final bool wrap, folded;
  final VoidCallback onPromote;
  final StreamingCodeSpanCache? spanCache;

  static _StreamingCodeEnv _envOf(BuildContext context) => (
    theme: BistreTheme.of(context),
    textDirection: Directionality.of(context),
    textScaler: MediaQuery.textScalerOf(context),
    iconScale: iconScaleOf(context),
    dpr: MediaQuery.devicePixelRatioOf(context),
    boldText: MediaQuery.maybeBoldTextOf(context) ?? false,
    defaultStyle: DefaultTextStyle.of(context).style,
  );

  @override
  RenderStreamingCodeBlock createRenderObject(BuildContext context) =>
      RenderStreamingCodeBlock(view: this, env: _envOf(context));

  @override
  void updateRenderObject(
    BuildContext context,
    RenderStreamingCodeBlock renderObject,
  ) => renderObject.updateFrom(this, _envOf(context));
}

final class _CodeLineBand {
  _CodeLineBand(this.span, this.lineCount);

  final TextSpan span;
  final int lineCount;
  TextPainter? painter;
  double laidOutMaxWidth = double.nan, width = 0.0, height = 0.0;

  void layout(TextStyle parentStyle, TextScaler scaler, double maxWidth) {
    final p = painter ??= TextPainter(textDirection: TextDirection.ltr);
    p
      ..text = TextSpan(style: parentStyle, children: <InlineSpan>[span])
      ..textScaler = scaler
      ..layout(maxWidth: maxWidth);
    laidOutMaxWidth = maxWidth;
    width = p.width;
    height = p.height;
  }

  void dispose() {
    painter?.dispose();
    painter = null;
    laidOutMaxWidth = double.nan;
  }
}

enum _SyncEffect { none, paint, layout }

/// Canvas-painted `RenderBox` backing [StreamingCodeBlockView].
class RenderStreamingCodeBlock extends RenderBox {
  RenderStreamingCodeBlock({
    required StreamingCodeBlockView view,
    required _StreamingCodeEnv env,
  }) : _view = view,
       _env = env {
    _syncIconPicture();
    _syncContent(initial: true);
  }

  StreamingCodeBlockView _view;
  _StreamingCodeEnv _env;
  final List<_CodeLineBand> _bands = <_CodeLineBand>[];
  final Paint _fillPaint = Paint();
  TextPainter? _labelPainter;
  TextPainter? _activePainter;
  PictureInfo? _iconPicture;
  String _iconRequestedPath = '';

  LiveTextRope? _lastRope;
  int _lastRopeBase = -1, _completeLineOffset = 0;
  String _activeLineText = '';
  double _headerHeight = 38.0, _bandsHeight = 0.0, _bandsMaxWidth = 0.0;
  double _activeHeight = 0.0, _activeWidth = 0.0;
  double _laidOutContentMaxWidth = double.nan;
  bool _hasBoundedWidth = true, _labelDirty = true;
  bool _bandsNeedRelayout = true, _activeDirty = false, _disposed = false;

  @visibleForTesting
  int debugBandCount() => _bands.length;

  @visibleForTesting
  String debugActiveLineText() => _activeLineText;

  @visibleForTesting
  int debugPerformLayoutCount = 0;

  void updateFrom(StreamingCodeBlockView view, _StreamingCodeEnv env) {
    final oldV = _view, oldE = _env;
    final styleReset =
        oldE.theme != env.theme ||
        oldV.language != view.language ||
        oldE.boldText != env.boldText ||
        oldE.defaultStyle != env.defaultStyle;
    final layoutChanged =
        styleReset ||
        oldV.wrap != view.wrap ||
        oldV.folded != view.folded ||
        oldE.textScaler != env.textScaler ||
        oldE.iconScale != env.iconScale;
    final labelChanged =
        oldV.headerLabel != view.headerLabel ||
        oldE.theme != env.theme ||
        oldE.textScaler != env.textScaler ||
        oldE.boldText != env.boldText ||
        oldE.textDirection != env.textDirection;
    final paintOnlyChanged =
        oldV.icon != view.icon ||
        oldE.dpr != env.dpr ||
        oldE.textDirection != env.textDirection;

    _view = view;
    _env = env;
    if (labelChanged) _labelDirty = true;
    _syncIconPicture();
    if (styleReset) {
      _resetBands();
    } else if (layoutChanged) {
      _bandsNeedRelayout = true;
    }

    final effect = _syncContent(initial: false);
    if (layoutChanged || effect == _SyncEffect.layout) {
      markNeedsLayout();
    } else if (paintOnlyChanged ||
        labelChanged ||
        effect == _SyncEffect.paint) {
      markNeedsPaint();
    }
  }

  void _syncIconPicture() {
    final path = _view.icon.assetPath;
    final cached = EngravedIcon.cachedPicture(path);
    if (cached != null) {
      _iconPicture = cached;
      _iconRequestedPath = path;
      return;
    }
    if (_iconRequestedPath == path) return;
    _iconPicture = null;
    _iconRequestedPath = path;
    unawaited(
      EngravedIcon.loadPicture(path).then((loaded) {
        if (_disposed || !attached || _view.icon.assetPath != path) return;
        if (loaded != null) {
          _iconPicture = loaded;
          markNeedsPaint();
        }
      }),
    );
  }

  TextStyle get _parentCodeStyle => _env.boldText
      ? _env.defaultStyle.merge(const TextStyle(fontWeight: FontWeight.bold))
      : _env.defaultStyle;

  void _resetBands() {
    for (final band in _bands) {
      band.dispose();
    }
    _bands.clear();
    _completeLineOffset = 0;
    _activeLineText = '';
    _bandsHeight = _bandsMaxWidth = _activeHeight = _activeWidth = 0.0;
    _activeDirty = _bandsNeedRelayout = true;
    _view.spanCache?.reset();
  }

  _SyncEffect _syncContent({required bool initial}) {
    final rope = _view.sourceRope;
    final codeStart = _view.codeStart, codeEnd = _view.codeEnd;
    final len = math.max(0, codeEnd - codeStart);
    final continuous = rope != null
        ? (_lastRope != null &&
              rope.sameSource(_lastRope) &&
              _lastRopeBase == codeStart &&
              len >= _completeLineOffset)
        : (_lastRope == null &&
              _lastRopeBase == codeStart &&
              len >= _completeLineOffset);
    if (!continuous && (_bands.isNotEmpty || _activeLineText.isNotEmpty)) {
      _resetBands();
    }
    _lastRope = rope;
    _lastRopeBase = codeStart;

    final fresh = _sliceFresh(rope, codeStart, codeEnd);
    final lastNl = fresh.lastIndexOf('\n');
    var needLayout = initial || !continuous;
    if (lastNl >= 0) {
      _appendCompletedSlice(fresh.substring(0, lastNl), rope, codeStart);
      _completeLineOffset += lastNl + 1;
      needLayout = true;
    }
    final activeLine = lastNl >= 0 ? fresh.substring(lastNl + 1) : fresh;
    final activeEffect = _syncActiveLine(activeLine, canMeasure: !needLayout);
    return (needLayout || activeEffect == _SyncEffect.layout)
        ? _SyncEffect.layout
        : activeEffect;
  }

  String _sliceFresh(LiveTextRope? rope, int codeStart, int codeEnd) {
    final start = codeStart + _completeLineOffset;
    if (start >= codeEnd) return '';
    if (rope != null) return rope.sliceRange(start, codeEnd);
    final src = _view.sourceText;
    final s = start.clamp(0, src.length);
    return src.substring(s, codeEnd.clamp(s, src.length));
  }

  void _appendCompletedSlice(String slice, LiveTextRope? rope, int codeStart) {
    final span = slice.isEmpty
        ? TextSpan(text: '', style: resolveCodeBaseStyle(_env.theme))
        : highlightCodeSpans(
            slice,
            _env.theme,
            language: _view.language,
            cacheResult: false,
          );
    var lines = 1;
    for (var i = 0; i < slice.length; i++) {
      if (slice.codeUnitAt(i) == 0x0A) lines++;
    }
    _bands.add(_CodeLineBand(span, lines));
    final cache = _view.spanCache;
    if (cache != null && rope != null) {
      if (cache.bands.isEmpty) {
        cache
          ..rope = rope
          ..codeStart = codeStart
          ..theme = _env.theme
          ..language = _view.language;
      }
      cache.bands.add((span: span, lineCount: lines));
      cache.completeLineOffset = _completeLineOffset + slice.length + 1;
    }
  }

  _SyncEffect _syncActiveLine(String activeLine, {required bool canMeasure}) {
    if (activeLine == _activeLineText && !_activeDirty) return _SyncEffect.none;
    _activeLineText = activeLine;
    _activeDirty = true;
    if (activeLine.isEmpty) {
      final hadSize = _activeHeight > 0.0 || _activeWidth > 0.0;
      _activeHeight = _activeWidth = 0.0;
      _activeDirty = false;
      return hadSize ? _SyncEffect.layout : _SyncEffect.none;
    }
    if (!canMeasure || _laidOutContentMaxWidth.isNaN || _view.folded) {
      return _view.folded ? _SyncEffect.none : _SyncEffect.layout;
    }
    final prevH = _activeHeight, prevW = _activeWidth;
    _layoutActivePainter(_laidOutContentMaxWidth);
    final heightChanged = (_activeHeight - prevH).abs() > 0.01;
    final widthChanged =
        !_hasBoundedWidth &&
        (_activeWidth > _bandsMaxWidth || prevW > _bandsMaxWidth) &&
        (_activeWidth - prevW).abs() > 0.01;
    return (heightChanged || widthChanged)
        ? _SyncEffect.layout
        : _SyncEffect.paint;
  }

  void _layoutActivePainter(double contentMaxWidth) {
    if (_activeLineText.isEmpty) {
      _activeHeight = _activeWidth = 0.0;
      _activeDirty = false;
      return;
    }
    final p = _activePainter ??= TextPainter(textDirection: TextDirection.ltr);
    p
      ..text = TextSpan(
        style: _parentCodeStyle,
        children: <InlineSpan>[
          TextSpan(
            text: _activeLineText,
            style: resolveCodeBaseStyle(_env.theme),
          ),
        ],
      )
      ..textScaler = _env.textScaler
      ..layout(maxWidth: _view.wrap ? contentMaxWidth : double.infinity);
    _activeHeight = p.height;
    _activeWidth = p.width;
    _activeDirty = false;
  }

  void _layoutLabel(double maxLabelWidth) {
    final p = _labelPainter ??= TextPainter(
      textDirection: _env.textDirection,
      maxLines: 1,
      ellipsis: '\u2026',
    );
    p
      ..textDirection = _env.textDirection
      ..text = TextSpan(
        text: _view.headerLabel,
        style: resolveInkTextStyle(
          InkTextRole.sectionEyebrow,
          _env.theme,
          color: _env.theme.reducedEffects
              ? _env.theme.inkPrimary
              : _env.theme.inkSecondary,
          boldText: _env.boldText,
          tabularFigures: true,
          isRtl: _env.textDirection == TextDirection.rtl,
        ),
      )
      ..textScaler = _env.textScaler
      ..layout(maxWidth: math.max(0.0, maxLabelWidth));
    _labelDirty = false;
    final iconSize = StreamingCodeMetrics.iconBase * _env.iconScale;
    final actionDim = StreamingCodeMetrics.actionBase * _env.iconScale;
    _headerHeight =
        StreamingCodeMetrics.padV * 2.0 +
        math.max(actionDim, math.max(iconSize, p.height));
  }

  @override
  void performLayout() {
    debugPerformLayoutCount++;
    _hasBoundedWidth = constraints.hasBoundedWidth;
    final outerMaxW = _hasBoundedWidth ? constraints.maxWidth : double.infinity;
    final iconSize = StreamingCodeMetrics.iconBase * _env.iconScale;
    final labelMaxW = _hasBoundedWidth
        ? math.max(
            0.0,
            outerMaxW -
                StreamingCodeMetrics.padStart -
                StreamingCodeMetrics.padEnd -
                iconSize -
                StreamingCodeMetrics.iconGap,
          )
        : double.infinity;
    if (_labelDirty || _labelPainter == null || _bandsNeedRelayout) {
      _layoutLabel(labelMaxW);
    }
    if (_view.folded) {
      final w = _hasBoundedWidth
          ? outerMaxW
          : StreamingCodeMetrics.padStart +
                iconSize +
                StreamingCodeMetrics.iconGap +
                (_labelPainter?.width ?? 0.0) +
                StreamingCodeMetrics.padEnd;
      size = constraints.constrain(Size(w, _headerHeight));
      return;
    }

    final contentMaxW = _hasBoundedWidth
        ? math.max(
            0.0,
            outerMaxW - StreamingCodeMetrics.codeL - StreamingCodeMetrics.codeR,
          )
        : double.infinity;
    final widthChanged =
        _view.wrap &&
        (_laidOutContentMaxWidth.isNaN ||
            (_laidOutContentMaxWidth - contentMaxW).abs() > 0.01);
    final bandMaxW = _view.wrap ? contentMaxW : double.infinity;
    final parentStyle = _parentCodeStyle;

    var totalH = 0.0, maxW = 0.0;
    for (final band in _bands) {
      if (band.painter == null ||
          _bandsNeedRelayout ||
          widthChanged ||
          band.laidOutMaxWidth != bandMaxW) {
        band.layout(parentStyle, _env.textScaler, bandMaxW);
      }
      totalH += band.height;
      if (band.width > maxW) maxW = band.width;
    }
    _bandsHeight = totalH;
    _bandsMaxWidth = maxW;
    _bandsNeedRelayout = false;
    _laidOutContentMaxWidth = contentMaxW;

    if (_activeDirty || widthChanged || _activePainter == null) {
      _layoutActivePainter(contentMaxW);
    }
    final totalHCard =
        _headerHeight +
        StreamingCodeMetrics.dividerH +
        StreamingCodeMetrics.codeV * 2.0 +
        _bandsHeight +
        _activeHeight;
    final totalWCard = _hasBoundedWidth
        ? outerMaxW
        : math.max(_bandsMaxWidth, _activeWidth) +
              StreamingCodeMetrics.codeL +
              StreamingCodeMetrics.codeR;
    size = constraints.constrain(Size(totalWCard, totalHCard));
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    paintStreamingCodeCard(
      context.canvas,
      offset,
      size,
      fillPaint: _fillPaint,
      theme: _env.theme,
      textDirection: _env.textDirection,
      iconScale: _env.iconScale,
      dpr: _env.dpr,
      headerHeight: _headerHeight,
      folded: _view.folded,
      icon: _view.icon,
      iconPicture: _iconPicture,
      labelPainter: _labelPainter,
      bands: _bands.map((b) => (painter: b.painter, height: b.height)),
      activePainter: _activePainter,
      hasActiveLine: _activeLineText.isNotEmpty,
    );
  }

  @override
  bool hitTestSelf(Offset position) => true;

  @override
  void handleEvent(PointerEvent event, BoxHitTestEntry entry) {
    if (event is PointerDownEvent) _view.onPromote();
  }

  @override
  void describeSemanticsConfiguration(SemanticsConfiguration config) {
    super.describeSemanticsConfiguration(config);
    config
      ..isSemanticBoundary = true
      ..textDirection = _env.textDirection
      ..label = _view.headerLabel
      ..onTap = _view.onPromote;
  }

  void _disposePainters() {
    _labelPainter?.dispose();
    _labelPainter = null;
    _activePainter?.dispose();
    _activePainter = null;
    for (final band in _bands) {
      band.dispose();
    }
    _labelDirty = _bandsNeedRelayout = true;
    _activeDirty = _activeLineText.isNotEmpty;
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _syncIconPicture();
  }

  @override
  void detach() {
    _disposePainters();
    super.detach();
  }

  @override
  void dispose() {
    _disposed = true;
    _disposePainters();
    _bands.clear();
    super.dispose();
  }
}
