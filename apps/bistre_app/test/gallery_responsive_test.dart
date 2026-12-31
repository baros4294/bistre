/// Parallel Linux gallery golden shard 4: responsive breakpoints (320dp,
/// 760dp narrowSplit), Arabic RTL popovers/modals/settings, and highContrast
/// (`just test-goldens`).
@Tags(<String>['gallery'])
library;

import 'package:flutter_test/flutter_test.dart';

import 'gallery_manifest.dart';
import 'gallery_scenes_responsive.dart';
import 'support/gallery_harness.dart';
import 'support/gallery_scenes.dart';

void main() {
  testWidgets('gallery responsive: breakpoints, Arabic RTL, high contrast', (
    tester,
  ) async {
    await loadBundledFonts();
    resetGalleryView(tester);
    final g = GalleryShooter(tester);

    await shootResponsiveAndAccessibilityGalleryScenes(g);

    verifyGalleryShard(g, 'responsive');
  });
}
