import 'dart:io';

import 'package:flutter/services.dart';

import 'android_host_contract.dart';
import 'desktop_host.dart';

/// Hosts with less physical memory than this run in low-memory mode (Spec 11 §3).
const int kLowMemoryThresholdBytes = 4 * 1024 * 1024 * 1024;

/// GPU resource cache cap tuned to host memory:
/// 16 MiB on normal/8 GB hosts, 12 MiB on `< 4 GiB` hosts, preventing UMA RSS bloat.
const int kGpuResourceCacheNormalBytes = 16 * 1024 * 1024;
const int kGpuResourceCacheLowMemoryBytes = 12 * 1024 * 1024;
const int kAndroidGpuResourceCacheNormalBytes = 8 * 1024 * 1024;
const int kAndroidGpuResourceCacheLowMemoryBytes = 6 * 1024 * 1024;

/// Streaming redraw interval in low-memory mode (30 fps).
const Duration kLowMemoryFrameInterval = Duration(milliseconds: 33);

/// Caps Flutter's Skia GPU resource cache (`SystemChannels.skia`,
/// `Skia.setResourceCacheMaxBytes`). No-op on backends that do not expose the channel.
Future<void> configureGpuResourceCacheCap({
  required bool lowMemory,
  bool? isAndroidOverride,
}) => invokeHostChannel<void>(
  SystemChannels.skia,
  'Skia.setResourceCacheMaxBytes',
  null,
  args:
      (lowMemory
          ? kGpuResourceCacheLowMemoryBytes
          : kGpuResourceCacheNormalBytes) ~/
      ((isAndroidOverride ?? Platform.isAndroid) ? 2 : 1),
);

/// Detects low-memory hardware: `< 4 GB` RAM (Windows/Linux) or Android `isLowRamDevice`.
/// Unknown memory is treated as normal (never degrade a capable machine on a failed probe).
Future<bool> detectLowMemoryHost() async {
  try {
    if (Platform.isAndroid) {
      final info = await const MethodChannel('dev.bistre.app/power_guard')
          .invokeMethod<Map<Object?, Object?>>('getMemoryInfo');
      final lowRam = info?['lowRamDevice'] == true;
      final total = (info?['totalBytes'] as num?)?.toInt() ?? 0;
      return lowRam || (total > 0 && total < kLowMemoryThresholdBytes);
    }
    if (Platform.isWindows) {
      final total = await BistreDesktopHost.totalMemoryBytes();
      return total > 0 && total < kLowMemoryThresholdBytes;
    }
    if (Platform.isLinux) {
      final meminfo = File('/proc/meminfo');
      if (!meminfo.existsSync()) return false;
      final match = RegExp(
        r'^MemTotal:\s+(\d+)\s+kB',
        multiLine: true,
      ).firstMatch(meminfo.readAsStringSync());
      final kb = int.tryParse(match?.group(1) ?? '');
      return kb != null && kb * 1024 < kLowMemoryThresholdBytes;
    }
  } on Exception {
    return false;
  }
  return false;
}
