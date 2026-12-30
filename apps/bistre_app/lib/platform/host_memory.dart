import 'dart:async';
import 'dart:collection' show LinkedHashMap;
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:flutter/scheduler.dart' show SchedulerBinding, SchedulerPhase;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show PaintingBinding, WidgetsBinding;

import 'host_bridge.dart';
import 'host_channel.dart';
import 'target_platform.dart';

/// Hosts with less physical memory than this run in low-memory mode (Spec 11 §3).
const int kLowMemoryThresholdBytes = 4 * 1024 * 1024 * 1024;

/// Decoded image cache bounds tuned per platform and host memory tier.
const int kDesktopImageCacheMaxCount = 24;
const int kDesktopImageCacheMaxBytes = 4 * 1024 * 1024;
const int kAndroidImageCacheMaxCount = 16;
const int kAndroidImageCacheMaxBytes = 4 * 1024 * 1024;
const int kAndroidLowMemoryImageCacheMaxCount = 8;
const int kAndroidLowMemoryImageCacheMaxBytes = 2 * 1024 * 1024;

/// Global byte ceiling across all registered transient Dart caches (`evictOnIdle == true`).
const int kTransientCachePoolMaxBytes = 512 * 1024;

/// Configures `PaintingBinding.instance.imageCache` caps for the current host tier.
/// Android uses tighter bounds (4 MiB normal, 2 MiB low-RAM) to keep idle PSS lean.
void configureImageCacheCap({
  required bool lowMemory,
  bool? isAndroidOverride,
}) {
  final isAndroid =
      !kExcludeAndroidHost && (isAndroidOverride ?? kTargetIsAndroid);
  final (int maxCount, int maxBytes) = switch ((isAndroid, lowMemory)) {
    (true, true) => (
      kAndroidLowMemoryImageCacheMaxCount,
      kAndroidLowMemoryImageCacheMaxBytes,
    ),
    (true, false) => (kAndroidImageCacheMaxCount, kAndroidImageCacheMaxBytes),
    (false, true) => (kAndroidImageCacheMaxCount, kAndroidImageCacheMaxBytes),
    (false, false) => (kDesktopImageCacheMaxCount, kDesktopImageCacheMaxBytes),
  };
  PaintingBinding.instance.imageCache
    ..maximumSize = maxCount
    ..maximumSizeBytes = maxBytes;
}

/// GPU resource cache caps tuned to host memory and activity:
/// 10 MiB active on normal hosts, 8 MiB active on `< 4 GiB` hosts, and 1 MiB while idle.
const int kGpuResourceCacheNormalBytes = 10 * 1024 * 1024;
const int kGpuResourceCacheLowMemoryBytes = 8 * 1024 * 1024;
const int kGpuResourceCacheIdleBytes = 1024 * 1024;

/// Read-only and eviction handle for a bounded cache registered with [IdleMemoryManager].
abstract interface class ManagedMemoryCache {
  String get name;
  int get maxEntries;
  int get maxBytes;
  int get length;
  int get currentBytes;
  bool get evictOnIdle;
  bool evictOldest();
  void clear();
}

/// Byte- and entry-bounded LRU cache registered with [IdleMemoryManager].
///
/// Caches with `evictOnIdle: true` share [kTransientCachePoolMaxBytes] and are
/// evicted during idle compaction. Caches with `evictOnIdle: false` (such as
/// visible foreground vector pictures) enforce their own bounds without being
/// evicted by idle compaction or cross-cache transient pressure.
final class BoundedByteLruCache<K, V> implements ManagedMemoryCache {
  BoundedByteLruCache({
    required this.name,
    required this.maxEntries,
    required this.maxBytes,
    this.evictOnIdle = true,
    void Function(V value)? onEvict,
    VoidCallback? onClear,
    IdleMemoryManager? coordinator,
  }) : _onEvict = onEvict,
       _onClear = onClear,
       _coordinator = coordinator ?? IdleMemoryManager.instance {
    _coordinator._registerCache(this);
  }

  @override
  final String name;
  @override
  final int maxEntries;
  @override
  final int maxBytes;
  @override
  final bool evictOnIdle;

  final void Function(V value)? _onEvict;
  final VoidCallback? _onClear;
  final IdleMemoryManager _coordinator;
  final LinkedHashMap<K, ({V value, int bytes})> _entries =
      LinkedHashMap<K, ({V value, int bytes})>();
  int _currentBytes = 0;

  @override
  int get length => _entries.length;

  @override
  int get currentBytes => _currentBytes;

  bool get isEmpty => _entries.isEmpty;

  bool containsKey(K key) => _entries.containsKey(key);

  /// Returns the cached value without altering LRU order.
  V? peek(K key) => _entries[key]?.value;

  /// Returns the cached value and promotes [key] to most-recently used.
  V? get(K key) {
    final entry = _entries.remove(key);
    if (entry == null) return null;
    _entries[key] = entry;
    return entry.value;
  }

  /// Inserts or updates [key] with estimated weight [bytes].
  /// Returns `false` if [bytes] exceeds this cache's cap or the global pool cap.
  bool put(K key, V value, {required int bytes}) {
    final weight = bytes < 0 ? 0 : bytes;
    if (maxEntries <= 0 || weight > maxBytes) return false;
    if (evictOnIdle && weight > _coordinator.effectiveTransientPoolMaxBytes) {
      return false;
    }

    final existing = _entries.remove(key);
    if (existing != null) {
      _currentBytes -= existing.bytes;
      if (!identical(existing.value, value)) {
        _onEvict?.call(existing.value);
      }
    }

    while (_entries.isNotEmpty &&
        (_entries.length >= maxEntries || _currentBytes + weight > maxBytes)) {
      evictOldest();
    }

    if (evictOnIdle && !_coordinator._enforceTransientPoolBudget(weight)) {
      return false;
    }

    _entries[key] = (value: value, bytes: weight);
    _currentBytes += weight;
    return true;
  }

  @override
  bool evictOldest() {
    if (_entries.isEmpty) return false;
    final evicted = _entries.remove(_entries.keys.first);
    if (evicted == null) return false;
    _currentBytes -= evicted.bytes;
    _onEvict?.call(evicted.value);
    return true;
  }

  /// Removes all entries matching [test], updating byte accounting and
  /// invoking [_onEvict] for each removed value.
  int removeWhere(bool Function(K key) test) {
    if (_entries.isEmpty) return 0;
    final doomedKeys = <K>[
      for (final key in _entries.keys)
        if (test(key)) key,
    ];
    if (doomedKeys.isEmpty) return 0;
    final onEvict = _onEvict;
    for (final key in doomedKeys) {
      final removed = _entries.remove(key);
      if (removed == null) continue;
      _currentBytes -= removed.bytes;
      onEvict?.call(removed.value);
    }
    return doomedKeys.length;
  }

  @override
  void clear() {
    if (_entries.isNotEmpty) {
      final onEvict = _onEvict;
      final doomed = onEvict == null
          ? null
          : <V>[for (final entry in _entries.values) entry.value];
      _entries.clear();
      _currentBytes = 0;
      if (onEvict != null && doomed != null) {
        for (final value in doomed) {
          onEvict(value);
        }
      }
    }
    _onClear?.call();
  }
}

/// Streaming redraw interval in low-memory mode (30 fps).
const Duration kLowMemoryFrameInterval = Duration(milliseconds: 33);

/// Caps Flutter's Skia GPU resource cache (`SystemChannels.skia`,
/// `Skia.setResourceCacheMaxBytes`) on desktop hosts.
/// Skipped on Android because Android runs Impeller OpenGLES and ignores Skia cache caps.
Future<void> configureGpuResourceCacheCap({
  required bool lowMemory,
  bool idle = false,
  bool? isAndroidOverride,
}) async {
  final isAndroid =
      !kExcludeAndroidHost && (isAndroidOverride ?? kTargetIsAndroid);
  if (isAndroid) return;
  final bytes = idle
      ? kGpuResourceCacheIdleBytes
      : (lowMemory
            ? kGpuResourceCacheLowMemoryBytes
            : kGpuResourceCacheNormalBytes);
  await invokeHostChannel<void>(
    SystemChannels.skia,
    'Skia.setResourceCacheMaxBytes',
    null,
    args: bytes,
  );
}

/// Coordinates post-settle idle compaction across Dart caches, Flutter/Dart memory
/// pressure, Skia resource cache cap reduction/restoration, Rust SQLite pool eviction,
/// and native platform allocator/Impeller trimming.
class IdleMemoryManager {
  IdleMemoryManager._();

  static final IdleMemoryManager instance = IdleMemoryManager._();

  bool _lowMemoryHost = false;
  bool _gpuIdleTrimmed = false;
  bool _dispatchingMemoryPressure = false;
  Future<void>? _inFlightCompaction;
  Future<void> Function()? _androidMaintenanceWaiter;
  final Set<VoidCallback> _cacheClearHooks = <VoidCallback>{};
  final List<ManagedMemoryCache> _managedCaches = <ManagedMemoryCache>[];

  @visibleForTesting
  Future<void> Function()? waitForAndroidMaintenanceOverride;

  @visibleForTesting
  Future<void> Function()? trimHostMemoryOverride;

  @visibleForTesting
  Future<void> Function({required bool lowMemory, required bool idle})?
  configureGpuCacheOverride;

  @visibleForTesting
  VoidCallback? notifyMemoryPressureOverride;

  @visibleForTesting
  bool? isAndroidOverride;

  @visibleForTesting
  int? transientPoolMaxBytesOverride;

  bool get isAndroid =>
      !kExcludeAndroidHost && (isAndroidOverride ?? kTargetIsAndroid);
  bool get isGpuIdleTrimmed => _gpuIdleTrimmed;
  bool get isDispatchingMemoryPressure => _dispatchingMemoryPressure;
  int get effectiveTransientPoolMaxBytes =>
      transientPoolMaxBytesOverride ?? kTransientCachePoolMaxBytes;
  int get registeredCacheCount => _managedCaches.length;

  int get transientCacheBytes => _sumCacheBytes(evictOnIdle: true);
  int get retainedCacheBytes => _sumCacheBytes(evictOnIdle: false);
  int get totalManagedCacheBytes =>
      _managedCaches.fold<int>(0, (acc, c) => acc + c.currentBytes);
  int get totalManagedCacheEntries =>
      _managedCaches.fold<int>(0, (acc, c) => acc + c.length);

  int _sumCacheBytes({required bool evictOnIdle}) {
    var total = 0;
    for (final cache in _managedCaches) {
      if (cache.evictOnIdle == evictOnIdle) total += cache.currentBytes;
    }
    return total;
  }

  void _registerCache(ManagedMemoryCache cache) {
    if (!_managedCaches.contains(cache)) {
      _managedCaches.add(cache);
    }
  }

  @visibleForTesting
  void unregisterCacheForTest(ManagedMemoryCache cache) {
    _managedCaches.remove(cache);
  }

  bool _enforceTransientPoolBudget(int incomingBytes) {
    final limit = effectiveTransientPoolMaxBytes;
    if (incomingBytes > limit) return false;
    while (transientCacheBytes + incomingBytes > limit) {
      ManagedMemoryCache? victim;
      for (final cache in _managedCaches) {
        if (!cache.evictOnIdle || cache.currentBytes <= 0) continue;
        if (victim == null || cache.currentBytes > victim.currentBytes) {
          victim = cache;
        }
      }
      if (victim == null || !victim.evictOldest()) break;
    }
    return transientCacheBytes + incomingBytes <= limit;
  }

  /// Clears all registered transient caches (`evictOnIdle == true`) while
  /// preserving foreground UI caches (`evictOnIdle == false`).
  void clearTransientCaches() {
    for (final cache in List<ManagedMemoryCache>.of(_managedCaches)) {
      if (cache.evictOnIdle) cache.clear();
    }
  }

  void setLowMemoryHost(bool lowMemory) {
    _lowMemoryHost = lowMemory;
  }

  /// Registers the Android deferred-maintenance waiter (`MainActivity` ProfileInstaller gate)
  /// from Android entrypoints so desktop builds do not import `android_host_contract.dart`.
  void registerAndroidMaintenanceWaiter(Future<void> Function() waiter) {
    _androidMaintenanceWaiter = waiter;
  }

  /// Registers a callback invoked during idle cache eviction (e.g. l10n decode cache).
  VoidCallback registerCacheClearHook(VoidCallback hook) {
    _cacheClearHooks.add(hook);
    return () => _cacheClearHooks.remove(hook);
  }

  /// Restores the active Skia GPU resource cache cap on user interaction or app resume.
  void notifyUserInteraction() {
    if (!_gpuIdleTrimmed) return;
    _gpuIdleTrimmed = false;
    if (isAndroid) return;
    final fn = configureGpuCacheOverride;
    unawaited(
      fn != null
          ? fn(lowMemory: _lowMemoryHost, idle: false)
          : configureGpuResourceCacheCap(
              lowMemory: _lowMemoryHost,
              isAndroidOverride: isAndroid,
            ),
    );
  }

  /// Runs one coordinated post-settle idle pass once hydration and Android
  /// `ProfileInstaller` maintenance are quiescent.
  Future<void> runIdleCompaction({
    required bool Function() isActive,
    required VoidCallback clearDartCaches,
    required Future<void> Function() reclaimEngineMemory,
    bool awaitAndroidMaintenance = false,
    bool notifyMemoryPressure = false,
    bool trimGpuCache = false,
    bool trimHost = true,
  }) {
    final existing = _inFlightCompaction;
    if (existing != null) return existing;
    final future = _runCompactionImpl(
      isActive: isActive,
      clearDartCaches: clearDartCaches,
      reclaimEngineMemory: reclaimEngineMemory,
      awaitAndroidMaintenance: awaitAndroidMaintenance,
      notifyMemoryPressure: notifyMemoryPressure,
      trimGpuCache: trimGpuCache,
      trimHost: trimHost,
    );
    _inFlightCompaction = future;
    return future.whenComplete(() {
      if (identical(_inFlightCompaction, future)) {
        _inFlightCompaction = null;
      }
    });
  }

  Future<void> _runCompactionImpl({
    required bool Function() isActive,
    required VoidCallback clearDartCaches,
    required Future<void> Function() reclaimEngineMemory,
    required bool awaitAndroidMaintenance,
    required bool notifyMemoryPressure,
    required bool trimGpuCache,
    required bool trimHost,
  }) async {
    if (awaitAndroidMaintenance) {
      if (SchedulerBinding.instance.schedulerPhase != SchedulerPhase.idle) {
        await SchedulerBinding.instance.endOfFrame;
      }
      final waiter =
          waitForAndroidMaintenanceOverride ?? _androidMaintenanceWaiter;
      if (waiter != null) {
        await waiter();
      }
    }
    if (!isActive()) return;

    clearDartCaches();
    clearTransientCaches();
    for (final hook in List<VoidCallback>.of(_cacheClearHooks)) {
      hook();
    }

    if (notifyMemoryPressure) {
      _notifyFlutterMemoryPressure();
    }

    if (trimGpuCache && !isAndroid) {
      _gpuIdleTrimmed = true;
      final gpuFn = configureGpuCacheOverride;
      await (gpuFn != null
          ? gpuFn(lowMemory: _lowMemoryHost, idle: true)
          : configureGpuResourceCacheCap(
              lowMemory: _lowMemoryHost,
              idle: true,
              isAndroidOverride: isAndroid,
            ));
      if (!isActive()) return;
    }

    await reclaimEngineMemory();
    if (!isActive() || !trimHost) return;

    final trimFn = trimHostMemoryOverride;
    if (trimFn != null) {
      await trimFn();
    } else {
      await BistreHostBridge.trimHostMemory();
    }
    if (!isActive()) return;

    // After trimHostMemory completes (on Android, draining the main looper and
    // running ART GC after notifyLowMemoryWarning without scheduling a repaint
    // frame), run one final reclaim pass so SQLite caches, display-frame buffers,
    // clean ELF segments, and native allocator arenas purge together.
    await reclaimEngineMemory();
    if (awaitAndroidMaintenance) {
      debugPrint(
        '[BISTRE_PERF] phase=idle_compaction_done rss_bytes=${ProcessInfo.currentRss}',
      );
    }
  }

  void _notifyFlutterMemoryPressure() {
    if (_dispatchingMemoryPressure) return;
    _dispatchingMemoryPressure = true;
    try {
      PaintingBinding.instance.imageCache.clear();
      final override = notifyMemoryPressureOverride;
      if (override != null) {
        override();
      } else {
        WidgetsBinding.instance.handleMemoryPressure();
      }
    } finally {
      _dispatchingMemoryPressure = false;
    }
  }

  @visibleForTesting
  void resetForTest() {
    _lowMemoryHost = false;
    _gpuIdleTrimmed = false;
    _dispatchingMemoryPressure = false;
    _inFlightCompaction = null;
    waitForAndroidMaintenanceOverride = null;
    trimHostMemoryOverride = null;
    configureGpuCacheOverride = null;
    notifyMemoryPressureOverride = null;
    isAndroidOverride = null;
    transientPoolMaxBytesOverride = null;
  }
}

/// Detects low-memory hardware: `< 4 GB` RAM (Windows/Linux) or Android `isLowRamDevice`.
/// Unknown memory is treated as normal (never degrade a capable machine on a failed probe).
Future<bool> detectLowMemoryHost() async {
  try {
    if (kTargetIsAndroid) {
      final info = await const MethodChannel('dev.bistre.app/power_guard')
          .invokeMethod<Map<Object?, Object?>>('getMemoryInfo');
      final lowRam = info?['lowRamDevice'] == true;
      final total = (info?['totalBytes'] as num?)?.toInt() ?? 0;
      return lowRam || (total > 0 && total < kLowMemoryThresholdBytes);
    }
    if (kTargetIsWindows) {
      final total = await BistreHostBridge.totalMemoryBytes();
      return total > 0 && total < kLowMemoryThresholdBytes;
    }
    if (kTargetIsLinux) {
      final meminfo = File('/proc/meminfo');
      if (!meminfo.existsSync()) return false;
      final match = RegExp(
        r'^MemTotal:\s+(\d+)\s+kB',
        multiLine: true,
      ).firstMatch(meminfo.readAsStringSync());
      final kb = int.tryParse(match?.group(1) ?? '');
      return kb != null && kb * 1024 < kLowMemoryThresholdBytes;
    }
  } on Exception catch (e) {
    debugPrint('[bistre] detectLowMemoryHost probe failed: $e');
    return false;
  }
  return false;
}
