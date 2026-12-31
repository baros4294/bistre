import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';
import 'package:vector_graphics_codec/vector_graphics_codec.dart';

/// Immutable single-pass vector draw command decoded from a `.vec` payload.
@immutable
final class VectorDrawCommand {
  const VectorDrawCommand({
    required this.path,
    required this.color,
    required this.style,
    required this.strokeWidth,
    required this.strokeCap,
    required this.strokeJoin,
    required this.strokeMiterLimit,
    required this.blendMode,
  });

  final ui.Path path;
  final Color color;
  final PaintingStyle style;
  final double strokeWidth;
  final StrokeCap strokeCap;
  final StrokeJoin strokeJoin;
  final double strokeMiterLimit;
  final BlendMode blendMode;
}

/// Immutable decoded `.vec` path geometry for direct single-pass canvas painting.
@immutable
final class DecodedVectorPaths {
  const DecodedVectorPaths({required this.viewBox, required this.commands});

  final Size viewBox;
  final List<VectorDrawCommand> commands;

  int get estimatedBytes => 1024 + commands.length * 256;
}

const VectorGraphicsCodec _vecCodec = VectorGraphicsCodec();

/// Decodes [bytes] into immutable single-pass path commands when the `.vec` asset
/// uses only paths and solid fill/stroke paints. Returns `null` when the asset
/// uses gradients, clip paths, masks, images, text, or nested layers.
DecodedVectorPaths? tryDecodeDirectVectorPaths(ByteData bytes) {
  final decoder = _VectorPathDecoder();
  final response = _vecCodec.decode(bytes, decoder);
  if (!response.complete ||
      decoder.hasUnsupportedFeature ||
      decoder.viewBox.width <= 0 ||
      decoder.viewBox.height <= 0 ||
      decoder.commands.isEmpty) {
    return null;
  }
  return DecodedVectorPaths(
    viewBox: decoder.viewBox,
    commands: List<VectorDrawCommand>.unmodifiable(decoder.commands),
  );
}

final class _VectorPaintSpec {
  const _VectorPaintSpec({
    required this.color,
    required this.style,
    required this.strokeWidth,
    required this.strokeCap,
    required this.strokeJoin,
    required this.strokeMiterLimit,
    required this.blendMode,
  });

  static const _VectorPaintSpec defaultFill = _VectorPaintSpec(
    color: Color(0xFF000000),
    style: PaintingStyle.fill,
    strokeWidth: 0.0,
    strokeCap: StrokeCap.butt,
    strokeJoin: StrokeJoin.miter,
    strokeMiterLimit: 4.0,
    blendMode: BlendMode.srcOver,
  );

  final Color color;
  final PaintingStyle style;
  final double strokeWidth;
  final StrokeCap strokeCap;
  final StrokeJoin strokeJoin;
  final double strokeMiterLimit;
  final BlendMode blendMode;
}

class _VectorPathDecoder extends VectorGraphicsCodecListener {
  Size viewBox = Size.zero;
  bool hasUnsupportedFeature = false;
  final List<ui.Path> _paths = <ui.Path>[];
  final List<_VectorPaintSpec> _paints = <_VectorPaintSpec>[];
  final List<VectorDrawCommand> commands = <VectorDrawCommand>[];
  ui.Path? _currentPath;

  @override
  void onSize(double width, double height) {
    viewBox = Size(width, height);
  }

  @override
  void onPathStart(int id, int fillType) {
    final path = ui.Path()..fillType = PathFillType.values[fillType];
    while (_paths.length <= id) {
      _paths.add(ui.Path());
    }
    _paths[id] = path;
    _currentPath = path;
  }

  @override
  void onPathMoveTo(double x, double y) => _currentPath?.moveTo(x, y);

  @override
  void onPathLineTo(double x, double y) => _currentPath?.lineTo(x, y);

  @override
  void onPathCubicTo(
    double x1,
    double y1,
    double x2,
    double y2,
    double x3,
    double y3,
  ) => _currentPath?.cubicTo(x1, y1, x2, y2, x3, y3);

  @override
  void onPathClose() => _currentPath?.close();

  @override
  void onPathFinished() => _currentPath = null;

  @override
  void onPaintObject({
    required int color,
    required int? strokeCap,
    required int? strokeJoin,
    required int blendMode,
    required double? strokeMiterLimit,
    required double? strokeWidth,
    required int paintStyle,
    required int id,
    required int? shaderId,
  }) {
    if (shaderId != null) {
      hasUnsupportedFeature = true;
    }
    final spec = _VectorPaintSpec(
      color: Color(color),
      style: paintStyle == 1 ? PaintingStyle.stroke : PaintingStyle.fill,
      strokeWidth: strokeWidth ?? 0.0,
      strokeCap: strokeCap != null && strokeCap != 0
          ? StrokeCap.values[strokeCap]
          : StrokeCap.butt,
      strokeJoin: strokeJoin != null && strokeJoin != 0
          ? StrokeJoin.values[strokeJoin]
          : StrokeJoin.miter,
      strokeMiterLimit: strokeMiterLimit ?? 4.0,
      blendMode: blendMode != 0
          ? BlendMode.values[blendMode]
          : BlendMode.srcOver,
    );
    while (_paints.length <= id) {
      _paints.add(_VectorPaintSpec.defaultFill);
    }
    _paints[id] = spec;
  }

  @override
  void onDrawPath(int pathId, int? paintId, int? patternId) {
    if (patternId != null || pathId >= _paths.length) {
      hasUnsupportedFeature = true;
      return;
    }
    final spec = paintId != null && paintId < _paints.length
        ? _paints[paintId]
        : _VectorPaintSpec.defaultFill;
    commands.add(
      VectorDrawCommand(
        path: _paths[pathId],
        color: spec.color,
        style: spec.style,
        strokeWidth: spec.strokeWidth,
        strokeCap: spec.strokeCap,
        strokeJoin: spec.strokeJoin,
        strokeMiterLimit: spec.strokeMiterLimit,
        blendMode: spec.blendMode,
      ),
    );
  }

  @override
  void onPaintBlur(int paintId, double sigmaX, double sigmaY) {
    hasUnsupportedFeature = true;
  }

  @override
  void onDrawVertices(Float32List vertices, Uint16List? indices, int? paintId) {
    hasUnsupportedFeature = true;
  }

  @override
  void onClipPath(int pathId) {
    hasUnsupportedFeature = true;
  }

  @override
  void onMask() {
    hasUnsupportedFeature = true;
  }

  @override
  void onSaveLayer(int paintId) {
    hasUnsupportedFeature = true;
  }

  @override
  void onRestoreLayer() {
    hasUnsupportedFeature = true;
  }

  @override
  void onLinearGradient(
    double fromX,
    double fromY,
    double toX,
    double toY,
    Int32List colors,
    Float32List? offsets,
    int tileMode,
    int id,
  ) {
    hasUnsupportedFeature = true;
  }

  @override
  void onRadialGradient(
    double centerX,
    double centerY,
    double radius,
    double? focalX,
    double? focalY,
    Int32List colors,
    Float32List? offsets,
    Float64List? transform,
    int tileMode,
    int id,
  ) {
    hasUnsupportedFeature = true;
  }

  @override
  void onTextConfig(
    String text,
    String? fontFamily,
    double xAnchorMultiplier,
    int fontWeight,
    double fontSize,
    int decoration,
    int decorationStyle,
    int decorationColor,
    int id,
  ) {
    hasUnsupportedFeature = true;
  }

  @override
  void onTextPosition(
    int textPositionId,
    double? x,
    double? y,
    double? dx,
    double? dy,
    bool reset,
    Float64List? transform,
  ) {
    hasUnsupportedFeature = true;
  }

  @override
  void onDrawText(int textId, int? fillId, int? strokeId, int? patternId) {
    hasUnsupportedFeature = true;
  }

  @override
  void onImage(
    int imageId,
    int format,
    Uint8List data, {
    VectorGraphicsErrorListener? onError,
  }) {
    hasUnsupportedFeature = true;
  }

  @override
  void onDrawImage(
    int imageId,
    double x,
    double y,
    double width,
    double height,
    Float64List? transform,
  ) {
    hasUnsupportedFeature = true;
  }

  @override
  void onPatternStart(
    int patternId,
    double x,
    double y,
    double width,
    double height,
    Float64List transform,
  ) {
    hasUnsupportedFeature = true;
  }

  @override
  void onUpdateTextPosition(int textPositionId) {
    hasUnsupportedFeature = true;
  }
}
