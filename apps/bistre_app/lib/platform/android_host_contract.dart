import 'dart:io';

import 'package:flutter/services.dart';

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

/// Typed payload for `onPendingPickerResult` after Android activity recreation.
class AndroidPendingPickerResult {
  const AndroidPendingPickerResult({required this.kind, required this.path});

  final String kind;
  final String path;

  static AndroidPendingPickerResult? tryParse(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final kind = (raw[AndroidHostContract.pickerKeyKind] as String? ?? '')
        .trim();
    final path = (raw[AndroidHostContract.pickerKeyPath] as String? ?? '')
        .trim();
    if (kind.isEmpty || path.isEmpty) return null;
    return AndroidPendingPickerResult(kind: kind, path: path);
  }
}

/// One conflict entry inside an [AndroidWorkspaceSyncReport].
class AndroidWorkspaceSyncConflict {
  const AndroidWorkspaceSyncConflict({
    required this.path,
    required this.reason,
  });

  final String path;
  final String reason;

  static AndroidWorkspaceSyncConflict? tryParse(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final path = (raw[AndroidHostContract.syncConflictKeyPath] as String? ?? '')
        .trim();
    final reason =
        (raw[AndroidHostContract.syncConflictKeyReason] as String? ?? '')
            .trim();
    if (path.isEmpty && reason.isEmpty) return null;
    return AndroidWorkspaceSyncConflict(path: path, reason: reason);
  }
}

/// Typed payload item for `onWorkspaceSyncResult` emitted by `SafWorkspaceMirror`.
class AndroidWorkspaceSyncReport {
  const AndroidWorkspaceSyncReport({
    required this.ok,
    required this.mirrorPath,
    this.created = 0,
    this.updated = 0,
    this.deleted = 0,
    this.skipped = 0,
    this.conflicts = const <AndroidWorkspaceSyncConflict>[],
    this.error,
  });

  final bool ok;
  final String mirrorPath;
  final int created, updated, deleted, skipped;
  final List<AndroidWorkspaceSyncConflict> conflicts;
  final String? error;

  bool get hasIssue =>
      conflicts.isNotEmpty || (error != null && error!.isNotEmpty);

  static AndroidWorkspaceSyncReport? tryParse(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final mirrorPath =
        (raw[AndroidHostContract.syncKeyMirrorPath] as String? ?? '').trim();
    final error = (raw[AndroidHostContract.syncKeyError] as String?)?.trim();
    final rawConflicts = raw[AndroidHostContract.syncKeyConflicts];
    final conflicts = <AndroidWorkspaceSyncConflict>[
      if (rawConflicts is List<Object?>)
        for (final item in rawConflicts)
          if (AndroidWorkspaceSyncConflict.tryParse(item) case final parsed?)
            parsed,
    ];
    final ok =
        raw[AndroidHostContract.syncKeyOk] as bool? ??
        (conflicts.isEmpty && (error == null || error.isEmpty));
    return AndroidWorkspaceSyncReport(
      ok: ok,
      mirrorPath: mirrorPath,
      created: (raw[AndroidHostContract.syncKeyCreated] as num?)?.toInt() ?? 0,
      updated: (raw[AndroidHostContract.syncKeyUpdated] as num?)?.toInt() ?? 0,
      deleted: (raw[AndroidHostContract.syncKeyDeleted] as num?)?.toInt() ?? 0,
      skipped: (raw[AndroidHostContract.syncKeySkipped] as num?)?.toInt() ?? 0,
      conflicts: conflicts,
      error: (error == null || error.isEmpty) ? null : error,
    );
  }

  static List<AndroidWorkspaceSyncReport> parseList(Object? raw) {
    if (raw is! List<Object?>) return const <AndroidWorkspaceSyncReport>[];
    return <AndroidWorkspaceSyncReport>[
      for (final item in raw)
        if (tryParse(item) case final parsed?) parsed,
    ];
  }
}

/// Typed arguments for `dev.bistre.app/power_guard` -> `startAgentService`.
class AndroidAgentServiceArgs {
  const AndroidAgentServiceArgs({
    required this.activeCount,
    required this.summary,
    this.holdLocks = true,
    this.keepReady = false,
    this.needsMic = false,
    this.needsMediaPlayback = false,
  });

  final int activeCount;
  final String summary;
  final bool holdLocks, keepReady, needsMic, needsMediaPlayback;

  Map<String, Object?> toMap() => <String, Object?>{
    AndroidHostContract.argActiveCount: activeCount,
    AndroidHostContract.argSummary: summary,
    AndroidHostContract.argHoldLocks: holdLocks,
    AndroidHostContract.argKeepReady: keepReady,
    AndroidHostContract.argNeedsMic: needsMic,
    AndroidHostContract.argNeedsMediaPlayback: needsMediaPlayback,
  };
}

/// Routes an Android host callback or falls back to desktop quick-ask handling.
void routeAndroidHostCall(MethodCall call, bool Function(MethodCall) fallback) {
  if (!BistreAndroidHostCallbacks.handleHostCall(call)) fallback(call);
}

/// Listener registry and dispatcher for Android-specific `bistre/desktop_host` callbacks.
class BistreAndroidHostCallbacks {
  const BistreAndroidHostCallbacks._();

  static final Set<void Function(String)> _sharedTextListeners =
      <void Function(String)>{};
  static final Set<void Function(List<AndroidWorkspaceSyncReport>)>
  _workspaceSyncListeners = <void Function(List<AndroidWorkspaceSyncReport>)>{};
  static final Set<void Function(AndroidPendingPickerResult)>
  _pendingPickerListeners = <void Function(AndroidPendingPickerResult)>{};

  static bool handleHostCall(MethodCall call) {
    switch (call.method) {
      case AndroidHostContract.callbackSharedText:
        if (call.arguments case final String text when text.trim().isNotEmpty) {
          for (final cb in List<void Function(String)>.of(
            _sharedTextListeners,
          )) {
            cb(text);
          }
        }
        return true;
      case AndroidHostContract.callbackWorkspaceSyncResult:
        final reports = AndroidWorkspaceSyncReport.parseList(call.arguments);
        if (reports.isNotEmpty) {
          for (final cb
              in List<void Function(List<AndroidWorkspaceSyncReport>)>.of(
                _workspaceSyncListeners,
              )) {
            cb(reports);
          }
        }
        return true;
      case AndroidHostContract.callbackPendingPickerResult:
        final parsed = AndroidPendingPickerResult.tryParse(call.arguments);
        if (parsed != null) {
          for (final cb in List<void Function(AndroidPendingPickerResult)>.of(
            _pendingPickerListeners,
          )) {
            cb(parsed);
          }
        }
        return true;
      default:
        return false;
    }
  }

  static VoidCallback attachSharedTextListener(
    void Function(String) cb, {
    VoidCallback? ensureHandler,
  }) {
    _sharedTextListeners.add(cb);
    ensureHandler?.call();
    return () => _sharedTextListeners.remove(cb);
  }

  static void detachSharedTextListener(void Function(String) cb) =>
      _sharedTextListeners.remove(cb);

  static VoidCallback attachWorkspaceSyncResultListener(
    void Function(List<AndroidWorkspaceSyncReport>) cb, {
    VoidCallback? ensureHandler,
  }) {
    _workspaceSyncListeners.add(cb);
    ensureHandler?.call();
    return () => _workspaceSyncListeners.remove(cb);
  }

  static void detachWorkspaceSyncResultListener(
    void Function(List<AndroidWorkspaceSyncReport>) cb,
  ) => _workspaceSyncListeners.remove(cb);

  static VoidCallback attachPendingPickerResultListener(
    void Function(AndroidPendingPickerResult) cb, {
    VoidCallback? ensureHandler,
  }) {
    _pendingPickerListeners.add(cb);
    ensureHandler?.call();
    return () => _pendingPickerListeners.remove(cb);
  }

  static void detachPendingPickerResultListener(
    void Function(AndroidPendingPickerResult) cb,
  ) => _pendingPickerListeners.remove(cb);

  static Future<String?> consumePendingSharedText({
    MethodChannel channel = const MethodChannel(
      AndroidHostContract.desktopHostChannel,
    ),
    bool? isAndroidOverride,
  }) async {
    if (!(isAndroidOverride ?? Platform.isAndroid)) return null;
    try {
      final raw = await channel.invokeMethod<String>(
        AndroidHostContract.methodConsumePendingSharedText,
      );
      final trimmed = raw?.trim();
      return (trimmed == null || trimmed.isEmpty) ? null : trimmed;
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }
}
