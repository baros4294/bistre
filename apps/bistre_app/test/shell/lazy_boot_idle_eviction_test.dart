import 'package:bistre_app/design/primitives/engraved_icon.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_catalogs.g.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

Future<void> _drainMicrotasks() async {
  for (var i = 0; i < 8; i++) {
    await Future<void>.microtask(() {});
  }
}

void main() {
  test(
    'en, vi, and ar hydrate from compressed binary assets with immediate RTL',
    () async {
      final loadedPaths = <String>[];
      final l10n = BistreLocalizationController(
        assetLoader: (path) async {
          loadedPaths.add(path);
          return readLocaleAssetBytesForTest(path);
        },
      );
      addTearDown(l10n.dispose);
      expect(l10n.activeLocale, 'en');
      expect(loadedPaths, isEmpty);
      expect(kLazyLocaleAssets, containsAll(<String>['ar', 'en', 'vi']));
      await l10n.ensureDesiredLocaleLoaded();
      expect(l10n.t(L10nKey.appMetaSeparator), isNotEmpty);
      expect(loadedPaths, contains('assets/l10n/en.bin.gz'));

      l10n.setLocale('ar');
      expect(l10n.textDirection, TextDirection.rtl);
      await l10n.setLocaleAndLoad('ar');
      expect(l10n.activeLocale, 'ar');
      expect(l10n.textDirection, TextDirection.rtl);
      expect(l10n.t(L10nKey.appMetaSeparator), isNotEmpty);
      expect(loadedPaths, contains('assets/l10n/ar.bin.gz'));

      await l10n.setLocaleAndLoad('vi');
      expect(l10n.activeLocale, 'vi');
      expect(l10n.textDirection, TextDirection.ltr);
      expect(l10n.t(L10nKey.appMetaSeparator), isNotEmpty);
      expect(loadedPaths, contains('assets/l10n/vi.bin.gz'));
    },
  );

  test(
    'sparse kDynamicL10nKeys and binary catalogs align 1-to-1 with en fallback',
    () {
      expect(kDynamicL10nKeys, isNotEmpty);
      expect(kDynamicL10nKeys.length, lessThan(L10nKey.values.length));
      for (final entry in kDynamicL10nKeys.entries) {
        expect(L10nKey.tryFromKey(entry.key), entry.value);
      }
      expect(
        L10nKey.tryFromKey('diag.internal.error'),
        L10nKey.diagInternalError,
      );
      expect(L10nKey.tryFromKey(null), isNull);
      expect(L10nKey.tryFromKey(''), isNull);
      expect(L10nKey.tryFromKey('0.before_first'), isNull);
      expect(L10nKey.tryFromKey('zzz.after_last'), isNull);
      final enCat = decodeLocaleCatalogBinGz(
        'en',
        readLocaleAssetBytesForTest('assets/l10n/en.bin.gz'),
      );
      expect(enCat.messages.length, L10nKey.values.length);
      for (final code in kLazyLocaleAssets) {
        final cat = decodeLocaleCatalogBinGz(
          code,
          readLocaleAssetBytesForTest('assets/l10n/$code.bin.gz'),
        );
        expect(cat.messages.length, L10nKey.values.length);
      }

      final sparse = BistreLocalizationController(
        initialLocale: 'vi',
        catalogs: <String, BistreLocaleCatalog>{
          'en': enCat,
          'vi': const BistreLocaleCatalog(
            locale: 'vi',
            direction: TextDirection.ltr,
            messages: <String>[''],
          ),
        },
      );
      addTearDown(sparse.dispose);
      expect(sparse.t(L10nKey.values.first), enCat.messages.first);
      expect(
        sparse.tRawKey('diag.internal.error'),
        enCat.lookup(L10nKey.diagInternalError),
      );
      expect(sparse.hasL10nKey(L10nKey.appTitle), isTrue);
      expect(sparse.hasKey('diag.internal.error'), isTrue);
      expect(sparse.hasKey('missing.dot.key'), isFalse);
      expect(sparse.tRawKey('missing.dot.key'), 'missing.dot.key');
    },
  );

  test(
    'paged thread boot hydrates 20 threads and paginates on demand',
    () async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      for (var i = 1; i <= 65; i++) {
        gw.seedThread(title: 'Chat $i', updatedAtMs: i * 10);
      }
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      await ctrl.lifecycleController.bootstrap('/tmp/test');
      await _drainMicrotasks();

      expect(ctrl.threads.length, ThreadStore.kBootThreadsPageSize);
      expect(ctrl.hasMoreThreads, isTrue);

      await ctrl.threadController.loadMoreThreads();
      expect(
        ctrl.threads.length,
        ThreadStore.kBootThreadsPageSize + ThreadStore.kThreadsPageSize,
      );
      expect(ctrl.hasMoreThreads, isTrue);

      await ctrl.threadController.loadMoreThreads();
      expect(ctrl.threads.length, 65);
      expect(ctrl.hasMoreThreads, isFalse);

      ctrl.dispose();
      await gw.shutdown();
    },
  );

  test(
    'sidebar filter hydrates remaining unpaged threads automatically',
    () async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      for (var i = 1; i <= 35; i++) {
        gw.seedThread(title: 'Folio $i', updatedAtMs: i * 10);
      }
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      await ctrl.lifecycleController.bootstrap('/tmp/test');
      await _drainMicrotasks();

      expect(ctrl.threads.length, ThreadStore.kBootThreadsPageSize);
      ctrl.settingsController.setSidebarFilter('Folio 1');
      await _drainMicrotasks();

      expect(ctrl.threads.length, 35);
      expect(ctrl.hasMoreThreads, isFalse);

      ctrl.dispose();
      await gw.shutdown();
    },
  );

  test(
    'cold boot skips eager construction of non-boot feature controllers',
    () async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.seedThread(title: 'Boot thread');
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      expect(ctrl.instantiatedControllers, isEmpty);
      await ctrl.lifecycleController.bootstrap('/tmp/test');
      await _drainMicrotasks();

      final created = ctrl.instantiatedControllers;
      expect(created.contains('voiceController'), isFalse);
      expect(created.contains('mcpController'), isFalse);
      expect(created.contains('memoryCronController'), isFalse);
      expect(created.contains('threadTransferController'), isFalse);
      expect(created.contains('threadSearchController'), isFalse);
      expect(created.contains('libraryController'), isFalse);

      // Accessing a lazy getter instantiates it on demand.
      expect(ctrl.voiceController.dictatingActive, isFalse);
      expect(ctrl.instantiatedControllers.contains('voiceController'), isTrue);

      ctrl.dispose();
      await gw.shutdown();
    },
  );

  testWidgets(
    'unified idle eviction clears icon raster cache immediately when idle on desktop',
    (tester) async {
      EngravedIcon.clearRasterCache();
      await tester.pumpWidget(
        const Directionality(
          textDirection: TextDirection.ltr,
          child: Center(
            child: EngravedIcon(
              assetPath: 'assets/icons/provider_openai.svg.vec',
              semanticsLabel: 'Settings',
              size: 20,
              color: Color(0xFF222222),
            ),
          ),
        ),
      );
      expect(SchedulerBinding.instance.schedulerPhase, SchedulerPhase.idle);

      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.seedThread(title: 'Idle eviction');
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      await ctrl.lifecycleController.bootstrap('/tmp/test');
      await _drainMicrotasks();

      EngravedIcon.clearRasterCache();
      MarkdownFolioView.evictForIdle();
      expect(EngravedIcon.rasterCacheLengthForTest, 0);

      ctrl.dispose();
      await gw.shutdown();
    },
  );
}
