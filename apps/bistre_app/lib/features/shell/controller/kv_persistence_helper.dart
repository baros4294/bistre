import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_haptics.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../../platform/power_guard_host.dart';
import 'folio_controller.dart';
import 'folio_controller_base.dart';

/// Shared KV-persistence rollback, error-toast reporting, and keyboard-image
/// validation helpers used across `FolioController` mixins and the composer.
void failControllerWithToast(
  FolioControllerBase ctrl,
  Object error, {
  String? threadId,
}) {
  ctrl.fail(error, threadId: threadId);
  ctrl.showToast(
    L10nKey.byKey[FolioControllerBase.extractDiagKey(error)] ??
        L10nKey.diagStorageIoError,
    tone: ToastTone.error,
  );
}

Future<bool> guardControllerBoolToast(
  FolioControllerBase ctrl,
  Future<void> Function() run, [
  L10nKey? toast,
]) async {
  try {
    await run();
    if (!ctrl.session.disposed && toast != null) ctrl.showToast(toast);
    return true;
  } catch (e) {
    failControllerWithToast(ctrl, e);
    return false;
  }
}

Future<T?> guardControllerOrNull<T>(
  FolioControllerBase ctrl,
  Future<T?> Function() run,
) async {
  try {
    return await run();
  } catch (e) {
    ctrl.fail(e);
    return null;
  }
}

Future<T> runControllerNonFatal<T>(
  FolioControllerBase ctrl,
  String tag,
  Future<T> Function() run,
  T fallback,
) async {
  try {
    return await run();
  } catch (e) {
    ctrl.noteNonFatal(tag, e);
    return fallback;
  }
}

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
}) async {
  try {
    await ctrl.gateway.setKvMeta(key, value);
    if (!ctrl.session.disposed && savedToastKey != null) {
      ctrl.showToast(savedToastKey);
    }
    return true;
  } catch (e) {
    if (!ctrl.session.disposed) revert?.call();
    failControllerWithToast(ctrl, e);
    return false;
  }
}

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
  if (bytes == null || bytes.isEmpty) {
    ctrl.noteNonFatal('keyboard_insert_empty', mimeType);
    ctrl.showToast(L10nKey.toastImageEmpty, tone: ToastTone.error);
    return null;
  }
  if (bytes.length > kMaxPastedImageBytes) {
    ctrl.noteNonFatal('keyboard_insert_too_large', bytes.length);
    ctrl.showToast(
      L10nKey.toastImageTooLarge,
      args: const <String, Object?>{
        'maxMb': kMaxPastedImageBytes ~/ (1024 * 1024),
      },
      tone: ToastTone.error,
    );
    return null;
  }
  final ext = kImageMimeExt[mimeType.trim().toLowerCase()];
  if (ext == null) {
    ctrl.noteNonFatal('keyboard_insert_unsupported_mime', mimeType);
    ctrl.showToast(L10nKey.toastImageUnsupported, tone: ToastTone.error);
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
    final attached = await controller.attachInsertedImage(
      mimeType: content.mimeType,
      bytes: content.data,
      imageFileName: imageFileName,
    );
    if (attached && isMounted()) BistreHaptics.confirm();
  } catch (e) {
    if (isMounted() && !controller.disposed) controller.fail(e);
  }
}

/// Executes a host action request from the Rust engine and sends the reply.
Future<void> executeHostActionRequest(
  FolioControllerBase ctrl,
  HostActionRequestedEvent event,
) async {
  if (event.requestId.isEmpty) return;
  Future<void> reply(bool ok, String text, {String? image}) =>
      ctrl.gateway.respondHostAction(
        requestId: event.requestId,
        ok: ok,
        outputText: text,
        imageBase64: image,
      );
  Map<String, Object?> parsed;
  try {
    final decoded = jsonDecode(event.actionJson);
    parsed = decoded is Map<String, Object?>
        ? decoded
        : const <String, Object?>{};
  } on FormatException {
    await reply(false, 'Malformed host action payload.');
    return;
  }
  if (parsed['action'] == 'termux_shell') {
    final res = await BistrePowerGuardHost.runTermuxShell(
      command: parsed['command'] as String? ?? '',
      workDir: parsed['work_dir'] as String?,
      timeoutMs: (parsed['timeout_ms'] as num?)?.toInt() ?? 30000,
    );
    await reply(res.ok, res.outputText);
    return;
  }
  final res = await BistreDesktopHost.runComputerUseAction(parsed);
  await reply(
    res['ok'] as bool? ?? false,
    res['outputText'] as String? ?? '',
    image: res['imageBase64'] as String?,
  );
}
