import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';

import '../l10n/l10n_keys.g.dart';
import 'android_host_contract.dart';

/// Live Android foreground-service and universal AOSP background-restriction state from `MainActivity`.
class AndroidPowerState {
  const AndroidPowerState({
    this.fgsActive = false,
    this.batteryUnrestricted = false,
    this.backgroundRestricted = false,
    this.notificationsEnabled = true,
    this.standbyBucket = 0,
  });

  final bool fgsActive, batteryUnrestricted, backgroundRestricted;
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

  final bool installed, permissionDeclared, permissionGranted;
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

  final bool enabled, connected;
  final int sdkInt;

  /// Android 13 (API 33)+ restricts Accessibility for sideloaded APKs until unlocked in App Info.
  bool get hasRestrictedSettingsGate => sdkInt >= 33;
}

/// Thin platform-channel shim coordinating Android `specialUse` FGS, universal AOSP power checks,
/// Accessibility Phone use setup, and optional Termux command execution. Safe no-op on desktop/tests.
class BistrePowerGuardHost {
  const BistrePowerGuardHost._();

  static const _powerChannel = MethodChannel(
    AndroidHostContract.powerGuardChannel,
  );
  static const _termuxChannel = MethodChannel('dev.bistre.app/termux');
  static const _phoneUseChannel = MethodChannel('bistre/phone_use');

  static bool get isAndroid => Platform.isAndroid;

  static void attachPowerEventListener(
    void Function(String eventKind) onEvent,
  ) {
    if (!Platform.isAndroid) return;
    _powerChannel.setMethodCallHandler((call) async {
      if (call.arguments
          case {AndroidHostContract.powerEventKeyEvent: final String kind}
          when call.method == AndroidHostContract.callbackPowerEvent &&
              kind.isNotEmpty) {
        onEvent(kind);
      }
    });
  }

  static void detachPowerEventListener() {
    if (!Platform.isAndroid) return;
    _powerChannel.setMethodCallHandler(null);
  }

  static Future<T> _invoke<T>(
    MethodChannel channel,
    String method,
    T fallback, [
    Map<String, Object?>? args,
    bool? isAndroidOverride,
  ]) async {
    if (!(isAndroidOverride ?? Platform.isAndroid)) return fallback;
    try {
      return await channel.invokeMethod<T>(method, args) ?? fallback;
    } on PlatformException {
      return fallback;
    } on MissingPluginException {
      return fallback;
    }
  }

  static Future<Map<Object?, Object?>?> _invokeMap(
    MethodChannel channel,
    String method, [
    Map<String, Object?>? args,
    bool? isAndroidOverride,
  ]) => _invoke<Map<Object?, Object?>?>(
    channel,
    method,
    null,
    args,
    isAndroidOverride,
  );

  static Future<bool> _invokeBool(
    MethodChannel channel,
    String method, [
    Map<String, Object?>? args,
  ]) => _invoke<bool>(channel, method, false, args);

  static Future<AndroidPowerState> _invokePowerState(
    String method, [
    Map<String, Object?>? args,
    bool? isAndroidOverride,
  ]) async => _decodePowerState(
    await _invokeMap(_powerChannel, method, args, isAndroidOverride),
  );

  static Future<AndroidPowerState> startAndroidAgentService({
    required int activeCount,
    required String summary,
    bool holdLocks = true,
    bool keepReady = false,
    bool needsMic = false,
    bool needsMediaPlayback = false,
    @visibleForTesting bool? isAndroidOverride,
  }) => _invokePowerState(
    AndroidHostContract.methodStartAgentService,
    AndroidAgentServiceArgs(
      activeCount: activeCount,
      summary: summary,
      holdLocks: holdLocks,
      keepReady: keepReady,
      needsMic: needsMic,
      needsMediaPlayback: needsMediaPlayback,
    ).toMap(),
    isAndroidOverride,
  );

  static Future<AndroidPowerState> stopAndroidAgentService() =>
      _invokePowerState('stopAgentService');

  static Future<AndroidPowerState> getAndroidPowerState() =>
      _invokePowerState('getPowerState');

  static Future<AndroidPowerState> requestIgnoreBatteryOptimizations() =>
      _invokePowerState('requestIgnoreBatteryOptimizations');

  static Future<AndroidPowerState> requestNotificationPermission() =>
      _invokePowerState('requestNotificationPermission');

  static Future<bool> openAndroidAppSettings() =>
      _invokeBool(_powerChannel, 'openAppSettings');

  static Future<AndroidTermuxStatus> getTermuxStatus() async =>
      _decodeTermuxStatus(await _invokeMap(_termuxChannel, 'getStatus'));

  static Future<AndroidTermuxPermissionResult> requestTermuxPermission() async {
    final raw = await _invokeMap(_termuxChannel, 'requestPermission');
    if (raw == null) return const AndroidTermuxPermissionResult();
    return AndroidTermuxPermissionResult(
      granted: raw['granted'] as bool? ?? false,
      status: raw['status'] as String? ?? 'denied',
      termuxStatus: _decodeTermuxStatus(raw),
    );
  }

  static Future<bool> openTermuxApp() =>
      _invokeBool(_termuxChannel, 'openTermuxApp');

  static Future<AndroidAccessibilityStatus> getAccessibilityStatus() async {
    final raw = await _invokeMap(_phoneUseChannel, 'getAccessibilityStatus');
    if (raw == null) return const AndroidAccessibilityStatus();
    return AndroidAccessibilityStatus(
      enabled: raw['enabled'] as bool? ?? false,
      connected: raw['connected'] as bool? ?? false,
      sdkInt: (raw['sdkInt'] as num?)?.toInt() ?? 0,
    );
  }

  static Future<bool> openAccessibilitySettings() =>
      _invokeBool(_phoneUseChannel, 'openAccessibilitySettings');

  static Future<({bool ok, String outputText})> runTermuxShell({
    required String command,
    String? workDir,
    int timeoutMs = 30000,
    String Function(L10nKey key)? translateKey,
    @visibleForTesting bool? isAndroidOverride,
  }) async {
    String tr(L10nKey key) => translateKey?.call(key) ?? key.key;
    ({bool ok, String outputText}) fail(String msg) =>
        (ok: false, outputText: msg);
    if (!(isAndroidOverride ?? Platform.isAndroid)) {
      return fail(tr(L10nKey.hostTermuxAndroidOnly));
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
      if (raw == null) return fail(tr(L10nKey.hostTermuxNoResponse));
      return (
        ok: raw['ok'] as bool? ?? false,
        outputText: raw['outputText'] as String? ?? '',
      );
    } on PlatformException catch (e) {
      return fail(e.message ?? tr(L10nKey.hostTermuxInvocationFailed));
    } on MissingPluginException {
      return fail(tr(L10nKey.hostTermuxChannelUnavailable));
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
