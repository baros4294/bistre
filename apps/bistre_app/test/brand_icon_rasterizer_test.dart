@Tags(<String>['icon_render'])
library;

import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:vector_graphics/vector_graphics.dart';

void main() {
  testWidgets(
    'rasterizes plate-less bistre_icon.vec with transparent corners',
    (tester) async {
      final outPath = Platform.environment['BISTRE_ICON_RASTER_OUT'] ?? '';
      const dim = 1024;

      final result = await tester.runAsync(() async {
        final pictureInfo = await vg.loadPicture(
          const AssetBytesLoader('assets/icons/bistre_icon.vec'),
          null,
        );
        final recorder = ui.PictureRecorder();
        final canvas = ui.Canvas(
          recorder,
          const ui.Rect.fromLTWH(0, 0, 1024, 1024),
        );
        final scaleX = dim / pictureInfo.size.width;
        final scaleY = dim / pictureInfo.size.height;
        canvas.scale(scaleX, scaleY);
        canvas.drawPicture(pictureInfo.picture);
        final scaled = recorder.endRecording();
        final image = await scaled.toImage(dim, dim);
        final pngData = await image.toByteData(format: ui.ImageByteFormat.png);
        final rgbaData = await image.toByteData();
        image.dispose();
        scaled.dispose();
        pictureInfo.picture.dispose();
        if (pngData == null || rgbaData == null) {
          return null;
        }
        final pngBytes = pngData.buffer.asUint8List();
        if (outPath.isNotEmpty) {
          final file = File(outPath);
          file.parent.createSync(recursive: true);
          file.writeAsBytesSync(pngBytes, flush: true);
        }
        final rgba = rgbaData.buffer.asUint8List();
        int alphaAt(int x, int y) => rgba[((y * dim) + x) * 4 + 3];
        return (
          pngLen: pngBytes.length,
          corners: <int>[
            alphaAt(0, 0),
            alphaAt(dim - 1, 0),
            alphaAt(0, dim - 1),
            alphaAt(dim - 1, dim - 1),
          ],
          centerAlpha: alphaAt(dim ~/ 2, dim ~/ 2),
        );
      });

      expect(result, isNotNull);
      expect(result!.pngLen, greaterThan(4096));
      expect(result.corners, equals(const <int>[0, 0, 0, 0]));
      expect(result.centerAlpha, greaterThan(200));
    },
  );
}
