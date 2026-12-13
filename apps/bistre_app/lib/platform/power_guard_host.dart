import 'dart:io';

import 'package:flutter/services.dart';

/// Live Android foreground-service and universal AOSP background-restriction state from `MainActivity`.
class AndroidPowerState {
  const AndroidPowerState({
    this.fgsActive = false,
    this.batteryUnrestricted = false,
    this.backgroundRestricted = false,
    this.notificationsEnabled = true,
    this.standbyBucket = 0,
  });

  final bool fgsActive;
  final bool batteryUnrestricted;
  final bool backgroundRestricted;
  final bool notificationsEnabled;

  /// `UsageStatsManager.appStandbyBucket` (`40` = rare, `45` = restricted, `0` = unknown).
  final int standbyBucket;

  /// True when Android's universal standby bucket has demoted the app to rare or restricted.
  bool get isStandbyRestricted => standbyBucket >= 40;
}

/// Live Android Termux (`com.termux.RUN_COMMAND`) availability status.
class AndroidTermuxStatus {
  const AndroidTermuxStatus({
    this.installed = false,
    this.permissionDeclared = false,
    this.permissionGranted = false,
    this.setupCommand = 'mkdir -p ~/.termux && echo "allow-external-apps = true" >> ~/.termux/termux.properties && termux-reload-settings',
  });

  final bool installed;
  final bool permissionDeclared;
  final bool permissionGranted;
  final String setupCommand;
}

/// Result of an in-app Android `com.termux.permission.RUN_COMMAND` runtime permission prompt.
class AndroidTermuxPermissionResult {
  const AndroidTermuxPermissionResult({
    this.granted = false,
    this.status = 'unavailable',
    this.termuxStatus = const AndroidTermuxStatus(),
  });

  final bool granted;

  /// One of `granted`, `denied`, `settings_or_reinstall`, `not_installed`, `not_declared`, `unavailable`.
  final String status;
  final AndroidTermuxStatus termuxStatus;
}

/// Live Android AccessibilityService (`BistrePhoneUseService`) status for Phone use.
class AndroidAccessibilityStatus {
  const AndroidAccessibilityStatus({
    this.enabled = false,
    this.connected = false,
    this.sdkInt = 0,
  });

  final bool enabled;
  final bool connected;
  final int sdkInt;

  /// Android 13 (API 33)+ restricts Accessibility for sideloaded APKs until unlocked in App Info.
  bool get hasRestrictedSettingsGate => sdkInt >= 33;
}

/// Thin platform-channel shim coordinating Android `specialUse` FGS, universal AOSP power checks,
/// Accessibility Phone use setup, and optional Termux command execution. Safe no-op on desktop/tests.
class BistrePowerGuardHost {
  const BistrePowerGuardHost._();

  static const MethodChannel _powerChannel = MethodChannel(
    'dev.bistre.app/power_guard',
  );
  static const MethodChannel _termuxChannel = MethodChannel(
    'dev.bistre.app/termux',
  );
  static const MethodChannel _phoneUseChannel = MethodChannel(
    'bistre/phone_use',
  );

  static bool get isAndroid => Platform.isAndroid;

  static void attachPowerEventListener(
    void Function(String eventKind) onEvent,
  ) {
    if (!Platform.isAndroid) return;
    _powerChannel.setMethodCallHandler((call) async {
      if (call.method == 'onPowerEvent') {
        final args = call.arguments;
        if (args is Map<Object?, Object?>) {
          final kind = args['event'] as String?;
          if (kind != null && kind.isNotEmpty) {
            onEvent(kind);
          }
        }
      }
    });
  }

  static void detachPowerEventListener() {
    if (!Platform.isAndroid) return;
    _powerChannel.setMethodCallHandler(null);
  }

  static Future<AndroidPowerState> startAndroidAgentService({
    required int activeCount,
    required String summary,
    bool holdLocks = true,
    bool keepReady = false,
  }) async {
    if (!Platform.isAndroid) return const AndroidPowerState();
    try {
      final raw = await _powerChannel.invokeMethod<Map<Object?, Object?>>(
        'startAgentService',
        <String, Object?>{
          'activeCount': activeCount,
          'summary': summary,
          'holdLocks': holdLocks,
          'keepReady': keepReady,
        },
      );
      return _decodePowerState(raw);
    } on PlatformException {
      return const AndroidPowerState();
    } on MissingPluginException {
      return const AndroidPowerState();
    }
  }

  static Future<AndroidPowerState> stopAndroidAgentService() async {
    if (!Platform.isAndroid) return const AndroidPowerState();
    try {
      final raw = await _powerChannel.invokeMethod<Map<Object?, Object?>>(
        'stopAgentService',
      );
      return _decodePowerState(raw);
    } on PlatformException {
      return const AndroidPowerState();
    } on MissingPluginException {
      return const AndroidPowerState();
    }
  }

  static Future<AndroidPowerState> getAndroidPowerState() async {
    if (!Platform.isAndroid) return const AndroidPowerState();
    try {
      final raw = await _powerChannel.invokeMethod<Map<Object?, Object?>>(
        'getPowerState',
      );
      return _decodePowerState(raw);
    } on PlatformException {
      return const AndroidPowerState();
    } on MissingPluginException {
      return const AndroidPowerState();
    }
  }

  static Future<AndroidPowerState> requestIgnoreBatteryOptimizations() async {
    if (!Platform.isAndroid) return const AndroidPowerState();
    try {
      final raw = await _powerChannel.invokeMethod<Map<Object?, Object?>>(
        'requestIgnoreBatteryOptimizations',
      );
      return _decodePowerState(raw);
    } on PlatformException {
      return const AndroidPowerState();
    } on MissingPluginException {
      return const AndroidPowerState();
    }
  }

  static Future<AndroidPowerState> requestNotificationPermission() async {
    if (!Platform.isAndroid) return const AndroidPowerState();
    try {
      final raw = await _powerChannel.invokeMethod<Map<Object?, Object?>>(
        'requestNotificationPermission',
      );
      return _decodePowerState(raw);
    } on PlatformException {
      return const AndroidPowerState();
    } on MissingPluginException {
      return const AndroidPowerState();
    }
  }

  static Future<bool> openAndroidAppSettings() async {
    if (!Platform.isAndroid) return false;
    try {
      return await _powerChannel.invokeMethod<bool>('openAppSettings') ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  static Future<AndroidTermuxStatus> getTermuxStatus() async {
    if (!Platform.isAndroid) return const AndroidTermuxStatus();
    try {
      final raw = await _termuxChannel.invokeMethod<Map<Object?, Object?>>(
        'getStatus',
      );
      return _decodeTermuxStatus(raw);
    } on PlatformException {
      return const AndroidTermuxStatus();
    } on MissingPluginException {
      return const AndroidTermuxStatus();
    }
  }

  static Future<AndroidTermuxPermissionResult> requestTermuxPermission() async {
    if (!Platform.isAndroid) return const AndroidTermuxPermissionResult();
    try {
      final raw = await _termuxChannel.invokeMethod<Map<Object?, Object?>>(
        'requestPermission',
      );
      if (raw == null) return const AndroidTermuxPermissionResult();
      return AndroidTermuxPermissionResult(
        granted: raw['granted'] as bool? ?? false,
        status: raw['status'] as String? ?? 'denied',
        termuxStatus: _decodeTermuxStatus(raw),
      );
    } on PlatformException {
      return const AndroidTermuxPermissionResult();
    } on MissingPluginException {
      return const AndroidTermuxPermissionResult();
    }
  }

  static Future<bool> openTermuxApp() async {
    if (!Platform.isAndroid) return false;
    try {
      return await _termuxChannel.invokeMethod<bool>('openTermuxApp') ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  static Future<AndroidAccessibilityStatus> getAccessibilityStatus() async {
    if (!Platform.isAndroid) return const AndroidAccessibilityStatus();
    try {
      final raw = await _phoneUseChannel.invokeMethod<Map<Object?, Object?>>(
        'getAccessibilityStatus',
      );
      if (raw == null) return const AndroidAccessibilityStatus();
      return AndroidAccessibilityStatus(
        enabled: raw['enabled'] as bool? ?? false,
        connected: raw['connected'] as bool? ?? false,
        sdkInt: (raw['sdkInt'] as num?)?.toInt() ?? 0,
      );
    } on PlatformException {
      return const AndroidAccessibilityStatus();
    } on MissingPluginException {
      return const AndroidAccessibilityStatus();
    }
  }

  static Future<bool> openAccessibilitySettings() async {
    if (!Platform.isAndroid) return false;
    try {
      return await _phoneUseChannel.invokeMethod<bool>(
            'openAccessibilitySettings',
          ) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  static Future<({bool ok, String outputText})> runTermuxShell({
    required String command,
    String? workDir,
    int timeoutMs = 30000,
  }) async {
    if (!Platform.isAndroid) {
      return (ok: false, outputText: 'Termux is only available on Android.');
    }
    try {
      final raw = await _termuxChannel.invokeMethod<Map<Object?, Object?>>(
        'runShell',
        <String, Object?>{
          'command': command,
          'workDir': workDir,
          'timeoutMs': timeoutMs,
        },
      );
      if (raw == null) {
        return (ok: false, outputText: 'Termux bridge returned no response.');
      }
      return (
        ok: raw['ok'] as bool? ?? false,
        outputText: raw['outputText'] as String? ?? '',
      );
    } on PlatformException catch (e) {
      return (ok: false, outputText: e.message ?? 'Termux invocation failed.');
    } on MissingPluginException {
      return (ok: false, outputText: 'Termux channel unavailable.');
    }
  }

  static Future<bool> runTermuxCommand({
    required String executablePath,
    required List<String> args,
    String? workDir,
  }) async {
    if (!Platform.isAndroid) return false;
    try {
      return await _termuxChannel.invokeMethod<bool>(
            'runCommand',
            <String, Object?>{
              'path': executablePath,
              'args': args,
              'workDir': workDir,
            },
          ) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  static AndroidPowerState _decodePowerState(Map<Object?, Object?>? raw) {
    if (raw == null) return const AndroidPowerState();
    return AndroidPowerState(
      fgsActive: raw['fgsActive'] as bool? ?? false,
      batteryUnrestricted: raw['batteryUnrestricted'] as bool? ?? false,
      backgroundRestricted: raw['backgroundRestricted'] as bool? ?? false,
      notificationsEnabled: raw['notificationsEnabled'] as bool? ?? true,
      standbyBucket: (raw['standbyBucket'] as num?)?.toInt() ?? 0,
    );
  }

  static AndroidTermuxStatus _decodeTermuxStatus(Map<Object?, Object?>? raw) {
    if (raw == null) return const AndroidTermuxStatus();
    return AndroidTermuxStatus(
      installed: raw['installed'] as bool? ?? false,
      permissionDeclared: raw['permissionDeclared'] as bool? ?? false,
      permissionGranted: raw['permissionGranted'] as bool? ?? false,
      setupCommand:
          raw['setupCommand'] as String? ??
          const AndroidTermuxStatus().setupCommand,
    );
  }
}
