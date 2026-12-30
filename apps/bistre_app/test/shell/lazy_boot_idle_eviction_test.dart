import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:bistre_app/bridge/bin_reader.dart' show BinWriter;
import 'package:bistre_app/bridge/engine_render_projection.dart';
import 'package:bistre_app/design/primitives/engraved_icon.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/design/theme/lazy_font_gate.dart';
import 'package:bistre_app/features/chat/markdown/code_block_surface.dart';
import 'package:bistre_app/features/chat/markdown/code_syntax_highlighter.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/markdown/markdown_frame_cache.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_model.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_catalogs.g.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/crash_recorder.dart';
import 'package:bistre_app/platform/host_memory.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

Future<void> _drainMicrotasks() async {
  for (var i = 0; i < 8; i++) {
    await Future<void>.microtask(() {});
  }
}

void main() {
  test('en serves synchronously with zero I/O while vi and ar hydrate lazily from compressed binary assets', () async {
    final loadedPaths = <String>[];
    var notifications = 0;
    final l10n = BistreLocalizationController(
      assetLoader: (path) async {
        loadedPaths.add(path);
        return readLocaleAssetBytesForTest(path);
      },
    );
    l10n.addListener(() => notifications++);
    addTearDown(l10n.dispose);
    expect(l10n.activeLocale, 'en');
    expect(loadedPaths, isEmpty);
    expect(l10n.t(L10nKey.appMetaSeparator), isNotEmpty);
    expect(kLazyLocaleAssets, containsAll(<String>['ar', 'vi']));
    expect(kLazyLocaleAssets, isNot(contains('en')));
    await l10n.ensureDesiredLocaleLoaded();
    expect(loadedPaths, isEmpty);
    expect(notifications, 0);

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
  });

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
      final enCat = BistreLocalizationController.embeddedEnglishCatalog;
      enCat.clearCache();
      expect(enCat.length, L10nKey.values.length);
      expect(enCat.cachedEntryCount, 0);
      final enCtrl = BistreLocalizationController();
      addTearDown(enCtrl.dispose);
      for (
        var i = 0;
        i < BistreLocaleCatalog.kMaxDecodedCacheEntries + 32;
        i++
      ) {
        enCtrl.t(L10nKey.values[i]);
      }
      expect(enCat.cachedEntryCount, greaterThan(0));
      expect(
        enCat.cachedEntryCount,
        lessThanOrEqualTo(BistreLocaleCatalog.kMaxDecodedCacheEntries),
      );
      enCtrl.clearDecodeCaches();
      expect(enCat.cachedEntryCount, 0);
      late BistreLocaleCatalog lazyCat;
      for (final code in kLazyLocaleAssets) {
        final cat = decodeLocaleCatalogBinGz(
          code,
          readLocaleAssetBytesForTest('assets/l10n/$code.bin.gz'),
        );
        expect(cat.length, L10nKey.values.length);
        expect(cat.cachedEntryCount, 0);
        lazyCat = cat;
      }

      // Bounded LRU decode cache stays capped and clears on idle.
      for (
        var i = 0;
        i < BistreLocaleCatalog.kMaxDecodedCacheEntries + 32;
        i++
      ) {
        lazyCat.lookup(L10nKey.values[i]);
      }
      expect(lazyCat.cachedEntryCount, greaterThan(0));
      expect(
        lazyCat.cachedEntryCount,
        lessThanOrEqualTo(BistreLocaleCatalog.kMaxDecodedCacheEntries),
      );
      lazyCat.clearCache();
      expect(lazyCat.cachedEntryCount, 0);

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
      expect(
        sparse.t(L10nKey.values.first),
        enCat.lookup(L10nKey.values.first),
      );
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
    'unified idle eviction clears icon picture cache immediately when idle',
    (tester) async {
      clearEngravedVectorPictureCache();
      await tester.pumpWidget(
        const Directionality(
          textDirection: TextDirection.ltr,
          child: Center(
            child: EngravedIcon(
              assetPath: 'assets/icons/bistre_icon.vec',
              semanticsLabel: 'Bistre',
              size: 20,
              color: Color(0xFF222222),
            ),
          ),
        ),
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
      expect(SchedulerBinding.instance.schedulerPhase, SchedulerPhase.idle);
      expect(EngravedIcon.pictureCacheLengthForTest, greaterThan(0));

      clearEngravedVectorPictureCache();
      MarkdownFolioView.evictForIdle();
      expect(EngravedIcon.pictureCacheLengthForTest, 0);
    },
  );

  testWidgets(
    'desktop post-boot compaction fires memory pressure, clears image cache, trims GPU cache, runs trailing reclaim without repaint, and restores GPU cap on interaction',
    (tester) async {
      IdleMemoryManager.instance.resetForTest();
      addTearDown(IdleMemoryManager.instance.resetForTest);
      clearEngravedVectorPictureCache();

      final img = await tester.runAsync(() async {
        final rec = ui.PictureRecorder();
        Canvas(rec).drawRect(
          const Rect.fromLTWH(0, 0, 4, 4),
          Paint()..color = const Color(0xFF000000),
        );
        final pic = rec.endRecording();
        final out = await pic.toImage(4, 4);
        pic.dispose();
        return out;
      });
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
      final completer = OneFrameImageStreamCompleter(
        Future<ImageInfo>.value(ImageInfo(image: img!)),
      );
      PaintingBinding.instance.imageCache.putIfAbsent(
        'post-boot-probe-image',
        () => completer,
      );
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      expect(PaintingBinding.instance.imageCache.currentSize, greaterThan(0));

      final order = <String>[];
      final maintenanceGate = Completer<void>();
      IdleMemoryManager.instance
        ..isAndroidOverride = false
        ..waitForAndroidMaintenanceOverride = () async {
          order.add('wait_maintenance_start');
          await maintenanceGate.future;
          order.add('wait_maintenance_done');
        }
        ..notifyMemoryPressureOverride = () {
          order.add('memory_pressure');
        }
        ..configureGpuCacheOverride =
            ({required bool lowMemory, required bool idle}) async {
              order.add(idle ? 'gpu_idle' : 'gpu_active');
            }
        ..trimHostMemoryOverride = () async {
          order.add('trim_host');
        };

      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.seedThread(title: 'Post-boot reclaim');
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      ctrl.lifecycleController.reclaimIdleMemoryOverride = () async {
        order.add('reclaim_engine');
      };
      await ctrl.lifecycleController.bootstrap(
        '/tmp/test',
        deferPostBoot: true,
      );
      await tester.pumpWidget(
        const Directionality(
          textDirection: TextDirection.ltr,
          child: Center(
            child: EngravedIcon(
              assetPath: 'assets/icons/bistre_icon.vec',
              semanticsLabel: 'Bistre',
              size: 20,
              color: Color(0xFF222222),
            ),
          ),
        ),
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(Duration.zero);
      await _drainMicrotasks();
      expect(EngravedIcon.pictureCacheLengthForTest, greaterThan(0));

      // Must wait for maintenance gate before compacting.
      expect(order, <String>['wait_maintenance_start']);

      maintenanceGate.complete();
      await _drainMicrotasks();
      await tester.pump();

      // Unified desktop post-boot compaction fires memoryPressure, clears imageCache,
      // trims Skia GPU cache to idle cap, and runs trailing reclaim without scheduling
      // a repaint frame while retaining mounted foreground vector icons.
      expect(order, <String>[
        'wait_maintenance_start',
        'wait_maintenance_done',
        'memory_pressure',
        'gpu_idle',
        'reclaim_engine',
        'trim_host',
        'reclaim_engine',
      ]);
      expect(PaintingBinding.instance.imageCache.currentSize, 0);
      expect(EngravedIcon.pictureCacheLengthForTest, greaterThan(0));
      expect(IdleMemoryManager.instance.isGpuIdleTrimmed, isTrue);

      IdleMemoryManager.instance.notifyUserInteraction();
      expect(IdleMemoryManager.instance.isGpuIdleTrimmed, isFalse);
      expect(order.last, 'gpu_active');

      // OS/engine memory-pressure callback must evict offscreen caches and reclaim SQLite
      // without re-invoking trimHostMemory (avoiding a notifyLowMemoryWarning loop).
      order.clear();
      ctrl.lifecycleController.evictIdleCaches(
        clearImageCache: true,
        trimGpuCache: true,
        trimHost: false,
      );
      await _drainMicrotasks();
      expect(order, <String>['gpu_idle', 'reclaim_engine']);
      expect(EngravedIcon.pictureCacheLengthForTest, greaterThan(0));
    },
  );

  testWidgets(
    'Android idle compaction skips Skia cache cap, avoids scheduleFrame, and runs final reclaim after trimHostMemory',
    (tester) async {
      IdleMemoryManager.instance.resetForTest();
      addTearDown(IdleMemoryManager.instance.resetForTest);

      final skiaCalls = <MethodCall>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.skia, (call) async {
        skiaCalls.add(call);
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.skia, null),
      );

      final order = <String>[];
      final trimGate = Completer<void>();
      IdleMemoryManager.instance
        ..isAndroidOverride = true
        ..notifyMemoryPressureOverride = () {
          order.add('memory_pressure');
        }
        ..trimHostMemoryOverride = () async {
          order.add('trim_host_start');
          await trimGate.future;
          order.add('trim_host_done');
        };

      expect(SchedulerBinding.instance.hasScheduledFrame, isFalse);
      final future = IdleMemoryManager.instance.runIdleCompaction(
        isActive: () => true,
        clearDartCaches: () => order.add('clear_dart'),
        reclaimEngineMemory: () async => order.add('reclaim_engine'),
        notifyMemoryPressure: true,
        trimGpuCache: true,
      );
      await _drainMicrotasks();

      // Final reclaim pass must wait for trimHostMemory to finish.
      expect(order, <String>[
        'clear_dart',
        'memory_pressure',
        'reclaim_engine',
        'trim_host_start',
      ]);
      expect(skiaCalls, isEmpty);
      expect(IdleMemoryManager.instance.isGpuIdleTrimmed, isFalse);

      trimGate.complete();
      await future;
      expect(order, <String>[
        'clear_dart',
        'memory_pressure',
        'reclaim_engine',
        'trim_host_start',
        'trim_host_done',
        'reclaim_engine',
      ]);
      expect(SchedulerBinding.instance.hasScheduledFrame, isFalse);
      expect(skiaCalls, isEmpty);
      expect(IdleMemoryManager.instance.isGpuIdleTrimmed, isFalse);
    },
  );

  testWidgets(
    'LazyFontGate defers JetBrainsMono and BistreArabicFallback until code or Arabic renders',
    (tester) async {
      LazyFontGate.mono.resetForTest();
      LazyFontGate.arabic.resetForTest();

      final initialProse = BistreTypography.bodyProse(const Color(0xFF000000));
      final initialCode = BistreTypography.codeBlock(const Color(0xFF000000));
      expect(
        initialProse.fontFamilyFallback,
        isNot(contains('BistreArabicFallback')),
      );
      expect(initialCode.fontFamily, isNull);
      expect(initialCode.fontFamilyFallback, isNot(contains('JetBrainsMono')));

      await tester.pumpWidget(
        const Directionality(
          textDirection: TextDirection.ltr,
          child: BistreTheme(
            data: BistreThemeData.warmSepia,
            child: InkText('Plain Latin prose only'),
          ),
        ),
      );
      expect(LazyFontGate.mono.isLoadRequested, isFalse);
      expect(LazyFontGate.arabic.isLoadRequested, isFalse);

      await tester.pumpWidget(
        const Directionality(
          textDirection: TextDirection.ltr,
          child: BistreTheme(
            data: BistreThemeData.warmSepia,
            child: Column(
              children: [
                InkText('const x = 1;', role: InkTextRole.codeBlock),
                InkText('مرحبا بالعالم'),
              ],
            ),
          ),
        ),
      );
      expect(LazyFontGate.mono.isLoadRequested, isTrue);
      expect(LazyFontGate.arabic.isLoadRequested, isTrue);
      await tester.runAsync(
        () => Future.wait(<Future<void>>[
          LazyFontGate.mono.ensureLoaded(),
          LazyFontGate.arabic.ensureLoaded(),
        ]),
      );
      await tester.pump();

      expect(LazyFontGate.mono.isLoaded, isTrue);
      expect(LazyFontGate.arabic.isLoaded, isTrue);
      expect(
        BistreTypography.bodyProse(const Color(0xFF000000)).fontFamilyFallback,
        contains('BistreArabicFallback'),
      );
      expect(
        BistreTypography.codeBlock(const Color(0xFF000000)).fontFamily,
        'JetBrainsMono',
      );
    },
  );

  testWidgets(
    'CodeBlockSurface defers LazyFontGate.mono and syntax highlighting until CodeHighlightGate releases',
    (tester) async {
      LazyFontGate.mono.resetForTest();
      CodeHighlightGate.deferForBoot();
      addTearDown(CodeHighlightGate.releaseAfterBoot);

      final l10n = BistreLocalizationController();
      addTearDown(l10n.dispose);

      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: BistreLocalizations(
            controller: l10n,
            child: BistreTheme(
              data: BistreThemeData.warmSepia,
              child: CodeBlockSurface(
                language: 'dart',
                code: 'final answer = 42;\n',
                onCopy: () {},
              ),
            ),
          ),
        ),
      );
      expect(LazyFontGate.mono.isLoadRequested, isFalse);

      CodeHighlightGate.releaseAfterBoot();
      await tester.pump();
      expect(LazyFontGate.mono.isLoadRequested, isTrue);
      await tester.runAsync(LazyFontGate.mono.ensureLoaded);
      await tester.pump();
    },
  );

  test('LazyFontGate.ensureLoaded after testWidgets completion resolves in real-async zone', () async {
    await LazyFontGate.mono.ensureLoaded();
    await LazyFontGate.arabic.ensureLoaded();
    expect(LazyFontGate.mono.isLoaded, isTrue);
    expect(LazyFontGate.arabic.isLoaded, isTrue);
  });

  test('MarkdownFrameCache.hydrateFromProjection serves pre-projected frames with zero FFI calls', () {
    MarkdownFrameCache.clear();
    // Encode a minimal v1 DisplayFrame with 1 paragraph block ("Hello world").
    final w = BinWriter()
      ..writeU8(1) // wire version
      ..writeU32(1) // schema_version
      ..writeU64(1) // frame_seq
      ..writeU8(0) // content_dir = Auto
      ..writeU32(1) // 1 block
      ..writeString('b:0') // block id
      ..writeU8(1) // block tag 1 = Paragraph
      ..writeU8(0) // dir = Auto
      ..writeString('Hello world') // plain
      ..writeU32(0); // 0 runs
    final proj = EngineRenderProjection(
      threadId: 't1',
      rows: <EngineRenderRow>[
        EngineRenderRow(
          key: 'r1',
          kind: 'assistant_turn',
          role: 'assistant',
          body: 'Hello **world**',
          displayFrameBin: w.takeBytes(),
        ),
      ],
    );
    MarkdownFrameCache.hydrateFromProjection(proj);
    expect(MarkdownFrameCache.debugEntries, 1);

    final resolved = MarkdownFrameCache.resolve('Hello **world**');
    expect(resolved.blocks, hasLength(1));
    expect(MarkdownFrameCache.debugFfiProjectionCount, 0);
  });

  test('BoundedByteLruCache enforces per-cache and global transient budgets while sparing retained caches', () {
    final mgr = IdleMemoryManager.instance;
    mgr.resetForTest();
    mgr.clearTransientCaches();
    mgr.transientPoolMaxBytesOverride = 500;

    final evictedA = <String>[];
    final cacheA = BoundedByteLruCache<String, String>(
      name: 'test_transient_a',
      maxEntries: 3,
      maxBytes: 400,
      onEvict: evictedA.add,
    );
    final cacheB = BoundedByteLruCache<String, String>(
      name: 'test_transient_b',
      maxEntries: 3,
      maxBytes: 400,
    );
    final retained = BoundedByteLruCache<String, String>(
      name: 'test_retained_ui',
      maxEntries: 4,
      maxBytes: 400,
      evictOnIdle: false,
    );
    addTearDown(() {
      cacheA.clear();
      cacheB.clear();
      retained.clear();
      mgr.unregisterCacheForTest(cacheA);
      mgr.unregisterCacheForTest(cacheB);
      mgr.unregisterCacheForTest(retained);
      mgr.resetForTest();
    });

    expect(retained.put('icon1', 'vec1', bytes: 200), isTrue);
    expect(cacheA.put('a1', 'v1', bytes: 150), isTrue);
    expect(cacheA.put('a2', 'v2', bytes: 150), isTrue);
    // Promote a1 so a2 becomes the oldest entry in cacheA.
    expect(cacheA.get('a1'), 'v1');
    // Oversized entry is rejected without evicting existing entries.
    expect(cacheA.put('huge', 'vhuge', bytes: 450), isFalse);
    expect(cacheA.length, 2);

    // Inserting 300 bytes into cacheB exceeds the 500-byte global transient pool
    // and must evict the oldest entry from cacheA (a2), never retained.
    expect(cacheB.put('b1', 'vb1', bytes: 300), isTrue);
    expect(evictedA, <String>['v2']);
    expect(cacheA.peek('a1'), 'v1');
    expect(cacheB.peek('b1'), 'vb1');
    expect(mgr.transientCacheBytes, lessThanOrEqualTo(500));
    expect(retained.peek('icon1'), 'vec1');

    mgr.clearTransientCaches();
    expect(cacheA.length, 0);
    expect(cacheB.length, 0);
    expect(mgr.transientCacheBytes, 0);
    expect(retained.peek('icon1'), 'vec1');
  });

  test('IdleMemoryManager.runIdleCompaction evicts unified transient Dart caches and supports clean re-population', () async {
    final mgr = IdleMemoryManager.instance;
    mgr.resetForTest();
    addTearDown(() {
      mgr.resetForTest();
      MarkdownFrameCache.clear();
      clearSyntaxHighlightCaches();
      clearTimelineMemoCaches();
    });
    MarkdownFrameCache.clear();
    clearSyntaxHighlightCaches();
    clearTimelineMemoCaches();

    MarkdownFrameCache.resolve('# Title\n\nParagraph text.');
    highlightCodeSpans(
      'fn main() { let x = 1; }',
      BistreThemeData.warmSepia,
      language: 'rust',
    );
    memoizedDecodeToolArgs('call-1', '{"path":"lib/main.dart"}');
    memoizedDiffFrame('call-2', '@@ -1,1 +1,1 @@\n-old\n+new\n');

    expect(MarkdownFrameCache.debugEntries, greaterThan(0));
    expect(debugCodeSpanCacheEntries, greaterThan(0));
    expect(debugTimelineMemoEntries, greaterThan(0));
    expect(debugTimelineMemoBytes, greaterThan(0));
    expect(mgr.transientCacheBytes, greaterThan(0));

    await mgr.runIdleCompaction(
      isActive: () => true,
      clearDartCaches: () {},
      reclaimEngineMemory: () async {},
      trimHost: false,
    );

    expect(MarkdownFrameCache.debugEntries, 0);
    expect(MarkdownFrameCache.debugBytes, 0);
    expect(debugCodeSpanCacheEntries, 0);
    expect(debugCodeSpanCacheBytes, 0);
    expect(debugTimelineMemoEntries, 0);
    expect(debugTimelineMemoBytes, 0);
    expect(mgr.transientCacheBytes, 0);

    // Re-population after idle eviction works cleanly and caches again.
    final frame = MarkdownFrameCache.resolve('# Title\n\nParagraph text.');
    final span = highlightCodeSpans(
      'fn main() { let x = 1; }',
      BistreThemeData.warmSepia,
      language: 'rust',
    );
    final args = memoizedDecodeToolArgs('call-1', '{"path":"lib/main.dart"}');
    expect(frame.blocks, isNotEmpty);
    expect(span.toPlainText(), 'fn main() { let x = 1; }');
    expect(args['path'], 'lib/main.dart');
    expect(MarkdownFrameCache.debugEntries, 1);
    expect(debugCodeSpanCacheEntries, 1);
    expect(debugTimelineMemoEntries, 1);
  });

  testWidgets(
    'IdleMemoryManager.runIdleCompaction disposes unmounted EngravedIcon pictures while retaining mounted foreground pictures',
    (tester) async {
      final mgr = IdleMemoryManager.instance;
      mgr.resetForTest();
      clearEngravedVectorPictureCache();
      MarkdownFrameCache.clear();
      clearSyntaxHighlightCaches();
      addTearDown(() {
        mgr.resetForTest();
        MarkdownFrameCache.clear();
        clearSyntaxHighlightCaches();
      });

      const mountedPath = 'assets/icons/bistre_icon.vec';
      const unmountedPath = 'assets/icons/ui/settings.vec';

      await tester.pumpWidget(
        const Directionality(
          textDirection: TextDirection.ltr,
          child: Row(
            children: <Widget>[
              EngravedIcon(
                assetPath: mountedPath,
                semanticsLabel: 'Bistre',
                size: 20,
                color: Color(0xFF222222),
              ),
              EngravedIcon(
                assetPath: unmountedPath,
                semanticsLabel: 'Settings',
                size: 20,
                color: Color(0xFF222222),
              ),
            ],
          ),
        ),
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
      expect(EngravedIcon.pictureCacheLengthForTest, 2);
      expect(EngravedIcon.cachedPicture(mountedPath), isNotNull);
      expect(EngravedIcon.cachedPicture(unmountedPath), isNotNull);

      // Unmount the second icon while keeping the foreground icon mounted.
      await tester.pumpWidget(
        const Directionality(
          textDirection: TextDirection.ltr,
          child: Center(
            child: EngravedIcon(
              assetPath: mountedPath,
              semanticsLabel: 'Bistre',
              size: 20,
              color: Color(0xFF222222),
            ),
          ),
        ),
      );
      await tester.pump();

      MarkdownFrameCache.resolve('# Active\n\nTransient frame.');
      highlightCodeSpans('let y = 2;', BistreThemeData.warmSepia);
      expect(mgr.retainedCacheBytes, greaterThan(0));
      expect(mgr.transientCacheBytes, greaterThan(0));

      await mgr.runIdleCompaction(
        isActive: () => true,
        clearDartCaches: () {},
        reclaimEngineMemory: () async {},
        trimHost: false,
      );
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(MarkdownFrameCache.debugEntries, 0);
      expect(debugCodeSpanCacheEntries, 0);
      expect(mgr.transientCacheBytes, 0);
      expect(EngravedIcon.pictureCacheLengthForTest, 1);
      expect(EngravedIcon.cachedPicture(mountedPath), isNotNull);
      expect(EngravedIcon.cachedPicture(unmountedPath), isNull);
      expect(mgr.retainedCacheBytes, greaterThan(0));
    },
  );

  test('tightened desktop image, GPU, and transient Dart cache caps stay within Phase 4 budgets', () {
    expect(kDesktopImageCacheMaxCount, lessThanOrEqualTo(24));
    expect(kDesktopImageCacheMaxBytes, lessThanOrEqualTo(4 * 1024 * 1024));
    expect(kGpuResourceCacheNormalBytes, lessThanOrEqualTo(10 * 1024 * 1024));
    expect(kGpuResourceCacheLowMemoryBytes, lessThanOrEqualTo(8 * 1024 * 1024));
    expect(kGpuResourceCacheIdleBytes, lessThanOrEqualTo(1024 * 1024));
    expect(kTransientCachePoolMaxBytes, lessThanOrEqualTo(512 * 1024));
    expect(MarkdownFrameCache.kMaxCacheBytes, lessThanOrEqualTo(256 * 1024));
    expect(kMaxCodeSpanCacheBytes, lessThanOrEqualTo(256 * 1024));
  });

  testWidgets(
    'deferPostBoot defers subscribeEvents, crash cleanup, and HostHandoffController past ready paint',
    (tester) async {
      final tempDir = Directory.systemTemp.createTempSync(
        'bistre_defer_critical_path_',
      );
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });
      CrashRecorder.recordStartupCrashSync(tempDir.path);
      final marker = File('${tempDir.path}/.startup_crashes');
      expect(marker.existsSync(), isTrue);

      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.seedThread(title: 'Boot Fast');
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });

      var readyPainted = false;
      await ctrl.lifecycleController.bootstrap(
        tempDir.path,
        deferPostBoot: true,
        onReadyPainted: () => readyPainted = true,
      );

      expect(ctrl.bootState, BootState.ready);
      expect(ctrl.safeMode, isFalse);
      expect(readyPainted, isFalse);
      expect(gw.callsTo('subscribeEvents'), isEmpty);
      expect(
        ctrl.instantiatedControllers.contains('engineEventController'),
        isFalse,
      );
      expect(
        ctrl.instantiatedControllers.contains('hostHandoffController'),
        isFalse,
      );
      expect(marker.existsSync(), isTrue);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 50));

      expect(readyPainted, isTrue);
      expect(gw.callsTo('subscribeEvents'), hasLength(1));
      expect(
        ctrl.instantiatedControllers.contains('hostHandoffController'),
        isFalse,
      );
      expect(marker.existsSync(), isFalse);
    },
  );
}
