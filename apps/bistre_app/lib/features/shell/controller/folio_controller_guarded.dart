import '../../../app/shell_notifiers.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'folio_controller_base.dart';

/// Shared error-handling helpers for [FolioControllerBase] mixins.
extension FolioControllerGuarded on FolioControllerBase {
  /// Runs [action], routing any thrown error through [fail], [failWithToast], or [noteNonFatal].
  Future<void> runGuarded(
    Future<void> Function() action, {
    String? nonFatalTag,
    String? threadId,
    bool toast = false,
  }) => runOr<void>(
    action,
    null,
    nonFatalTag: nonFatalTag,
    threadId: threadId,
    toast: toast,
  );

  /// Runs [action] returning [fallback] on error after reporting via [fail], [failWithToast],
  /// or [noteNonFatal].
  Future<T> runOr<T>(
    Future<T> Function() action,
    T fallback, {
    String? nonFatalTag,
    String? threadId,
    bool toast = false,
  }) async {
    try {
      return await action();
    } catch (e) {
      if (nonFatalTag != null) {
        noteNonFatal(nonFatalTag, e);
      } else if (toast) {
        failWithToast(e);
      } else {
        fail(e, threadId: threadId);
      }
      return fallback;
    }
  }

  void failWithToast(Object error) {
    fail(error);
    showToast(
      L10nKey.byKey[FolioControllerBase.extractDiagKey(error)] ??
          L10nKey.diagStorageIoError,
      tone: ToastTone.error,
    );
  }
}
