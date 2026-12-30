import 'dart:io';
import 'dart:ui' as ui;

import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/gallery_harness.dart' show loadBundledFonts;

/// Resolves `docs/style_showcase` regardless of whether tests run from repo root
/// or `apps/bistre_app`.
Directory resolveShowcaseOutputDir() {
  final fromApp = Directory('../../docs/style_showcase');
  if (Directory('../../docs').existsSync()) {
    fromApp.createSync(recursive: true);
    return fromApp;
  }
  final fromRoot = Directory('docs/style_showcase');
  fromRoot.createSync(recursive: true);
  return fromRoot;
}

/// Loads Bistre's bundled OFL fonts once for the style showcase suite.
Future<void> ensureShowcaseFontsLoaded() => loadBundledFonts();

/// Renders [child] at [logicalSize] inside a [BistreTheme] + [RepaintBoundary],
/// checks for zero Flutter framework/overflow errors, and writes [fileName]
/// into `docs/style_showcase/`.
Future<File> renderAndCaptureShowcase(
  WidgetTester tester, {
  required BistreThemeData theme,
  required Size logicalSize,
  required String fileName,
  required Widget child,
  double pixelRatio = 1.5,
}) async {
  tester.view.physicalSize = logicalSize * pixelRatio;
  tester.view.devicePixelRatio = pixelRatio;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });

  final boundaryKey = GlobalKey();
  final errors = <FlutterErrorDetails>[];
  final prevOnError = FlutterError.onError;
  FlutterError.onError = errors.add;
  try {
    await tester.pumpWidget(
      MediaQuery(
        data: MediaQueryData(
          size: logicalSize,
          devicePixelRatio: pixelRatio,
          disableAnimations: true,
        ),
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: BistreTheme(
            data: theme,
            child: RepaintBoundary(
              key: boundaryKey,
              child: ColoredBox(
                color: theme.bgCanvas,
                child: SizedBox(
                  width: logicalSize.width,
                  height: logicalSize.height,
                  child: child,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
  } finally {
    FlutterError.onError = prevOnError;
  }

  expect(
    errors,
    isEmpty,
    reason:
        'Flutter errors in $fileName: ${errors.map((e) => e.exceptionAsString()).join('; ')}',
  );

  final outDir = resolveShowcaseOutputDir();
  final target = File('${outDir.path}/$fileName');
  Uint8List? bytes;
  await tester.runAsync(() async {
    final renderObject =
        boundaryKey.currentContext!.findRenderObject()!
            as RenderRepaintBoundary;
    final image = await renderObject.toImage(pixelRatio: pixelRatio);
    final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    if (byteData != null) {
      bytes = byteData.buffer.asUint8List();
      final unchanged =
          target.existsSync() && listEquals(target.readAsBytesSync(), bytes);
      if (!unchanged) {
        final tmp = File('${outDir.path}/.$fileName.$pid.tmp');
        tmp.writeAsBytesSync(bytes!);
        tmp.renameSync(target.path);
      }
    }
  });

  expect(bytes, isNotNull, reason: 'Failed to encode $fileName');
  expect(target.existsSync(), isTrue, reason: 'Missing output file $fileName');
  return target;
}
