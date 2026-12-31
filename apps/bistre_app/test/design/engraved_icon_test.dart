import 'dart:io';
import 'dart:typed_data';

import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/engraved_icon.dart';
import 'package:bistre_app/design/primitives/vector_path_decoder.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/platform/host_memory.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('decodes all monochrome UI, solid lab .vec assets to direct paths', () {
    for (final icon in BistreUiIcon.values) {
      final bytes = File(icon.assetPath).readAsBytesSync();
      final decoded = tryDecodeDirectVectorPaths(ByteData.sublistView(bytes));
      expect(
        decoded,
        isNotNull,
        reason: '${icon.assetPath} should decode to direct paths',
      );
      expect(decoded!.commands, isNotEmpty);
      expect(decoded.viewBox.width, greaterThan(0));
      expect(decoded.viewBox.height, greaterThan(0));
    }

    for (final slug in const <String>[
      'anthropic',
      'openai',
      'claude',
      'google',
      'openrouter',
    ]) {
      final path = 'assets/icons/labs/$slug.vec';
      final bytes = File(path).readAsBytesSync();
      final decoded = tryDecodeDirectVectorPaths(ByteData.sublistView(bytes));
      expect(decoded, isNotNull, reason: '$path should decode to direct paths');
    }

    // Complex gradient/clip marks fall back to untinted single-pass PictureInfo.
    for (final path in const <String>[
      'assets/icons/bistre_icon.vec',
      'assets/icons/labs/gemini.vec',
    ]) {
      final bytes = File(path).readAsBytesSync();
      expect(tryDecodeDirectVectorPaths(ByteData.sublistView(bytes)), isNull);
    }
  });

  testWidgets('paints tinted paths directly, respects BistreIconTintScope', (
    tester,
  ) async {
    EngravedIcon.clearPictureCache();
    addTearDown(EngravedIcon.clearPictureCache);

    final boundaryKey = GlobalKey();
    const tintColor = Color(0xFF285E41);

    await tester.pumpWidget(
      BistreTheme(
        data: BistreThemeData.warmSepia,
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: Center(
            child: RepaintBoundary(
              key: boundaryKey,
              child: const ColoredBox(
                color: Color(0xFFFFFFFF),
                child: BistreIconTintScope(
                  color: tintColor,
                  child: BistreIcon(
                    BistreUiIcon.stop,
                    size: 24,
                    color: Color(0xFF1C1814),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.pumpAndSettle();

    expect(EngravedIcon.debugIsPathCached(BistreUiIcon.stop.assetPath), isTrue);

    final boundary =
        boundaryKey.currentContext!.findRenderObject()!
            as RenderRepaintBoundary;
    final rgba = await tester.runAsync(() async {
      final img = await boundary.toImage(pixelRatio: 2.0);
      final data = await img.toByteData();
      img.dispose();
      return data!.buffer.asUint8List();
    });

    // Center pixels of the filled stop square must match the overridden tintColor.
    var matchedTintPixels = 0;
    for (var i = 0; i < rgba!.length; i += 4) {
      if (rgba[i] == 0x28 && rgba[i + 1] == 0x5E && rgba[i + 2] == 0x41) {
        matchedTintPixels++;
      }
    }
    expect(matchedTintPixels, greaterThan(100));
  });

  testWidgets('avoids MediaQuery inherited dependency on EngravedIcon', (
    tester,
  ) async {
    EngravedIcon.clearPictureCache();
    addTearDown(EngravedIcon.clearPictureCache);

    final mediaQuery = ValueNotifier<MediaQueryData>(
      const MediaQueryData(size: Size(800, 600), devicePixelRatio: 2.0),
    );
    addTearDown(mediaQuery.dispose);

    await tester.pumpWidget(
      ValueListenableBuilder<MediaQueryData>(
        valueListenable: mediaQuery,
        builder: (_, data, child) => MediaQuery(data: data, child: child!),
        child: const Directionality(
          textDirection: TextDirection.ltr,
          child: EngravedIcon(
            assetPath: 'assets/icons/ui/search.vec',
            semanticsLabel: 'Search',
            size: 20,
            color: Color(0xFF1C1814),
          ),
        ),
      ),
    );

    await tester.pumpAndSettle();

    final element = tester.element(find.byType(EngravedIcon));
    var dirtyCount = 0;
    mediaQuery.value = const MediaQueryData(
      size: Size(1024, 768),
      viewInsets: EdgeInsets.only(bottom: 240),
      devicePixelRatio: 2.0,
    );
    await tester.pump();
    if (element.dirty) dirtyCount++;
    expect(dirtyCount, 0);
    expect(
      EngravedIcon.debugIsPathCached('assets/icons/ui/search.vec'),
      isTrue,
    );
  });

  testWidgets('evicts unmounted cached assets on idle while keeping mounted', (
    tester,
  ) async {
    EngravedIcon.clearPictureCache();
    addTearDown(EngravedIcon.clearPictureCache);

    final keptPath = BistreUiIcon.settings.assetPath;
    final evictedPath = BistreUiIcon.trash.assetPath;

    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Row(
          children: [
            EngravedIcon(
              assetPath: keptPath,
              semanticsLabel: 'Settings',
              size: 18,
              color: const Color(0xFF1C1814),
            ),
            EngravedIcon(
              assetPath: evictedPath,
              semanticsLabel: 'Trash',
              size: 18,
              color: const Color(0xFF1C1814),
            ),
          ],
        ),
      ),
    );

    await tester.pumpAndSettle();
    expect(EngravedIcon.debugIsCached(keptPath), isTrue);
    expect(EngravedIcon.debugIsCached(evictedPath), isTrue);

    // Unmount trash icon while keeping settings icon mounted.
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: EngravedIcon(
          assetPath: keptPath,
          semanticsLabel: 'Settings',
          size: 18,
          color: const Color(0xFF1C1814),
        ),
      ),
    );

    await tester.runAsync(
      () => IdleMemoryManager.instance.runIdleCompaction(
        isActive: () => true,
        clearDartCaches: () {},
        reclaimEngineMemory: () async {},
        trimHost: false,
      ),
    );
    expect(EngravedIcon.debugIsCached(keptPath), isTrue);
    expect(EngravedIcon.debugIsCached(evictedPath), isFalse);

    // Remounting an idle-evicted icon must reload cleanly instead of wedging in-flight.
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: EngravedIcon(
          assetPath: evictedPath,
          semanticsLabel: 'Trash',
          size: 18,
          color: const Color(0xFF1C1814),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(EngravedIcon.debugIsCached(evictedPath), isTrue);
    expect(find.byType(CustomPaint), findsOneWidget);

    clearEngravedVectorPictureCache();
    expect(EngravedIcon.debugIsCached(keptPath), isFalse);
  });
}
