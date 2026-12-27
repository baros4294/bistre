import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';

import '../../../app/shell_notifiers.dart';
import '../../../design/controls/bistre_haptics.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/crash_recorder.dart';
import '../../../platform/desktop_host.dart';
import 'folio_controller.dart';
import 'folio_controller_base.dart';

/// Maximum concurrent client-initiated IPC requests per controller batch.
///
/// Kept at 6 so client fan-out stays well below the 16-connection desktop
/// `bistre-daemon` IPC cap.
const int kMaxClientIpcConcurrency = 6;

/// Executes [task] across [items] with at most [maxConcurrency] in-flight calls.
Future<void> runBoundedConcurrency<T>(
  Iterable<T> items,
  Future<void> Function(T item) task, {
  int maxConcurrency = kMaxClientIpcConcurrency,
}) async {
  final list = items is List<T> ? items : items.toList(growable: false);
  if (list.isEmpty) return;
  final limit = maxConcurrency.clamp(1, list.length);
  var nextIndex = 0;
  Future<void> worker() async {
    while (nextIndex < list.length) {
      await task(list[nextIndex++]);
    }
  }

  await Future.wait(List.generate(limit, (_) => worker(), growable: false));
}

/// Cancels active runs for [threadIds] with bounded concurrency and non-fatal logging.
Future<void> cancelActiveRunsBounded(
  FolioControllerBase ctrl,
  Iterable<String> threadIds,
  String logKey,
) => runBoundedConcurrency<String>(
  threadIds,
  (id) => ctrl.nonFatalVoid(logKey, () => ctrl.gateway.cancelActiveRun(id)),
);

/// Bumps revision and reloads the open branch when `(tid, branch)` still matches.
Future<void> reloadBranchAfterMutation(
  FolioControllerBase ctrl,
  String tid,
  BranchStateToken branch,
) async {
  ctrl.threadStore.bumpThreadRevision(tid);
  if (!ctrl.isSameBranchState(tid, branch)) return;
  await ctrl.reloadActiveNodes(tid);
  if (!ctrl.isSameBranchState(tid, branch)) return;
  ctrl.threadStore.selectedChildIndex.clear();
  ctrl.threadStore.branchSelectionVersion++;
  ctrl.threadStore.transitions.invalidateBranch();
}

/// Refreshes engine health and storage stats concurrently unless disposed.
Future<void> refreshStorageHealth(FolioControllerBase ctrl) async {
  final (health, stats) = await (
    ctrl.gateway.getHealth(),
    ctrl.gateway.getStorageStats(),
  ).wait;
  if (ctrl.session.disposed) return;
  ctrl.session.health = health;
  ctrl.catalog.storageStats = stats;
}

/// Shared KV-persistence rollback, error-toast reporting, and keyboard-image
/// validation helpers used across `FolioController` mixins and the composer.
Future<void> copyRedactedDiagnostic(
  FolioControllerBase ctrl,
  String key, {
  required List<String> extra,
  String? detail,
  String? reason,
}) {
  final lines = <String>[
    'diagnostic=$key',
    ...extra,
    if (detail?.trim() case final d? when d.isNotEmpty) 'detail=$d',
    if (reason?.trim() case final r? when r.isNotEmpty) 'reason=$r',
  ];
  return ctrl.copyText(CrashRecorder.redactSecrets(lines.join('\n')));
}

Object? decodeKvJson(String? raw) =>
    raw != null && raw.trim().isNotEmpty ? jsonDecode(raw) : null;

Map<String, Object?>? decodeKvJsonMap(String? raw) =>
    switch (decodeKvJson(raw)) {
      final Map<String, Object?> m => m,
      _ => null,
    };

void applyUiPrefsKvBootstrap(
  UiPrefsStore prefs,
  String? raw,
  void Function(Object error) onError,
) {
  if (tryDecodeJsonMap(raw, onError) case final m?) {
    prefs.uiPrefs = UiDisplayPrefs.fromWireMap(m);
    if (m.containsKey('sidebarTab')) {
      prefs.sidebarTab = SidebarTab.fromStorage(m['sidebarTab']);
    }
  }
}

List<String>? decodeKvStringList(String? raw) => switch (decodeKvJson(raw)) {
  final List<Object?> xs => [
    for (final s in xs.whereType<String>())
      if (s.trim().isNotEmpty) s.trim(),
  ],
  _ => null,
};

void failControllerWithToast(
  FolioControllerBase ctrl,
  Object error, {
  String? threadId,
  L10nKey fallback = L10nKey.diagStorageIoError,
}) {
  ctrl.fail(error, threadId: threadId);
  if (!ctrl.prefs.settingsOpen || (threadId != null && threadId.isNotEmpty)) {
    ctrl.showToast(
      L10nKey.tryFromKey(FolioControllerBase.extractDiagKey(error)) ?? fallback,
      tone: ToastTone.error,
    );
  }
}

Future<T> guardControllerToastOr<T>(
  FolioControllerBase ctrl,
  T fallback,
  Future<T> Function() run, [
  VoidCallback? onError,
]) async {
  try {
    return await run();
  } catch (e) {
    if (!ctrl.session.disposed) onError?.call();
    failControllerWithToast(ctrl, e);
    return fallback;
  }
}

Future<bool> guardControllerBoolToast(
  FolioControllerBase ctrl,
  Future<void> Function() run, [
  L10nKey? toast,
  ToastTone toastTone = ToastTone.info,
  VoidCallback? onError,
]) => guardControllerToastOr<bool>(ctrl, false, () async {
  await run();
  if (!ctrl.session.disposed) {
    if (ctrl.prefs.settingsOpen) ctrl.clearSettingsDiagnostic();
    if (toast != null) ctrl.showToast(toast, tone: toastTone);
  }
  return true;
}, onError);

void showExtendableUndoToast(
  FolioControllerBase ctrl,
  L10nKey key, {
  required VoidCallback onUndo,
  required VoidCallback onExpire,
}) {
  if (ctrl.session.disposed) return;
  ctrl.toast.show(
    ToastMessage(
      key,
      actionKey: L10nKey.toastUndo,
      onAction: onUndo,
      onExpire: onExpire,
      extendable: true,
    ),
    ToastMessage.defaultExtensionDuration,
  );
}

Future<bool> persistControllerKv(
  FolioControllerBase ctrl,
  String key,
  String value, {
  VoidCallback? revert,
  L10nKey? savedToastKey,
}) => guardControllerBoolToast(
  ctrl,
  () => ctrl.gateway.setKvMeta(key, value),
  savedToastKey,
  ToastTone.info,
  revert,
);

Future<bool> persistOptimistic<T>(
  FolioControllerBase ctrl,
  T next,
  T Function() read,
  void Function(T) write,
  Future<bool> Function() persist, {
  L10nKey? savedToastKey,
  int notifyMask = StoreMask.all,
}) async {
  final prev = read();
  write(next);
  ctrl.notify(notifyMask);
  final ok = await persist();
  if (ok) {
    if (!ctrl.session.disposed && savedToastKey != null) {
      ctrl.showToast(savedToastKey);
    }
  } else if (!ctrl.session.disposed && read() == next) {
    write(prev);
    ctrl.notify(notifyMask);
  }
  return ok;
}

/// Validates a keyboard-inserted image payload and emits a localized error toast
/// on rejection. Returns the normalized file extension on success, or `null`.
String? validateInsertedImagePayload(
  FolioControllerBase ctrl, {
  required String mimeType,
  required Uint8List? bytes,
}) {
  void reject(
    String tag,
    Object info,
    L10nKey key, [
    Map<String, Object?>? args,
  ]) {
    ctrl.noteNonFatal(tag, info);
    ctrl.showToast(key, args: args ?? const {}, tone: ToastTone.error);
  }

  if (bytes == null || bytes.isEmpty) {
    reject('keyboard_insert_empty', mimeType, L10nKey.toastImageEmpty);
    return null;
  }
  if (bytes.length > kMaxPastedImageBytes) {
    reject(
      'keyboard_insert_too_large',
      bytes.length,
      L10nKey.toastImageTooLarge,
      const {'maxMb': kMaxPastedImageBytes ~/ (1024 * 1024)},
    );
    return null;
  }
  final ext = kImageMimeExt[mimeType.trim().toLowerCase()];
  if (ext == null) {
    reject(
      'keyboard_insert_unsupported_mime',
      mimeType,
      L10nKey.toastImageUnsupported,
    );
  }
  return ext;
}

/// Safely awaits keyboard image attachment without leaking unhandled errors
/// after composer disposal.
Future<void> handleKeyboardImageInsertion(
  FolioController controller,
  KeyboardInsertedContent content,
  String imageFileName,
  bool Function() isMounted,
) async {
  try {
    final attached = await controller.attachmentController.attachInsertedImage(
      mimeType: content.mimeType,
      bytes: content.data,
      imageFileName: imageFileName,
    );
    if (attached && isMounted()) BistreHaptics.confirm();
  } catch (e) {
    if (isMounted() && !controller.disposed) controller.fail(e);
  }
}
