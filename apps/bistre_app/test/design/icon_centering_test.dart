import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages, transitive dev dependency of vector_graphics pinned in pubspec.lock
import 'package:vector_graphics_codec/vector_graphics_codec.dart';

class _VecPathBoundsListener extends VectorGraphicsCodecListener {
  ui.Size viewBox = ui.Size.zero;
  final List<ui.Path> paths = <ui.Path>[];
  ui.Path? _current;

  @override
  void onSize(double width, double height) {
    viewBox = ui.Size(width, height);
  }

  @override
  void onPathStart(int id, int fillType) {
    final path = ui.Path();
    while (paths.length <= id) {
      paths.add(ui.Path());
    }
    paths[id] = path;
    _current = path;
  }

  @override
  void onPathMoveTo(double x, double y) => _current?.moveTo(x, y);

  @override
  void onPathLineTo(double x, double y) => _current?.lineTo(x, y);

  @override
  void onPathCubicTo(
    double x1,
    double y1,
    double x2,
    double y2,
    double x3,
    double y3,
  ) => _current?.cubicTo(x1, y1, x2, y2, x3, y3);

  @override
  void onPathClose() => _current?.close();

  @override
  void onPathFinished() => _current = null;

  @override
  void onDrawPath(int pathId, int? paintId, int? patternId) {}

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
  }) {}

  @override
  void onDrawVertices(
    Float32List vertices,
    Uint16List? indices,
    int? paintId,
  ) {}

  @override
  void onClipPath(int pathId) {}

  @override
  void onMask() {}

  @override
  void onSaveLayer(int paintId) {}

  @override
  void onRestoreLayer() {}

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
  ) {}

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
  ) {}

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
  ) {}

  @override
  void onTextPosition(
    int textPositionId,
    double? x,
    double? y,
    double? dx,
    double? dy,
    bool reset,
    Float64List? transform,
  ) {}

  @override
  void onDrawText(int textId, int? fillId, int? strokeId, int? patternId) {}

  @override
  void onImage(
    int imageId,
    int format,
    Uint8List data, {
    VectorGraphicsErrorListener? onError,
  }) {}

  @override
  void onDrawImage(
    int imageId,
    double x,
    double y,
    double width,
    double height,
    Float64List? transform,
  ) {}

  @override
  void onPatternStart(
    int patternId,
    double x,
    double y,
    double width,
    double height,
    Float64List transform,
  ) {}

  @override
  void onUpdateTextPosition(int textPositionId) {}
}

_VecPathBoundsListener _decodeVec(String assetPath) {
  final bytes = File(assetPath).readAsBytesSync();
  final listener = _VecPathBoundsListener();
  const VectorGraphicsCodec().decode(ByteData.sublistView(bytes), listener);
  return listener;
}

void main() {
  test('settings.vec inner circle, outer gear share (12.0, 12.0) center', () {
    final decoded = _decodeVec(BistreUiIcon.settings.assetPath);
    expect(decoded.viewBox, const ui.Size(24, 24));
    expect(decoded.paths.length, 2);

    final bounds = decoded.paths.map((p) => p.getBounds()).toList()
      ..sort((a, b) => a.width.compareTo(b.width));
    final inner = bounds.first;
    final outer = bounds.last;

    expect((inner.center.dx - 12.0).abs(), lessThanOrEqualTo(0.1));
    expect((inner.center.dy - 12.0).abs(), lessThanOrEqualTo(0.1));
    expect((outer.center.dx - 12.0).abs(), lessThanOrEqualTo(0.1));
    expect((outer.center.dy - 12.0).abs(), lessThanOrEqualTo(0.1));
    expect((outer.center.dx - inner.center.dx).abs(), lessThanOrEqualTo(0.1));
    expect((outer.center.dy - inner.center.dy).abs(), lessThanOrEqualTo(0.1));
  });

  test('radially symmetric UI .vec icons center on (12.0, 12.0)', () {
    const symmetricIcons = <BistreUiIcon>[
      BistreUiIcon.settings,
      BistreUiIcon.sun,
      BistreUiIcon.globe,
      BistreUiIcon.info,
      BistreUiIcon.eye,
      BistreUiIcon.plus,
      BistreUiIcon.close,
      BistreUiIcon.stop,
      BistreUiIcon.refresh,
      BistreUiIcon.systemTheme,
      BistreUiIcon.tableGrid,
    ];
    for (final icon in symmetricIcons) {
      final decoded = _decodeVec(icon.assetPath);
      final union = decoded.paths
          .map((p) => p.getBounds())
          .reduce((a, b) => a.expandToInclude(b));
      final dx = (union.center.dx - decoded.viewBox.width / 2).abs();
      final dy = (union.center.dy - decoded.viewBox.height / 2).abs();
      expect(
        dx <= 0.1 && dy <= 0.1,
        isTrue,
        reason: '${icon.fileStem}.vec center ${union.center} off (12, 12)',
      );
    }
  });
}
