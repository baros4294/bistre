import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'desktop_host.dart';

/// Outcome of a cross-platform save-file flow ([BistreFileTransferHost.saveFileWith]).
enum SaveFileResult { cancelled, saved, writeFailed, commitFailed }

/// Coordinates local file exports across Windows, Linux, and Android SAF.
///
/// On desktop, [BistreDesktopHost.saveLocalFile] returns the final destination path directly.
/// On Android, `ACTION_CREATE_DOCUMENT` returns a temporary POSIX staging path so Rust and
/// Dart writers operate unchanged, and [commitSavedFile] streams that file into the chosen
/// `content://` URI before deleting the staged copy.
class BistreFileTransferHost {
  static const MethodChannel _channel = MethodChannel('bistre/desktop_host');

  /// Test-only override to simulate Android SAF commit/discard semantics on host tests.
  @visibleForTesting
  static bool? requireSafCommitOverride;

  static bool get _requiresSafCommit =>
      requireSafCommitOverride ?? Platform.isAndroid;

  /// Flushes a staged Android SAF export file into its chosen `content://` URI.
  static Future<bool> commitSavedFile(String path) async {
    if (!_requiresSafCommit) return true;
    try {
      return await _channel.invokeMethod<bool>(
            'commitSavedFile',
            <String, Object?>{'path': path},
          ) ??
          false;
    } on PlatformException catch (e) {
      // SAF destination stream failed or was revoked; report false so the UI surfaces an error.
      debugPrint('[bistre] non-fatal commit_saved_file: $e');
      return false;
    } on MissingPluginException {
      // Host embedder without Android SAF handler cannot commit the staged export.
      return false;
    }
  }

  /// Cleans up a staged Android SAF export file when writing fails before commit.
  static Future<void> discardSavedFile(String path) async {
    if (!_requiresSafCommit) return;
    try {
      await _channel.invokeMethod<bool>('discardSavedFile', <String, Object?>{
        'path': path,
      });
    } on PlatformException catch (e) {
      // Best-effort cleanup of the staged file; stale cache dirs are pruned on next launch.
      debugPrint('[bistre] non-fatal discard_saved_file: $e');
    } on MissingPluginException {
      // Host embedder without Android SAF handler has no staged URI to discard.
      return;
    }
  }

  /// Prompts the user for an export location, runs [writeToPath], and commits to Android SAF.
  static Future<SaveFileResult> saveFileWith({
    required String title,
    required String defaultName,
    required String filterLabel,
    required String filterSpec,
    required Future<bool> Function(String destPath) writeToPath,
  }) async {
    final chosen = await BistreDesktopHost.saveLocalFile(
      title: title,
      defaultName: defaultName,
      filterLabel: filterLabel,
      filterSpec: filterSpec,
    );
    if (chosen == null || chosen.isEmpty) return SaveFileResult.cancelled;

    var wrote = false;
    try {
      wrote = await writeToPath(chosen);
    } on Object catch (e) {
      debugPrint('[bistre] non-fatal save_file_write: $e');
      wrote = false;
    }
    if (!wrote) {
      await discardSavedFile(chosen);
      return SaveFileResult.writeFailed;
    }
    final committed = await commitSavedFile(chosen);
    return committed ? SaveFileResult.saved : SaveFileResult.commitFailed;
  }
}
