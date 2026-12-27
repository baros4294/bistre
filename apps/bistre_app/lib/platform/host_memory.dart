import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show PaintingBinding;

import 'android_host_contract.dart';
import 'desktop_host.dart';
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

/// GPU resource cache cap tuned to host memory:
/// 16 MiB on normal/8 GB hosts, 12 MiB on `< 4 GiB` hosts, preventing UMA RSS bloat.
const int kGpuResourceCacheNormalBytes = 16 * 1024 * 1024;
const int kGpuResourceCacheLowMemoryBytes = 12 * 1024 * 1024;

/// Streaming redraw interval in low-memory mode (30 fps).
const Duration kLowMemoryFrameInterval = Duration(milliseconds: 33);

/// Caps Flutter's Skia GPU resource cache (`SystemChannels.skia`,
/// `Skia.setResourceCacheMaxBytes`) on desktop hosts. Android runs Impeller and
/// ignores the Skia channel, so it returns immediately without a platform call.
Future<void> configureGpuResourceCacheCap({
  required bool lowMemory,
  bool? isAndroidOverride,
}) async {
  if (!kExcludeAndroidHost && (isAndroidOverride ?? kTargetIsAndroid)) return;
  await invokeHostChannel<void>(
    SystemChannels.skia,
    'Skia.setResourceCacheMaxBytes',
    null,
    args: lowMemory
        ? kGpuResourceCacheLowMemoryBytes
        : kGpuResourceCacheNormalBytes,
  );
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
      final total = await BistreDesktopHost.totalMemoryBytes();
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
  } on Exception {
    return false;
  }
  return false;
}
