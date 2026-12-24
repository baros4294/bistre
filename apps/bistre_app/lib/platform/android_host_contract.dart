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

  static const desktopHostChannel = 'bistre/desktop_host';
  static const powerGuardChannel = 'dev.bistre.app/power_guard';

  // Host-to-Dart callbacks emitted on `bistre/desktop_host`.
  static const callbackSharedText = 'onSharedText';
  static const callbackWorkspaceSyncResult = 'onWorkspaceSyncResult';
  static const callbackPendingPickerResult = 'onPendingPickerResult';
  static const callbackFilesDropped = 'onFilesDropped';
  static const callbackMicPcmChunk = 'onMicPcmChunk';
  static const callbackMediaPlaybackFailed = 'onMediaPlaybackFailed';

  static const androidDesktopHostCallbacks = <String>{
    callbackSharedText,
    callbackWorkspaceSyncResult,
    callbackPendingPickerResult,
    callbackFilesDropped,
    callbackMicPcmChunk,
    callbackMediaPlaybackFailed,
  };

  // Dart-to-Host cold-start replay methods on `bistre/desktop_host`.
  static const methodConsumePendingSharedText = 'consumePendingSharedText';
  static const methodConsumePendingHandoffs = 'consumePendingHandoffs';

  // Typed `HostHandoff` envelope keys, kinds, and payload keys.
  static const handoffKeyId = 'id';
  static const handoffKeyKind = 'kind';
  static const handoffKeyPayload = 'payload';
  static const handoffKindSharedText = 'sharedText';
  static const handoffKindPickerResult = 'pickerResult';
  static const handoffKindOpenThread = 'openThread';
  static const handoffPayloadKeyText = 'text';
  static const handoffPayloadKeyThreadId = 'threadId';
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

String _str(Map<Object?, Object?> m, String key) =>
    (m[key] as String? ?? '').trim();

/// Typed kind for a unified cold-start or live [HostHandoff].
enum HostHandoffKind {
  sharedText,
  pickerResult,
  openThread;

  String get wireName => switch (this) {
    HostHandoffKind.sharedText => AndroidHostContract.handoffKindSharedText,
    HostHandoffKind.pickerResult => AndroidHostContract.handoffKindPickerResult,
    HostHandoffKind.openThread => AndroidHostContract.handoffKindOpenThread,
  };

  static HostHandoffKind? tryParse(String raw) => switch (raw) {
    AndroidHostContract.handoffKindSharedText => HostHandoffKind.sharedText,
    AndroidHostContract.handoffKindPickerResult => HostHandoffKind.pickerResult,
    AndroidHostContract.handoffKindOpenThread => HostHandoffKind.openThread,
    _ => null,
  };
}

/// Shared typed native-to-Flutter handoff envelope (`id`, `kind`, `payload`).
class HostHandoff {
  const HostHandoff({
    required this.id,
    required this.kind,
    required this.payload,
  });

  factory HostHandoff.sharedText(String text, {String id = ''}) => HostHandoff(
    id: id,
    kind: HostHandoffKind.sharedText,
    payload: <String, String>{
      AndroidHostContract.handoffPayloadKeyText: text.trim(),
    },
  );

  factory HostHandoff.pickerResult({
    required String kind,
    required String path,
    String id = '',
  }) => HostHandoff(
    id: id,
    kind: HostHandoffKind.pickerResult,
    payload: <String, String>{
      AndroidHostContract.pickerKeyKind: kind.trim(),
      AndroidHostContract.pickerKeyPath: path.trim(),
    },
  );

  factory HostHandoff.openThread(String threadId, {String id = ''}) =>
      HostHandoff(
        id: id,
        kind: HostHandoffKind.openThread,
        payload: <String, String>{
          AndroidHostContract.handoffPayloadKeyThreadId: threadId.trim(),
        },
      );

  final String id;
  final HostHandoffKind kind;
  final Map<String, String> payload;

  String get sharedText =>
      (payload[AndroidHostContract.handoffPayloadKeyText] ?? '').trim();

  AndroidPendingPickerResult? get pickerResult =>
      kind == HostHandoffKind.pickerResult
      ? AndroidPendingPickerResult.tryParse(<String, Object?>{
          ...payload,
          if (id.isNotEmpty) AndroidHostContract.handoffKeyId: id,
        })
      : null;

  String get threadId =>
      (payload[AndroidHostContract.handoffPayloadKeyThreadId] ?? '').trim();

  static HostHandoff? tryParse(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final id = _str(raw, AndroidHostContract.handoffKeyId);
    final kind = HostHandoffKind.tryParse(
      _str(raw, AndroidHostContract.handoffKeyKind),
    );
    final rawPayload = raw[AndroidHostContract.handoffKeyPayload];
    if (id.isEmpty || kind == null || rawPayload is! Map<Object?, Object?>) {
      return null;
    }
    final payload = <String, String>{
      for (final e in rawPayload.entries)
        if (e.key is String && e.value is String)
          e.key! as String: (e.value! as String).trim(),
    };
    final handoff = HostHandoff(id: id, kind: kind, payload: payload);
    return switch (kind) {
      HostHandoffKind.sharedText => handoff.sharedText.isEmpty ? null : handoff,
      HostHandoffKind.pickerResult =>
        handoff.pickerResult == null ? null : handoff,
      HostHandoffKind.openThread => handoff,
    };
  }

  static List<HostHandoff> parseList(Object? raw) => raw is! List<Object?>
      ? const <HostHandoff>[]
      : <HostHandoff>[
          for (final item in raw)
            if (tryParse(item) case final parsed?) parsed,
        ];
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
    final k = _str(raw, AndroidHostContract.pickerKeyKind);
    final p = _str(raw, AndroidHostContract.pickerKeyPath);
    final id = _str(raw, AndroidHostContract.handoffKeyId);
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
    final p = _str(raw, AndroidHostContract.syncConflictKeyPath);
    final r = _str(raw, AndroidHostContract.syncConflictKeyReason);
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

  static final _sharedText = <void Function(String)>{};
  static final _workspaceSync =
      <void Function(List<AndroidWorkspaceSyncReport>)>{};
  static final _pendingPicker = <void Function(AndroidPendingPickerResult)>{};

  static void _notify<T>(Set<void Function(T)> listeners, T value) {
    for (final cb in List<void Function(T)>.of(listeners)) {
      cb(value);
    }
  }

  static bool handleHostCall(MethodCall call) {
    switch (call.method) {
      case AndroidHostContract.callbackSharedText:
        if (call.arguments case final String t when t.trim().isNotEmpty) {
          _notify(_sharedText, t);
        }
      case AndroidHostContract.callbackWorkspaceSyncResult:
        final reports = AndroidWorkspaceSyncReport.parseList(call.arguments);
        if (reports.isNotEmpty) _notify(_workspaceSync, reports);
      case AndroidHostContract.callbackPendingPickerResult:
        if (AndroidPendingPickerResult.tryParse(call.arguments) case final p?) {
          _notify(_pendingPicker, p);
        }
      default:
        return false;
    }
    return true;
  }

  static VoidCallback attachAll({
    void Function(String)? onSharedText,
    void Function(List<AndroidWorkspaceSyncReport>)? onWorkspaceSync,
    void Function(AndroidPendingPickerResult)? onPendingPicker,
    VoidCallback? ensureHandler,
  }) {
    if (onSharedText != null) _sharedText.add(onSharedText);
    if (onWorkspaceSync != null) _workspaceSync.add(onWorkspaceSync);
    if (onPendingPicker != null) _pendingPicker.add(onPendingPicker);
    if ((onSharedText ?? onWorkspaceSync ?? onPendingPicker) != null) {
      ensureHandler?.call();
    }
    return () {
      _sharedText.remove(onSharedText);
      _workspaceSync.remove(onWorkspaceSync);
      _pendingPicker.remove(onPendingPicker);
    };
  }

  static Future<String?> consumePendingSharedText({
    MethodChannel channel = const MethodChannel(
      AndroidHostContract.desktopHostChannel,
    ),
    bool? isAndroidOverride,
  }) async {
    if (!(isAndroidOverride ?? Platform.isAndroid)) return null;
    final t = (await invokeHostChannel<String?>(
      channel,
      AndroidHostContract.methodConsumePendingSharedText,
      null,
    ))?.trim();
    return t == null || t.isEmpty ? null : t;
  }

  static Future<List<HostHandoff>> consumePendingHandoffs({
    MethodChannel channel = const MethodChannel(
      AndroidHostContract.desktopHostChannel,
    ),
    bool? isSupportedOverride,
  }) async {
    final supported =
        isSupportedOverride ?? (Platform.isAndroid || Platform.isLinux);
    if (!supported) return const <HostHandoff>[];
    final raw = await invokeHostChannel<Object?>(
      channel,
      AndroidHostContract.methodConsumePendingHandoffs,
      null,
    );
    return HostHandoff.parseList(raw);
  }
}
