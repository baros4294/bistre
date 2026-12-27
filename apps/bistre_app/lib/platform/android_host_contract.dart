import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'target_platform.dart';
import 'vault_key_host.dart';

/// Invokes [method] on [channel], returning [fallback] on null/platform/missing-plugin errors.
Future<T> invokeHostChannel<T>(
  MethodChannel channel,
  String method,
  T fallback, {
  Object? args,
  void Function(PlatformException e)? onPlatformError,
}) async {
  try {
    return await channel.invokeMethod<T>(method, args) ?? fallback;
  } on PlatformException catch (e) {
    onPlatformError?.call(e);
    return fallback;
  } on MissingPluginException {
    return fallback;
  }
}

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
      callbackWorkspaceSyncResult = 'onWorkspaceSyncResult',
      callbackPendingPickerResult = 'onPendingPickerResult',
      callbackFilesDropped = 'onFilesDropped',
      callbackMicPcmChunk = 'onMicPcmChunk',
      callbackMediaPlaybackFailed = 'onMediaPlaybackFailed';

  static const androidDesktopHostCallbacks = <String>{
    callbackFlutterUiDisplayed,
    callbackSharedText,
    callbackWorkspaceSyncResult,
    callbackPendingPickerResult,
    callbackFilesDropped,
    callbackMicPcmChunk,
    callbackMediaPlaybackFailed,
  };

  // Dart-to-Host cold-start replay, display gate, and idle compaction methods on `bistre/desktop_host`.
  static const methodConsumePendingSharedText = 'consumePendingSharedText',
      methodConsumePendingHandoffs = 'consumePendingHandoffs',
      methodWaitForFirstFrameDisplayed = 'waitForFirstFrameDisplayed',
      methodWaitForDeferredMaintenance = 'waitForDeferredMaintenance',
      methodTrimHostMemory = 'trimHostMemory';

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

/// Typed kind for a unified cold-start or live [HostHandoff].
enum HostHandoffKind {
  sharedText,
  pickerResult,
  openThread;

  static HostHandoffKind? tryParse(String raw) => switch (raw) {
    _C.handoffKindSharedText => sharedText,
    _C.handoffKindPickerResult => pickerResult,
    _C.handoffKindOpenThread => openThread,
    _ => null,
  };
}

/// Shared typed native-to-Flutter handoff envelope (`id`, `kind`, `payload`).
class HostHandoff {
  const HostHandoff(
    this.id,
    this.kind, [
    this.value = '',
    this.pickerKind = '',
  ]);

  factory HostHandoff.sharedText(String text, {String id = ''}) =>
      HostHandoff(id, HostHandoffKind.sharedText, text.trim());

  factory HostHandoff.pickerResult({
    required String kind,
    required String path,
    String id = '',
  }) => HostHandoff(id, HostHandoffKind.pickerResult, path.trim(), kind.trim());

  factory HostHandoff.openThread(String threadId, {String id = ''}) =>
      HostHandoff(id, HostHandoffKind.openThread, threadId.trim());

  final String id, value, pickerKind;
  final HostHandoffKind kind;

  String get sharedText => kind == HostHandoffKind.sharedText ? value : '';
  String get threadId => kind == HostHandoffKind.openThread ? value : '';
  AndroidPendingPickerResult? get pickerResult =>
      kind == HostHandoffKind.pickerResult &&
          pickerKind.isNotEmpty &&
          value.isNotEmpty
      ? AndroidPendingPickerResult(
          kind: pickerKind,
          path: value,
          id: id.isEmpty ? null : id,
        )
      : null;

  static HostHandoff? tryParse(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final id = _str(raw, _C.handoffKeyId);
    final kind = HostHandoffKind.tryParse(_str(raw, _C.handoffKeyKind));
    final p = raw[_C.handoffKeyPayload];
    if (id.isEmpty || kind == null || p is! Map<Object?, Object?>) return null;
    if (kind == HostHandoffKind.sharedText) {
      final t = _str(p, _C.handoffPayloadKeyText);
      return t.isEmpty ? null : HostHandoff.sharedText(t, id: id);
    }
    if (kind == HostHandoffKind.pickerResult) {
      final r = AndroidPendingPickerResult.tryParse(p);
      return r == null
          ? null
          : HostHandoff.pickerResult(kind: r.kind, path: r.path, id: id);
    }
    return HostHandoff.openThread(
      _str(p, _C.handoffPayloadKeyThreadId),
      id: id,
    );
  }

  static List<HostHandoff> parseList(Object? raw) => raw is! List<Object?>
      ? const <HostHandoff>[]
      : [for (final item in raw) ?tryParse(item)];
}

/// Typed payload for `onPendingPickerResult` after Android activity recreation.
class AndroidPendingPickerResult {
  const AndroidPendingPickerResult({
    required this.kind,
    required this.path,
    this.id,
  });

  final String kind, path;
  final String? id;

  static AndroidPendingPickerResult? tryParse(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final k = _str(raw, _C.pickerKeyKind), p = _str(raw, _C.pickerKeyPath);
    final id = _str(raw, _C.handoffKeyId);
    return k.isEmpty || p.isEmpty
        ? null
        : AndroidPendingPickerResult(
            kind: k,
            path: p,
            id: id.isEmpty ? null : id,
          );
  }
}

/// One conflict entry inside an [AndroidWorkspaceSyncReport].
class AndroidWorkspaceSyncConflict {
  const AndroidWorkspaceSyncConflict({
    required this.path,
    required this.reason,
  });

  final String path, reason;

  static AndroidWorkspaceSyncConflict? tryParse(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final p = _str(raw, _C.syncConflictKeyPath);
    final r = _str(raw, _C.syncConflictKeyReason);
    return p.isEmpty && r.isEmpty
        ? null
        : AndroidWorkspaceSyncConflict(path: p, reason: r);
  }
}

/// Typed payload item for `onWorkspaceSyncResult` emitted by `SafWorkspaceMirror`.
class AndroidWorkspaceSyncReport {
  const AndroidWorkspaceSyncReport({
    required this.ok,
    required this.mirrorPath,
    this.conflicts = const <AndroidWorkspaceSyncConflict>[],
    this.error,
  });

  final bool ok;
  final String mirrorPath;
  final List<AndroidWorkspaceSyncConflict> conflicts;
  final String? error;

  bool get hasIssue =>
      conflicts.isNotEmpty || (error != null && error!.isNotEmpty);

  static AndroidWorkspaceSyncReport? tryParse(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final error = _str(raw, _C.syncKeyError);
    final conflicts = [
      if (raw[_C.syncKeyConflicts] case final List<Object?> xs)
        for (final item in xs) ?AndroidWorkspaceSyncConflict.tryParse(item),
    ];
    return AndroidWorkspaceSyncReport(
      ok: raw[_C.syncKeyOk] as bool? ?? (conflicts.isEmpty && error.isEmpty),
      mirrorPath: _str(raw, _C.syncKeyMirrorPath),
      conflicts: conflicts,
      error: error.isEmpty ? null : error,
    );
  }

  static List<AndroidWorkspaceSyncReport> parseList(Object? raw) =>
      raw is! List<Object?>
      ? const <AndroidWorkspaceSyncReport>[]
      : [for (final item in raw) ?tryParse(item)];
}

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

  @visibleForTesting
  static void resetBootstrapPrewarmForTest() {
    final prev = _bootstrapPrewarm?.vaultKey;
    if (prev is AndroidVaultKeyReady) wipeVaultKeyBytes(prev.bytes);
    _bootstrapPrewarm = null;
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

  static VoidCallback attachAll({
    VoidCallback? onFlutterUiDisplayed,
    void Function(String)? onSharedText,
    void Function(List<AndroidWorkspaceSyncReport>)? onWorkspaceSync,
    void Function(AndroidPendingPickerResult)? onPendingPicker,
    VoidCallback? ensureHandler,
  }) {
    if (onFlutterUiDisplayed != null) {
      _flutterUiDisplayed.add(onFlutterUiDisplayed);
    }
    if (onSharedText != null) _sharedText.add(onSharedText);
    if (onWorkspaceSync != null) _workspaceSync.add(onWorkspaceSync);
    if (onPendingPicker != null) _pendingPicker.add(onPendingPicker);
    if (onFlutterUiDisplayed != null ||
        (onSharedText ?? onWorkspaceSync ?? onPendingPicker) != null) {
      ensureHandler?.call();
    }
    return () {
      _flutterUiDisplayed.remove(onFlutterUiDisplayed);
      _sharedText.remove(onSharedText);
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

  @visibleForTesting
  static void resetFirstFrameGateForTest() {
    _firstFrameDisplayed = null;
  }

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

  static Future<List<HostHandoff>> consumePendingHandoffs({
    MethodChannel channel = const MethodChannel(_C.desktopHostChannel),
    bool? isSupportedOverride,
  }) async => !(isSupportedOverride ?? (kTargetIsAndroid || kTargetIsLinux))
      ? const <HostHandoff>[]
      : HostHandoff.parseList(
          await invokeHostChannel<Object?>(
            channel,
            _C.methodConsumePendingHandoffs,
            null,
          ),
        );
}
