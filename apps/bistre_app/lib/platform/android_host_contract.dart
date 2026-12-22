import 'dart:io';

import 'package:flutter/services.dart';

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

  static const String desktopHostChannel = 'bistre/desktop_host';
  static const String powerGuardChannel = 'dev.bistre.app/power_guard';

  // Host-to-Dart callbacks emitted on `bistre/desktop_host`.
  static const String callbackSharedText = 'onSharedText';
  static const String callbackWorkspaceSyncResult = 'onWorkspaceSyncResult';
  static const String callbackPendingPickerResult = 'onPendingPickerResult';
  static const String callbackFilesDropped = 'onFilesDropped';
  static const String callbackMicPcmChunk = 'onMicPcmChunk';
  static const String callbackMediaPlaybackFailed = 'onMediaPlaybackFailed';

  static const Set<String> androidDesktopHostCallbacks = <String>{
    callbackSharedText,
    callbackWorkspaceSyncResult,
    callbackPendingPickerResult,
    callbackFilesDropped,
    callbackMicPcmChunk,
    callbackMediaPlaybackFailed,
  };

  // Dart-to-Host cold-start replay method on `bistre/desktop_host`.
  static const String methodConsumePendingSharedText =
      'consumePendingSharedText';

  // `onPendingPickerResult` payload keys and kinds.
  static const String pickerKeyKind = 'kind';
  static const String pickerKeyPath = 'path';
  static const String pickerKindFile = 'file';
  static const String pickerKindFolder = 'folder';
  static const String pickerKindSave = 'save';

  // `onWorkspaceSyncResult` report item keys.
  static const String syncKeyOk = 'ok';
  static const String syncKeyMirrorPath = 'mirrorPath';
  static const String syncKeyCreated = 'created';
  static const String syncKeyUpdated = 'updated';
  static const String syncKeyDeleted = 'deleted';
  static const String syncKeySkipped = 'skipped';
  static const String syncKeyConflicts = 'conflicts';
  static const String syncKeyError = 'error';
  static const String syncConflictKeyPath = 'path';
  static const String syncConflictKeyReason = 'reason';

  // `dev.bistre.app/power_guard` method, callback, and `startAgentService` argument keys.
  static const String methodStartAgentService = 'startAgentService';
  static const String callbackPowerEvent = 'onPowerEvent';
  static const String powerEventKeyEvent = 'event';

  static const String argActiveCount = 'activeCount';
  static const String argSummary = 'summary';
  static const String argHoldLocks = 'holdLocks';
  static const String argKeepReady = 'keepReady';
  static const String argNeedsMic = 'needsMic';
  static const String argNeedsMediaPlayback = 'needsMediaPlayback';

  static const Set<String> startAgentServiceArgs = <String>{
    argActiveCount,
    argSummary,
    argHoldLocks,
    argKeepReady,
    argNeedsMic,
    argNeedsMediaPlayback,
  };
}

String _str(Map<Object?, Object?> m, String key) =>
    (m[key] as String? ?? '').trim();

/// Typed payload for `onPendingPickerResult` after Android activity recreation.
class AndroidPendingPickerResult {
  const AndroidPendingPickerResult({required this.kind, required this.path});

  final String kind, path;

  static AndroidPendingPickerResult? tryParse(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final kind = _str(raw, AndroidHostContract.pickerKeyKind);
    final path = _str(raw, AndroidHostContract.pickerKeyPath);
    return (kind.isEmpty || path.isEmpty)
        ? null
        : AndroidPendingPickerResult(kind: kind, path: path);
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
    final path = _str(raw, AndroidHostContract.syncConflictKeyPath);
    final reason = _str(raw, AndroidHostContract.syncConflictKeyReason);
    return (path.isEmpty && reason.isEmpty)
        ? null
        : AndroidWorkspaceSyncConflict(path: path, reason: reason);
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
    final error = _str(raw, AndroidHostContract.syncKeyError);
    final conflicts = <AndroidWorkspaceSyncConflict>[
      if (raw[AndroidHostContract.syncKeyConflicts] case final List<Object?> xs)
        for (final item in xs)
          if (AndroidWorkspaceSyncConflict.tryParse(item) case final parsed?)
            parsed,
    ];
    return AndroidWorkspaceSyncReport(
      ok:
          raw[AndroidHostContract.syncKeyOk] as bool? ??
          (conflicts.isEmpty && error.isEmpty),
      mirrorPath: _str(raw, AndroidHostContract.syncKeyMirrorPath),
      conflicts: conflicts,
      error: error.isEmpty ? null : error,
    );
  }

  static List<AndroidWorkspaceSyncReport> parseList(Object? raw) =>
      raw is! List<Object?>
      ? const <AndroidWorkspaceSyncReport>[]
      : <AndroidWorkspaceSyncReport>[
          for (final item in raw)
            if (tryParse(item) case final parsed?) parsed,
        ];
}

/// Listener registry and dispatcher for Android-specific `bistre/desktop_host` callbacks.
class BistreAndroidHostCallbacks {
  const BistreAndroidHostCallbacks._();

  static final _sharedTextListeners = <void Function(String)>{};
  static final _workspaceSyncListeners =
      <void Function(List<AndroidWorkspaceSyncReport>)>{};
  static final _pendingPickerListeners =
      <void Function(AndroidPendingPickerResult)>{};

  static void _notify<T>(Set<void Function(T)> listeners, T value) {
    for (final cb in List<void Function(T)>.of(listeners)) {
      cb(value);
    }
  }

  static VoidCallback _attach<T>(
    Set<void Function(T)> listeners,
    void Function(T) cb,
    VoidCallback? ensureHandler,
  ) {
    listeners.add(cb);
    ensureHandler?.call();
    return () => listeners.remove(cb);
  }

  static bool handleHostCall(MethodCall call) {
    switch (call.method) {
      case AndroidHostContract.callbackSharedText:
        if (call.arguments case final String text when text.trim().isNotEmpty) {
          _notify(_sharedTextListeners, text);
        }
        return true;
      case AndroidHostContract.callbackWorkspaceSyncResult:
        final reports = AndroidWorkspaceSyncReport.parseList(call.arguments);
        if (reports.isNotEmpty) _notify(_workspaceSyncListeners, reports);
        return true;
      case AndroidHostContract.callbackPendingPickerResult:
        final parsed = AndroidPendingPickerResult.tryParse(call.arguments);
        if (parsed != null) _notify(_pendingPickerListeners, parsed);
        return true;
      default:
        return false;
    }
  }

  static VoidCallback attachAll({
    void Function(String)? onSharedText,
    void Function(List<AndroidWorkspaceSyncReport>)? onWorkspaceSync,
    void Function(AndroidPendingPickerResult)? onPendingPicker,
    VoidCallback? ensureHandler,
  }) {
    final detach = <VoidCallback>[
      if (onSharedText != null)
        _attach(_sharedTextListeners, onSharedText, ensureHandler),
      if (onWorkspaceSync != null)
        _attach(_workspaceSyncListeners, onWorkspaceSync, ensureHandler),
      if (onPendingPicker != null)
        _attach(_pendingPickerListeners, onPendingPicker, ensureHandler),
    ];
    return () {
      for (final fn in detach) {
        fn();
      }
    };
  }

  static Future<String?> consumePendingSharedText({
    MethodChannel channel = const MethodChannel(
      AndroidHostContract.desktopHostChannel,
    ),
    bool? isAndroidOverride,
  }) async {
    if (!(isAndroidOverride ?? Platform.isAndroid)) return null;
    final trimmed = (await invokeHostChannel<String?>(
      channel,
      AndroidHostContract.methodConsumePendingSharedText,
      null,
    ))?.trim();
    return (trimmed == null || trimmed.isEmpty) ? null : trimmed;
  }
}
