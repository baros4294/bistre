/// Parallel Linux gallery golden shard 3: Settings tabs, sub-tabs, and
/// interactive UI surfaces (`just test-goldens`).
@Tags(<String>['gallery'])
library;

import 'package:flutter_test/flutter_test.dart';

import 'gallery_manifest.dart';
import 'gallery_scenes_settings.dart';
import 'gallery_scenes_surfaces.dart';
import 'support/gallery_harness.dart';
import 'support/gallery_scenes.dart';

void main() {
  testWidgets('gallery settings tabs, interactive surfaces', (tester) async {
    await loadBundledFonts();
    resetGalleryView(tester);
    final g = GalleryShooter(tester);

    await shootSettingsGalleryScenes(g);
    await shootSurfaceGalleryScenes(g);

    verifyGalleryShard(g, 'settings_surfaces');
  });
}
