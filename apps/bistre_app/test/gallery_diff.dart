/// Visual pixel-diff PNG generator for `BISTRE_GOLDENS=compare` mismatches.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

/// Decodes [expectedBytes] and [actualBytes] PNGs, highlights differing pixels
/// (magenta) and dimension mismatches (amber) over dimmed context, and writes
/// `<stem>-diff.png` into `<outDir>/diffs/`.
Future<File?> writeGalleryDiffPng({
  required Directory outDir,
  required String fileName,
  required Uint8List expectedBytes,
  required Uint8List actualBytes,
}) async {
  final diffBytes = await encodePngDiff(expectedBytes, actualBytes);
  if (diffBytes == null) return null;
  final diffsDir = Directory('${outDir.path}/diffs')
    ..createSync(recursive: true);
  final stem = fileName.endsWith('.png')
      ? fileName.substring(0, fileName.length - 4)
      : fileName;
  final target = File('${diffsDir.path}/$stem-diff.png');
  final tmp = File('${diffsDir.path}/.$stem-diff.$pid.tmp');
  tmp.writeAsBytesSync(diffBytes);
  tmp.renameSync(target.path);
  return target;
}

/// Removes any stale `<stem>-diff.png` under `<outDir>/diffs/` when a scene matches.
void clearStaleGalleryDiffPng(Directory outDir, String fileName) {
  final stem = fileName.endsWith('.png')
      ? fileName.substring(0, fileName.length - 4)
      : fileName;
  final stale = File('${outDir.path}/diffs/$stem-diff.png');
  if (stale.existsSync()) stale.deleteSync();
}

/// Produces a PNG highlighting pixel and dimension differences between two PNG buffers.
Future<Uint8List?> encodePngDiff(
  Uint8List expectedBytes,
  Uint8List actualBytes,
) async {
  final (expW, expH, expRgba) = await _decodeRgba(expectedBytes);
  final (actW, actH, actRgba) = await _decodeRgba(actualBytes);
  final width = math.max(expW, actW);
  final height = math.max(expH, actH);
  if (width <= 0 || height <= 0) return null;

  final out = Uint8List(width * height * 4);
  for (var y = 0; y < height; y++) {
    for (var x = 0; x < width; x++) {
      final dst = (y * width + x) * 4;
      final inExp = x < expW && y < expH;
      final inAct = x < actW && y < actH;
      if (!inExp || !inAct) {
        out[dst] = 0xFF;
        out[dst + 1] = 0xB0;
        out[dst + 2] = 0x00;
        out[dst + 3] = 0xFF;
        continue;
      }
      final eIdx = (y * expW + x) * 4;
      final aIdx = (y * actW + x) * 4;
      final same =
          expRgba[eIdx] == actRgba[aIdx] &&
          expRgba[eIdx + 1] == actRgba[aIdx + 1] &&
          expRgba[eIdx + 2] == actRgba[aIdx + 2] &&
          expRgba[eIdx + 3] == actRgba[aIdx + 3];
      if (same) {
        final luma =
            (actRgba[aIdx] * 77 +
                actRgba[aIdx + 1] * 150 +
                actRgba[aIdx + 2] * 29) >>
            8;
        final dimmed = 180 + ((luma * 75) >> 8);
        out[dst] = dimmed;
        out[dst + 1] = dimmed;
        out[dst + 2] = dimmed;
        out[dst + 3] = 0xFF;
      } else {
        out[dst] = 0xFF;
        out[dst + 1] = 0x1E;
        out[dst + 2] = 0x6E;
        out[dst + 3] = 0xFF;
      }
    }
  }
  final img = await _encodeImage(out, width, height);
  try {
    final png = await img.toByteData(format: ui.ImageByteFormat.png);
    return png?.buffer.asUint8List();
  } finally {
    img.dispose();
  }
}

Future<(int, int, Uint8List)> _decodeRgba(Uint8List pngBytes) async {
  final codec = await ui.instantiateImageCodec(pngBytes);
  try {
    final frame = await codec.getNextFrame();
    final image = frame.image;
    try {
      final data = await image.toByteData();
      if (data == null) return (0, 0, Uint8List(0));
      return (image.width, image.height, data.buffer.asUint8List());
    } finally {
      image.dispose();
    }
  } finally {
    codec.dispose();
  }
}

Future<ui.Image> _encodeImage(Uint8List rgba, int width, int height) {
  final completer = Completer<ui.Image>();
  ui.decodeImageFromPixels(
    rgba,
    width,
    height,
    ui.PixelFormat.rgba8888,
    completer.complete,
  );
  return completer.future;
}
