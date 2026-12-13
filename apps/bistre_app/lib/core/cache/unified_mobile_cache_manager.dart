import 'dart:collection';
import 'dart:math' as math;

enum CachePool {
  threadTailWindows('thread_tail_windows', 1048576.0),
  gpuPictureCache('gpu_picture_cache', 360.0),
  markdownMemos('markdown_memos', 72.0),
  toolActivities('tool_activities', 0.02);

  const CachePool(this.id, this.baseWeight);
  final String id;
  final double baseWeight;
}

class _CacheEntry {
  _CacheEntry({
    required this.pool,
    required this.key,
    required this.value,
    required this.sizeBytes,
    required this.recomputeCostMs,
    required this.hits,
    required this.activeTs,
    required this.score,
    this.onEvict,
  });

  final CachePool pool;
  final String key;
  Object value;
  int sizeBytes;
  double recomputeCostMs;
  int hits;
  double activeTs;
  double score;
  void Function()? onEvict;
}

class _HeapItem {
  _HeapItem(this.score, this.compositeKey);
  final double score;
  final String compositeKey;
}

/// Unified 24 MiB mobile cache manager with value-density eviction, ghost hits,
/// and deterministic resource disposal callbacks (`onEvict`).
class UnifiedMobileCacheManager {
  UnifiedMobileCacheManager({
    this.normalBudgetBytes = 24 * 1024 * 1024,
    this.pressureL1BudgetBytes = 8 * 1024 * 1024,
    this.pressureL2BudgetBytes = 2 * 1024 * 1024,
  });

  /// Shared app-wide cache instance connected to system memory-pressure hooks.
  static final UnifiedMobileCacheManager instance = UnifiedMobileCacheManager();

  static const int kMaxGhostHits = 24576;
  static const int kMaxHitsCap = 256;
  static const double kRebuildIntervalMs = 120.0;

  final int normalBudgetBytes;
  final int pressureL1BudgetBytes;
  final int pressureL2BudgetBytes;

  int _pressureLevel = 0;
  int _totalBytes = 0;
  double _lastTs = 0.0;
  double _lastRebuildTs = 0.0;
  double _lastPressureTs = -1e9;

  final Map<String, _CacheEntry> _entries = <String, _CacheEntry>{};
  final LinkedHashMap<String, int> _ghostHits = LinkedHashMap<String, int>();
  final List<_HeapItem> _heap = <_HeapItem>[];

  int get totalBytes => _totalBytes;
  int get pressureLevel => _pressureLevel;
  int get currentBudget => _pressureLevel >= 2
      ? pressureL2BudgetBytes
      : (_pressureLevel == 1 ? pressureL1BudgetBytes : normalBudgetBytes);

  static String _pk(CachePool pool, String key) => '${pool.id}\u0000$key';

  double _computePriority(
    CachePool pool,
    int sizeBytes,
    double recomputeCostMs,
    int hits,
    double activeTs,
  ) {
    var pw = pool.baseWeight;
    if (activeTs > 0.0) {
      final age = math.max(0.0, _lastTs - activeTs);
      final decay = 1.0 / (1.0 + age * 0.0025);
      if (pool == CachePool.toolActivities) {
        pw += 2.4e4 * (decay * decay * decay);
      } else {
        pw = pw * (1.0 + 8.0 * decay) + 3.5e6 * (decay * decay);
      }
    }
    final freqBoost = hits * hits * (1.0 + 0.3 * hits);
    final cost = math.max(recomputeCostMs, 0.05);
    final denom = math.pow(math.max(sizeBytes, 16), 1.08);
    return (cost * pw * freqBoost) / denom;
  }

  void _heapPush(_HeapItem item) {
    _heap.add(item);
    var i = _heap.length - 1;
    while (i > 0) {
      final parent = (i - 1) >> 1;
      if (_heap[parent].score <= _heap[i].score) break;
      final tmp = _heap[parent];
      _heap[parent] = _heap[i];
      _heap[i] = tmp;
      i = parent;
    }
  }

  _HeapItem _heapPop() {
    final top = _heap.first;
    final last = _heap.removeLast();
    if (_heap.isNotEmpty) {
      _heap[0] = last;
      _siftDown(0);
    }
    return top;
  }

  void _siftDown(int i) {
    final n = _heap.length;
    while (true) {
      var smallest = i;
      final l = (i << 1) + 1;
      final r = l + 1;
      if (l < n && _heap[l].score < _heap[smallest].score) smallest = l;
      if (r < n && _heap[r].score < _heap[smallest].score) smallest = r;
      if (smallest == i) break;
      final tmp = _heap[i];
      _heap[i] = _heap[smallest];
      _heap[smallest] = tmp;
      i = smallest;
    }
  }

  void _rebuildHeap() {
    _lastRebuildTs = _lastTs;
    _heap.clear();
    _entries.forEach((pk, ent) {
      final s = _computePriority(
        ent.pool,
        ent.sizeBytes,
        ent.recomputeCostMs,
        ent.hits,
        ent.activeTs,
      );
      ent.score = s;
      _heap.add(_HeapItem(s, pk));
    });
    for (var i = (_heap.length >> 1) - 1; i >= 0; i--) {
      _siftDown(i);
    }
  }

  void _evictToBudget(int targetBudget, {bool forceRebuild = false}) {
    if (forceRebuild || (_lastTs - _lastRebuildTs >= kRebuildIntervalMs)) {
      _rebuildHeap();
    }
    while (_totalBytes > targetBudget && _entries.isNotEmpty) {
      if (_heap.isEmpty) _rebuildHeap();
      final item = _heapPop();
      final ent = _entries[item.compositeKey];
      if (ent == null) continue;
      if (ent.score != item.score) {
        _heapPush(_HeapItem(ent.score, item.compositeKey));
        continue;
      }
      _totalBytes -= ent.sizeBytes;
      if (_ghostHits.length >= kMaxGhostHits) {
        _ghostHits.remove(_ghostHits.keys.first);
      }
      _ghostHits[item.compositeKey] = ent.hits;
      _entries.remove(item.compositeKey);
      ent.onEvict?.call();
    }
  }

  /// Returns `true` if admitted into the cache, `false` if rejected (e.g., larger than current budget).
  bool put<T extends Object>(
    CachePool pool,
    String key,
    T value, {
    required int sizeBytes,
    required double recomputeCostMs,
    required double tsMs,
    bool isActiveThread = false,
    void Function()? onEvict,
  }) {
    if (tsMs > _lastTs) _lastTs = tsMs;
    if (sizeBytes <= 0) return false;
    final budget = currentBudget;
    if (sizeBytes > budget) {
      invalidate(pool, key);
      return false;
    }
    final pk = _pk(pool, key);
    final old = _entries[pk];
    var hits = 1;
    var activeTs = isActiveThread ? _lastTs : 0.0;
    if (old != null) {
      _totalBytes -= old.sizeBytes;
      hits = math.min<int>(old.hits + 1, kMaxHitsCap);
      if (!isActiveThread) activeTs = old.activeTs;
      if (!identical(old.value, value)) old.onEvict?.call();
    } else if (_ghostHits.containsKey(pk)) {
      final prevGhost = _ghostHits.remove(pk)!;
      hits = math.min<int>(prevGhost + 2, kMaxHitsCap);
    }
    final score = _computePriority(
      pool,
      sizeBytes,
      recomputeCostMs,
      hits,
      activeTs,
    );
    _entries[pk] = _CacheEntry(
      pool: pool,
      key: key,
      value: value,
      sizeBytes: sizeBytes,
      recomputeCostMs: recomputeCostMs,
      hits: hits,
      activeTs: activeTs,
      score: score,
      onEvict: onEvict,
    );
    _totalBytes += sizeBytes;
    _heapPush(_HeapItem(score, pk));
    if (_totalBytes > budget) _evictToBudget(budget);
    return true;
  }

  T? get<T extends Object>(CachePool pool, String key, double tsMs) {
    if (tsMs > _lastTs) _lastTs = tsMs;
    final ent = _entries[_pk(pool, key)];
    if (ent == null) return null;
    ent.hits = math.min<int>(ent.hits + 1, kMaxHitsCap);
    ent.activeTs = _lastTs;
    ent.score = _computePriority(
      pool,
      ent.sizeBytes,
      ent.recomputeCostMs,
      ent.hits,
      ent.activeTs,
    );
    return ent.value as T;
  }

  void invalidate(CachePool pool, String key) {
    final pk = _pk(pool, key);
    _ghostHits.remove(pk);
    final ent = _entries.remove(pk);
    if (ent != null) {
      _totalBytes = math.max<int>(0, _totalBytes - ent.sizeBytes);
      ent.onEvict?.call();
    }
  }

  void onMemoryPressure(int level, double tsMs) {
    if (tsMs > _lastTs) _lastTs = tsMs;
    _pressureLevel = level;
    _lastPressureTs = _lastTs;
    final budget = currentBudget;
    if (_totalBytes > budget) {
      _evictToBudget(budget, forceRebuild: true);
    }
  }

  /// Restores the normal `24 MiB` budget once at least `30 s` have elapsed since pressure.
  void resetMemoryPressureIfCooled(double tsMs) {
    if (tsMs > _lastTs) _lastTs = tsMs;
    if (_pressureLevel != 0 && (_lastTs - _lastPressureTs) >= 30000.0) {
      _pressureLevel = 0;
    }
  }

  /// Forces immediate restoration of the normal `24 MiB` budget.
  void resetMemoryPressure(double tsMs) {
    if (tsMs > _lastTs) _lastTs = tsMs;
    if (_pressureLevel != 0) _pressureLevel = 0;
  }
}
