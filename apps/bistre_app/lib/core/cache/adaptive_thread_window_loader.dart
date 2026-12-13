import 'dart:math' as math;

import 'unified_mobile_cache_manager.dart';

class ThreadSwitchPlan {
  const ThreadSwitchPlan({
    required this.useCachedTail,
    required this.cacheKey,
    required this.cachedTail,
    required this.initialWindowNodes,
    required this.cacheTailNodes,
    required this.hydratePageNodes,
    required this.hydrateDelayMs,
  });

  final bool useCachedTail;
  final String cacheKey;
  final Object? cachedTail;
  final int initialWindowNodes;
  final int cacheTailNodes;
  final int hydratePageNodes;
  final double hydrateDelayMs;
}

/// Revision-tracked velocity-adaptive 120 Hz thread-window paging controller.
class AdaptiveThreadWindowLoader {
  final Map<String, int> _knownRevisions = <String, int>{};

  /// Production SQLite/FFI emergency synchronous batch size (6 nodes, < 2.5 ms).
  static const int kProductionEmergencySyncBatch = 6;

  ThreadSwitchPlan planThreadSwitch({
    required String threadId,
    required int totalNodes,
    required int viewportNodes,
    required int revision,
    required UnifiedMobileCacheManager cache,
    required double tsMs,
  }) {
    final cacheKey = 'tail:$threadId';
    final prevRev = _knownRevisions[threadId];
    if (prevRev != null && prevRev != revision) {
      cache.invalidate(CachePool.threadTailWindows, cacheKey);
    }
    _knownRevisions[threadId] = revision;

    final targetTail = math.min<int>(totalNodes, viewportNodes);
    final cachedTail = cache.get<Object>(
      CachePool.threadTailWindows,
      cacheKey,
      tsMs,
    );

    return ThreadSwitchPlan(
      useCachedTail: cachedTail != null,
      cacheKey: cacheKey,
      cachedTail: cachedTail,
      initialWindowNodes: targetTail,
      cacheTailNodes: targetTail,
      hydratePageNodes: 0,
      hydrateDelayMs: 500.0,
    );
  }

  /// Velocity-adaptive upward-scroll prefetch trigger and batch size.
  int planScrollPrefetch({
    required int totalNodes,
    required int loadedNodes,
    required int viewportTopOffset,
    required double scrollVelocityNodesPerSec,
  }) {
    final remaining = totalNodes - loadedNodes;
    if (remaining <= 0 || scrollVelocityNodesPerSec <= 0.0) return 0;

    final headroom = math.max<int>(0, loadedNodes - viewportTopOffset);
    final v = scrollVelocityNodesPerSec;
    if (headroom > (v * 0.28).toInt() + 16) return 0;

    return math.min<int>(remaining, math.max<int>(6, (v * 0.0155).toInt() + 4));
  }

  /// Production-adapted emergency sync fallback (6 nodes per FFI call).
  int fallbackSyncPageNodes({
    required int totalNodes,
    required int loadedNodes,
  }) {
    final remaining = math.max<int>(0, totalNodes - loadedNodes);
    return math.min<int>(remaining, kProductionEmergencySyncBatch);
  }

  /// Invalidates cached tail whenever a background stream commits or mutates a thread.
  void onThreadUpdated(
    String threadId,
    int newRevision,
    UnifiedMobileCacheManager cache,
  ) {
    _knownRevisions[threadId] = newRevision;
    cache.invalidate(CachePool.threadTailWindows, 'tail:$threadId');
  }

  /// Bumps revision, invalidates any stale tail, and caches the new immutable tail window.
  void cacheActiveThreadTail<T extends Object>({
    required String threadId,
    required List<T> nodes,
    required int viewportNodes,
    required UnifiedMobileCacheManager cache,
  }) {
    final nextRev = (_knownRevisions[threadId] ?? 0) + 1;
    onThreadUpdated(threadId, nextRev, cache);
    final nowMs = DateTime.now().millisecondsSinceEpoch.toDouble();
    final plan = planThreadSwitch(
      threadId: threadId,
      totalNodes: nodes.length,
      viewportNodes: viewportNodes,
      revision: nextRev,
      cache: cache,
      tsMs: nowMs,
    );
    cache.put<List<T>>(
      CachePool.threadTailWindows,
      plan.cacheKey,
      List<T>.unmodifiable(nodes),
      sizeBytes: nodes.length * 512 + 64,
      recomputeCostMs: 12.0,
      tsMs: nowMs,
      isActiveThread: true,
    );
  }
}
