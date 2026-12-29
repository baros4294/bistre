import 'dart:async';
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
const int kDesktopImageCacheMaxCount = 32;
const int kDesktopImageCacheMaxBytes = 8 * 1024 * 1024;
const int kAndroidImageCacheMaxCount = 16;
const int kAndroidImageCacheMaxBytes = 4 * 1024 * 1024;
const int kAndroidLowMemoryImageCacheMaxCount = 8;
const int kAndroidLowMemoryImageCacheMaxBytes = 2 * 1024 * 1024;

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
/// 16 MiB active on normal hosts, 12 MiB active on `< 4 GiB` hosts, and 2 MiB while idle.
const int kGpuResourceCacheNormalBytes = 16 * 1024 * 1024;
const int kGpuResourceCacheLowMemoryBytes = 12 * 1024 * 1024;
const int kGpuResourceCacheIdleBytes = 2 * 1024 * 1024;

/// Streaming redraw interval in low-memory mode (30 fps).
const Duration kLowMemoryFrameInterval = Duration(milliseconds: 33);

/// Caps Flutter's Skia GPU resource cache (`SystemChannels.skia`,
/// `Skia.setResourceCacheMaxBytes`) across desktop and Android hosts
/// (no-op under Impeller; bounds Skia/SwiftShader fallback caches).
Future<void> configureGpuResourceCacheCap({
  required bool lowMemory,
  bool idle = false,
}) async {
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
  Future<void> Function()? waitForEngineDrainOverride;

  bool get isAndroid => isAndroidOverride ?? kTargetIsAndroid;
  bool get isGpuIdleTrimmed => _gpuIdleTrimmed;
  bool get isDispatchingMemoryPressure => _dispatchingMemoryPressure;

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
    final fn = configureGpuCacheOverride;
    unawaited(
      fn != null
          ? fn(lowMemory: _lowMemoryHost, idle: false)
          : configureGpuResourceCacheCap(lowMemory: _lowMemoryHost),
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
    for (final hook in List<VoidCallback>.of(_cacheClearHooks)) {
      hook();
    }

    if (notifyMemoryPressure) {
      _notifyFlutterMemoryPressure();
    }

    if (trimGpuCache) {
      _gpuIdleTrimmed = true;
      final gpuFn = configureGpuCacheOverride;
      await (gpuFn != null
          ? gpuFn(lowMemory: _lowMemoryHost, idle: true)
          : configureGpuResourceCacheCap(
              lowMemory: _lowMemoryHost,
              idle: true,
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

    // On Android, trimHostMemory invokes notifyLowMemoryWarning + ART GC in-process;
    // wait for UI and Raster thread drain before running the final native allocator purge.
    if (isAndroid) {
      await _waitForEngineLowMemoryDrain();
      if (!isActive()) return;
      await reclaimEngineMemory();
    }
    if (awaitAndroidMaintenance) {
      debugPrint(
        '[BISTRE_PERF] phase=idle_compaction_done rss_bytes=${ProcessInfo.currentRss}',
      );
    }
  }

  Future<void> _waitForEngineLowMemoryDrain() async {
    final override = waitForEngineDrainOverride;
    if (override != null) {
      await override();
      return;
    }
    SchedulerBinding.instance.scheduleFrame();
    await SchedulerBinding.instance.endOfFrame;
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
    waitForEngineDrainOverride = null;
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
