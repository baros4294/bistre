/// Disjoint shard partition and race-free 1:1 bijection verification for the
/// parallel Linux gallery golden suites (`just test-goldens`).
library;

import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/gallery_scenes.dart';

/// Maximum committed Linux baselines permitted under the expanded pairwise budget.
const int kMaxGalleryBaselines = 96;

/// Maps a committed golden PNG basename to its owning parallel shard ID, or
/// `null` if unclassified (flagged as an orphan by global bijection check).
String? galleryShardForFile(String name) {
  if (name.startsWith('settings-') || name.startsWith('surface-')) {
    return 'settings_surfaces';
  }
  if (name.startsWith('popover-') ||
      name.startsWith('overlay-') ||
      name.startsWith('stress-') ||
      name.startsWith('sheet-')) {
    return 'popovers_sheets';
  }
  if (name.startsWith('responsive-phone320-') ||
      name.startsWith('responsive-narrow-split-') ||
      name.startsWith('rtl-') ||
      name.startsWith('hc-')) {
    return 'responsive';
  }
  if (name.startsWith('matrix-') ||
      name.startsWith('shell-') ||
      name == 'responsive-phone-landscape-keyboard.png' ||
      name == 'responsive-narrow-desktop-600.png') {
    return 'core';
  }
  return null;
}

/// Shared preparation for long-string stress and narrow-desktop gallery scenes.
Future<void> openLongChatScene(GalleryScene s) async {
  await s.ctrl.applySettingMutation(
    const EngineSettingMutation.textValue('active_provider_id', 'fireworks'),
    quiet: true,
  );
  await s.ctrl.applySettingMutation(
    const EngineSettingMutation.textValue('active_model_id', kLongModelId),
    quiet: true,
  );
  await s.ctrl.threadController.selectThread('t-long');
  await s.tester.pumpAndSettle();
}

/// Verifies zero layout errors, shard ownership, and race-free 1:1 golden sync.
void verifyGalleryShard(
  GalleryShooter g,
  String shardId, {
  bool checkGlobalBijection = false,
}) {
  g.verify();
  final rendered = g.written.toSet();
  expect(
    rendered.where((f) => galleryShardForFile(f) != shardId),
    isEmpty,
    reason: 'scenes rendered outside shard "$shardId"',
  );

  final goldenDir = Directory('test/goldens/linux');
  final writeMode = Platform.environment['BISTRE_GOLDENS'] == 'write';
  if (writeMode) {
    goldenDir.createSync(recursive: true);
    for (final name in rendered) {
      final tmp = File('${goldenDir.path}/.$name.$pid.tmp');
      File('${g.outDir.path}/$name').copySync(tmp.path);
      tmp.renameSync('${goldenDir.path}/$name');
    }
    for (final existing in goldenDir.listSync().whereType<File>()) {
      final base = existing.uri.pathSegments.last;
      if (!base.endsWith('.png')) continue;
      final owner = galleryShardForFile(base);
      if ((owner == shardId && !rendered.contains(base)) ||
          (checkGlobalBijection && owner == null)) {
        existing.deleteSync();
      }
    }
    return;
  }

  final committed = goldenDir
      .listSync()
      .whereType<File>()
      .where((f) => f.path.endsWith('.png'))
      .map((f) => f.uri.pathSegments.last)
      .toSet();
  final committedInShard = committed
      .where((f) => galleryShardForFile(f) == shardId)
      .toSet();
  expect(
    rendered.difference(committedInShard),
    isEmpty,
    reason: 'missing committed baselines in test/goldens/linux/ for "$shardId"',
  );
  expect(
    committedInShard.difference(rendered),
    isEmpty,
    reason: 'dead orphan PNGs in test/goldens/linux/ for "$shardId"',
  );
  if (!checkGlobalBijection) return;

  expect(
    committed.where((f) => galleryShardForFile(f) == null),
    isEmpty,
    reason: 'unclassified orphan PNGs in test/goldens/linux/',
  );
  expect(committed.length, lessThanOrEqualTo(kMaxGalleryBaselines));
}
