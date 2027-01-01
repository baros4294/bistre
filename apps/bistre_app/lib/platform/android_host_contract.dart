import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../l10n/l10n_keys.g.dart';
import 'calm_chime.dart' show CalmChime;
import 'host_bridge.dart';
import 'host_channel.dart';
import 'host_handoff_models.dart';
import 'target_platform.dart';
import 'vault_key_host.dart';

export 'host_channel.dart';
export 'host_handoff_models.dart';

/// Shared typed channel contract for Android `bistre/desktop_host` and `dev.bistre.app/power_guard`.
///
/// Mirrored in Kotlin by `AndroidHostContract.kt` and verified by automated cross-layer tests.
class AndroidHostContract {
  const AndroidHostContract._();

  static const desktopHostChannel = 'bistre/desktop_host',
      powerGuardChannel = 'dev.bistre.app/power_guard';

  // Host-to-Dart callbacks emitted on `bistre/desktop_host`.
  static const callbackFlutterUiDisplayed = 'onFlutterUiDisplayed',
      callbackSharedText = 'onSharedText',
      callbackOpenThread = 'onOpenThread',
      callbackWorkspaceSyncResult = 'onWorkspaceSyncResult',
      callbackPendingPickerResult = 'onPendingPickerResult',
      callbackFilesDropped = 'onFilesDropped',
      callbackMicPcmChunk = 'onMicPcmChunk',
      callbackDictationPartial = 'onDictationPartial',
      callbackMediaPlaybackFailed = 'onMediaPlaybackFailed',
      callbackMediaPlaybackProgress = 'onMediaPlaybackProgress',
      callbackMediaPlaybackCompleted = 'onMediaPlaybackCompleted';

  static const androidDesktopHostCallbacks = <String>{
    callbackFlutterUiDisplayed,
    callbackSharedText,
    callbackOpenThread,
    callbackWorkspaceSyncResult,
    callbackPendingPickerResult,
    callbackFilesDropped,
    callbackMicPcmChunk,
    callbackDictationPartial,
    callbackMediaPlaybackFailed,
    callbackMediaPlaybackProgress,
    callbackMediaPlaybackCompleted,
  };

  // Dart-to-Host cold-start replay, display gate, notification audio, and idle compaction methods on `bistre/desktop_host`.
  static const methodConsumePendingSharedText = 'consumePendingSharedText',
      methodConsumePendingHandoffs = 'consumePendingHandoffs',
      methodWaitForFirstFrameDisplayed = 'waitForFirstFrameDisplayed',
      methodWaitForDeferredMaintenance = 'waitForDeferredMaintenance',
      methodTrimHostMemory = 'trimHostMemory',
      methodPlayNotificationSound = 'playNotificationSound',
      argNotificationSoundBytes = 'bytes',
      argRespectSystemQuiet = 'respectSystemQuiet';

  // `onFlutterUiDisplayed` direct bootstrap prewarm payload keys.
  static const bootstrapKeyDataDir = 'dataDir',
      bootstrapKeyVaultKey = 'vaultKey',
      bootstrapKeyVaultErrorCode = 'vaultErrorCode',
      bootstrapKeyVaultErrorPermanent = 'vaultErrorPermanent',
      bootstrapKeyVaultErrorMessage = 'vaultErrorMessage';

  // Typed `HostHandoff` envelope keys, kinds, and payload keys.
  static const handoffKeyId = 'id',
      handoffKeyKind = 'kind',
      handoffKeyPayload = 'payload';
  static const handoffKindSharedText = 'sharedText',
      handoffKindPickerResult = 'pickerResult',
      handoffKindOpenThread = 'openThread';
  static const handoffPayloadKeyText = 'text',
      handoffPayloadKeyThreadId = 'threadId';
  static const maxPendingHandoffs = 16;
  static const handoffKeys = <String>{
    handoffKeyId,
    handoffKeyKind,
    handoffKeyPayload,
  };
  static const handoffKinds = <String>{
    handoffKindSharedText,
    handoffKindPickerResult,
    handoffKindOpenThread,
  };

  // `onPendingPickerResult` payload keys and kinds.
  static const pickerKeyKind = 'kind', pickerKeyPath = 'path';
  static const pickerKindFile = 'file', pickerKindFolder = 'folder';
  static const pickerKindSave = 'save';

  // `onWorkspaceSyncResult` report item keys.
  static const syncKeyOk = 'ok', syncKeyMirrorPath = 'mirrorPath';
  static const syncKeyCreated = 'created', syncKeyUpdated = 'updated';
  static const syncKeyDeleted = 'deleted', syncKeySkipped = 'skipped';
  static const syncKeyConflicts = 'conflicts', syncKeyError = 'error';
  static const syncConflictKeyPath = 'path', syncConflictKeyReason = 'reason';

  // `dev.bistre.app/power_guard` method, callback, and `startAgentService` argument keys.
  static const methodStartAgentService = 'startAgentService';
  static const callbackPowerEvent = 'onPowerEvent',
      powerEventKeyEvent = 'event';
  static const argActiveCount = 'activeCount', argSummary = 'summary';
  static const argHoldLocks = 'holdLocks', argKeepReady = 'keepReady';
  static const argNeedsMic = 'needsMic';
  static const argNeedsMediaPlayback = 'needsMediaPlayback';

  static const startAgentServiceArgs = <String>{
    argActiveCount,
    argSummary,
    argHoldLocks,
    argKeepReady,
    argNeedsMic,
    argNeedsMediaPlayback,
  };
}

typedef _C = AndroidHostContract;

String _str(Map<Object?, Object?> m, String key) =>
    (m[key] as String? ?? '').trim();

/// Pre-warmed Android bootstrap payload delivered directly by `onFlutterUiDisplayed`.
class AndroidBootstrapPrewarm {
  const AndroidBootstrapPrewarm({this.dataDir, this.vaultKey});

  final String? dataDir;
  final AndroidVaultKeyResult? vaultKey;

  static AndroidBootstrapPrewarm? tryParse(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final dataDir = _str(raw, _C.bootstrapKeyDataDir);
    final keyBytes = raw[_C.bootstrapKeyVaultKey];
    final errCode = _str(raw, _C.bootstrapKeyVaultErrorCode);
    AndroidVaultKeyResult? vaultKey;
    if (keyBytes is Uint8List && keyBytes.isNotEmpty) {
      vaultKey = AndroidVaultKeyReady(keyBytes);
    } else if (errCode.isNotEmpty) {
      final permanent =
          raw[_C.bootstrapKeyVaultErrorPermanent] == true ||
          errCode == 'vault_key_permanently_invalidated';
      vaultKey = AndroidVaultKeyFailure(
        code: errCode,
        permanent: permanent,
        message: raw[_C.bootstrapKeyVaultErrorMessage] as String?,
      );
    } else if (dataDir.isNotEmpty) {
      vaultKey = const AndroidVaultKeyDeferred();
    }
    return dataDir.isEmpty && vaultKey == null
        ? null
        : AndroidBootstrapPrewarm(
            dataDir: dataDir.isEmpty ? null : dataDir,
            vaultKey: vaultKey,
          );
  }
}

/// Listener registry and dispatcher for Android-specific `bistre/desktop_host` callbacks.
class BistreAndroidHostCallbacks {
  const BistreAndroidHostCallbacks._();

  static AndroidBootstrapPrewarm? _bootstrapPrewarm;
  static final _flutterUiDisplayed = <VoidCallback>{};
  static final _sharedText = <void Function(String)>{};
  static final _openThread = <void Function(HostHandoff)>{};
  static final _workspaceSync =
      <void Function(List<AndroidWorkspaceSyncReport>)>{};
  static final _pendingPicker = <void Function(AndroidPendingPickerResult)>{};

  static void _notify<T>(Set<void Function(T)> listeners, T value) {
    for (final cb in List<void Function(T)>.of(listeners)) cb(value);
  }

  static void _notifyVoid(Set<VoidCallback> listeners) {
    for (final cb in List<VoidCallback>.of(listeners)) cb();
  }

  static AndroidBootstrapPrewarm? takeBootstrapPrewarm() {
    final prewarm = _bootstrapPrewarm;
    _bootstrapPrewarm = null;
    return prewarm;
  }

  static bool handleHostCall(MethodCall call) {
    if (kExcludeAndroidHost) return false;
    switch (call.method) {
      case _C.callbackFlutterUiDisplayed:
        final parsed = AndroidBootstrapPrewarm.tryParse(call.arguments);
        if (parsed != null) {
          final prev = _bootstrapPrewarm?.vaultKey;
          if (prev is AndroidVaultKeyReady) wipeVaultKeyBytes(prev.bytes);
          _bootstrapPrewarm = parsed;
        }
        _notifyVoid(_flutterUiDisplayed);
      case _C.callbackSharedText:
        if (call.arguments case final String t when t.trim().isNotEmpty) {
          _notify(_sharedText, t);
        }
      case _C.callbackOpenThread:
        if (call.arguments case final Map<Object?, Object?> raw) {
          final threadId = _str(raw, _C.handoffPayloadKeyThreadId);
          if (threadId.isNotEmpty) {
            final id = _str(raw, _C.handoffKeyId);
            _notify(_openThread, HostHandoff.openThread(threadId, id: id));
          }
        } else if (call.arguments case final String rawId
            when rawId.trim().isNotEmpty) {
          _notify(_openThread, HostHandoff.openThread(rawId.trim()));
        }
      case _C.callbackWorkspaceSyncResult:
        final reports = AndroidWorkspaceSyncReport.parseList(call.arguments);
        if (reports.isNotEmpty) _notify(_workspaceSync, reports);
      case _C.callbackPendingPickerResult:
        if (AndroidPendingPickerResult.tryParse(call.arguments) case final p?) {
          _notify(_pendingPicker, p);
        }
      default:
        return false;
    }
    return true;
  }

  static Future<void> _dispatchHostCall(MethodCall call) async {
    handleHostCall(call);
  }

  static VoidCallback attachAll({
    VoidCallback? onFlutterUiDisplayed,
    void Function(String)? onSharedText,
    void Function(HostHandoff)? onOpenThread,
    void Function(List<AndroidWorkspaceSyncReport>)? onWorkspaceSync,
    void Function(AndroidPendingPickerResult)? onPendingPicker,
    VoidCallback? ensureHandler,
  }) {
    if (onFlutterUiDisplayed != null) {
      _flutterUiDisplayed.add(onFlutterUiDisplayed);
    }
    if (onSharedText != null) _sharedText.add(onSharedText);
    if (onOpenThread != null) _openThread.add(onOpenThread);
    if (onWorkspaceSync != null) _workspaceSync.add(onWorkspaceSync);
    if (onPendingPicker != null) _pendingPicker.add(onPendingPicker);
    if (onFlutterUiDisplayed != null ||
        onOpenThread != null ||
        (onSharedText ?? onWorkspaceSync ?? onPendingPicker) != null) {
      BistreHostBridge.registerExtraHostCallHandler(_dispatchHostCall);
      (ensureHandler ?? BistreHostBridge.ensureChannelHandler)();
    }
    return () {
      _flutterUiDisplayed.remove(onFlutterUiDisplayed);
      _sharedText.remove(onSharedText);
      _openThread.remove(onOpenThread);
      _workspaceSync.remove(onWorkspaceSync);
      _pendingPicker.remove(onPendingPicker);
    };
  }

  static Future<String?> consumePendingSharedText({
    MethodChannel channel = const MethodChannel(_C.desktopHostChannel),
    bool? isAndroidOverride,
  }) async {
    if (kExcludeAndroidHost || !(isAndroidOverride ?? kTargetIsAndroid)) {
      return null;
    }
    final t =
        (await invokeHostChannel<String?>(
          channel,
          _C.methodConsumePendingSharedText,
          null,
        ))?.trim() ??
        '';
    return t.isEmpty ? null : t;
  }

  static Future<void>? _firstFrameDisplayed;

  /// Waits for Android `MainActivity.onFlutterUiDisplayed()` plus the first
  /// `ViewRootImpl` draw traversal before running heavy post-first-frame
  /// bootstrap on Flutter's merged Platform/UI thread. No-op off Android.
  static Future<void> waitForFirstFrameDisplayed({
    MethodChannel channel = const MethodChannel(_C.desktopHostChannel),
    bool? isAndroidOverride,
    Duration timeout = const Duration(milliseconds: 2000),
  }) {
    if (kExcludeAndroidHost || !(isAndroidOverride ?? kTargetIsAndroid)) {
      return Future<void>.value();
    }
    final cached = _firstFrameDisplayed;
    if (cached != null && isAndroidOverride == null) return cached;
    final future = invokeHostChannel<bool>(
      channel,
      _C.methodWaitForFirstFrameDisplayed,
      true,
    ).timeout(timeout, onTimeout: () => true).then((_) {});
    if (isAndroidOverride == null) _firstFrameDisplayed = future;
    return future;
  }

  /// Waits for Android post-display deferred maintenance (`ProfileInstaller`
  /// baseline profile installation and cache pruning) to finish before idle
  /// compaction runs. No-op off Android.
  static Future<void> waitForDeferredMaintenance({
    MethodChannel channel = const MethodChannel(_C.desktopHostChannel),
    bool? isAndroidOverride,
    Duration timeout = const Duration(milliseconds: 5000),
  }) {
    if (kExcludeAndroidHost || !(isAndroidOverride ?? kTargetIsAndroid)) {
      return Future<void>.value();
    }
    return invokeHostChannel<bool>(
      channel,
      _C.methodWaitForDeferredMaintenance,
      true,
    ).timeout(timeout, onTimeout: () => true).then((_) {});
  }
}

/// Wires the lightweight Android alert delegate into [BistreHostBridge.alerts]
/// without importing `desktop_host.dart`.
void registerAndroidAlertHooks() {
  BistreHostBridge.alerts = const _AndroidHostAlertDelegate();
}

class _AndroidHostAlertDelegate implements HostAlertDelegate {
  const _AndroidHostAlertDelegate();

  @override
  bool claimFailureAlert(String threadId, String key) =>
      HostAlertBridge.claimFailureAlert(threadId, key);

  @override
  void clearFailureAlertForThread(String threadId) =>
      HostAlertBridge.clearFailureAlertForThread(threadId);

  @override
  String formatDesktopAlertBody({
    required String kind,
    required String threadTitle,
    required bool masked,
    String? detail,
    String Function(L10nKey key, [Map<String, Object?> args])? translateKey,
  }) => HostAlertBridge.formatAlertBody(
    kind: kind,
    threadTitle: threadTitle,
    masked: masked,
    detail: detail,
    translateKey: translateKey,
  );

  @override
  Future<bool> playNotificationSound({
    NotificationCue cue = NotificationCue.complete,
    bool respectSystemQuiet = false,
  }) {
    clearLastHostAudioError();
    final wav = CalmChime.wavBytes(cue);
    return BistreHostBridge.invokeBool(
      _C.methodPlayNotificationSound,
      <String, Object?>{
        _C.argNotificationSoundBytes: wav,
        _C.argRespectSystemQuiet: respectSystemQuiet,
      },
    );
  }

  @override
  Future<void> notifyIfUnfocused({
    required String body,
    bool playSound = false,
    NotificationCue cue = NotificationCue.complete,
    String urgency = 'normal',
    String? threadId,
    bool Function()? shouldSkip,
  }) async {
    if (shouldSkip?.call() == true) return;
    if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
      return;
    }
    final level = urgency == 'critical' ? 'critical' : 'normal';
    final shown = await BistreHostBridge.invokeBool(
      'showNotification',
      <String, Object?>{
        'title': 'Bistre',
        'body': body,
        'playSound': false,
        'urgency': level,
        if (threadId != null && threadId.isNotEmpty) 'threadId': threadId,
      },
    );
    if (shown && playSound) {
      unawaited(playNotificationSound(cue: cue, respectSystemQuiet: true));
    }
  }
}
