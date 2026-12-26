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
    'compile-time const l10n loads synchronously without async hydration',
    () {
      final l10n = BistreLocalizationController();
      expect(l10n.activeLocale, 'en');
      expect(l10n.t(L10nKey.appMetaSeparator), isNotEmpty);
      expect(
        kBundledLocaleCatalogs.keys,
        containsAll(<String>['en', 'ar', 'vi']),
      );

      l10n.setLocale('vi');
      expect(l10n.activeLocale, 'vi');
      expect(l10n.t(L10nKey.appMetaSeparator), isNotEmpty);

      l10n.setLocale('ar');
      expect(l10n.textDirection, TextDirection.rtl);
      l10n.dispose();
    },
  );

  test(
    'L10nKey.tryFromKey and indexed catalogs align 1-to-1 with en fallback',
    () {
      for (final key in L10nKey.values) {
        expect(L10nKey.tryFromKey(key.key), key);
      }
      expect(L10nKey.tryFromKey(null), isNull);
      expect(L10nKey.tryFromKey(''), isNull);
      expect(L10nKey.tryFromKey('0.before_first'), isNull);
      expect(L10nKey.tryFromKey('zzz.after_last'), isNull);
      for (final cat in kBundledLocaleCatalogs.values) {
        expect(cat.messages.length, L10nKey.values.length);
      }

      final sparse = BistreLocalizationController(
        initialLocale: 'vi',
        catalogs: <String, BistreLocaleCatalog>{
          'en': kBundledLocaleCatalogs['en']!,
          'vi': const BistreLocaleCatalog(
            locale: 'vi',
            direction: TextDirection.ltr,
            messages: <String>[''],
          ),
        },
      );
      addTearDown(sparse.dispose);
      expect(
        sparse.t(L10nKey.values.first),
        kBundledLocaleCatalogs['en']!.messages.first,
      );
      expect(
        sparse.tRawKey(L10nKey.appTitle.key),
        kBundledLocaleCatalogs['en']!.lookup(L10nKey.appTitle),
      );
      expect(sparse.hasKey(L10nKey.appTitle.key), isTrue);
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
