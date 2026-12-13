import 'package:bistre_app/core/cache/adaptive_thread_window_loader.dart';
import 'package:bistre_app/core/cache/unified_mobile_cache_manager.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('AE-4 UnifiedMobileCacheManager', () {
    test(
      'enforces 24 MiB / 8 MiB / 2 MiB pressure budgets and calls onEvict',
      () {
        final cache = UnifiedMobileCacheManager(
          normalBudgetBytes: 1024,
          pressureL1BudgetBytes: 512,
          pressureL2BudgetBytes: 256,
        );
        var evictedCount = 0;

        // Tail window has highest weight (1048576.0) so it survives eviction over toolActivities (0.02).
        expect(
          cache.put<String>(
            CachePool.threadTailWindows,
            'tail:active',
            'tail-data',
            sizeBytes: 200,
            recomputeCostMs: 12.0,
            tsMs: 10.0,
            isActiveThread: true,
          ),
          isTrue,
        );
        for (var i = 0; i < 4; i++) {
          expect(
            cache.put<String>(
              CachePool.toolActivities,
              'tool:$i',
              'payload-$i',
              sizeBytes: 200,
              recomputeCostMs: 0.5,
              tsMs: 20.0 + i,
              onEvict: () => evictedCount++,
            ),
            isTrue,
          );
        }
        expect(cache.totalBytes, lessThanOrEqualTo(1024));

        cache.onMemoryPressure(1, 500.0);
        expect(cache.currentBudget, 512);
        expect(cache.totalBytes, lessThanOrEqualTo(512));
        expect(evictedCount, greaterThanOrEqualTo(2));

        cache.onMemoryPressure(2, 600.0);
        expect(cache.currentBudget, 256);
        expect(cache.totalBytes, lessThanOrEqualTo(256));
        expect(
          cache.get<String>(CachePool.threadTailWindows, 'tail:active', 610.0),
          'tail-data',
        );

        // Cooldown prevents premature budget restore before 30 s.
        cache.resetMemoryPressureIfCooled(10000.0);
        expect(cache.currentBudget, 256);
        cache.resetMemoryPressureIfCooled(31000.0);
        expect(cache.currentBudget, 1024);
      },
    );

    test('rejects oversized entries without corrupting totalBytes', () {
      final cache = UnifiedMobileCacheManager(normalBudgetBytes: 128);
      final admitted = cache.put<String>(
        CachePool.gpuPictureCache,
        'huge',
        'blob',
        sizeBytes: 512,
        recomputeCostMs: 8.0,
        tsMs: 1.0,
      );
      expect(admitted, isFalse);
      expect(cache.totalBytes, 0);
    });
  });

  group('AE-4 AdaptiveThreadWindowLoader', () {
    test(
      'invalidates cached tail on revision bump and adapts scroll prefetch',
      () {
        final cache = UnifiedMobileCacheManager();
        final loader = AdaptiveThreadWindowLoader();

        cache.put<List<String>>(
          CachePool.threadTailWindows,
          'tail:t1',
          const ['m1', 'm2'],
          sizeBytes: 128,
          recomputeCostMs: 15.0,
          tsMs: 1.0,
          isActiveThread: true,
        );

        final hit = loader.planThreadSwitch(
          threadId: 't1',
          totalNodes: 200,
          viewportNodes: 24,
          revision: 1,
          cache: cache,
          tsMs: 2.0,
        );
        expect(hit.useCachedTail, isTrue);
        expect(hit.initialWindowNodes, 24);

        final miss = loader.planThreadSwitch(
          threadId: 't1',
          totalNodes: 201,
          viewportNodes: 24,
          revision: 2,
          cache: cache,
          tsMs: 3.0,
        );
        expect(miss.useCachedTail, isFalse);
        expect(miss.cachedTail, isNull);

        // High-velocity upward scroll with low headroom triggers prefetch.
        final prefetch = loader.planScrollPrefetch(
          totalNodes: 200,
          loadedNodes: 30,
          viewportTopOffset: 25,
          scrollVelocityNodesPerSec: 400.0,
        );
        expect(prefetch, greaterThanOrEqualTo(6));

        // Production emergency sync fallback uses 6-node batch (never 1-row FFI cascade).
        expect(
          loader.fallbackSyncPageNodes(totalNodes: 200, loadedNodes: 30),
          AdaptiveThreadWindowLoader.kProductionEmergencySyncBatch,
        );
        expect(
          loader.fallbackSyncPageNodes(totalNodes: 33, loadedNodes: 30),
          3,
        );
      },
    );
  });
}
