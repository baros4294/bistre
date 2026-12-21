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

  static Future<bool> _invokeSaf(String method, String path, String tag) async {
    try {
      return await _channel.invokeMethod<bool>(method, <String, Object?>{
            'path': path,
          }) ??
          false;
    } on PlatformException catch (e) {
      debugPrint('[bistre] non-fatal $tag: $e');
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// Flushes a staged Android SAF export file into its chosen `content://` URI.
  static Future<bool> commitSavedFile(String path) async =>
      !_requiresSafCommit ||
      await _invokeSaf('commitSavedFile', path, 'commit_saved_file');

  /// Cleans up a staged Android SAF export file when writing fails before commit.
  static Future<void> discardSavedFile(String path) async {
    if (_requiresSafCommit) {
      await _invokeSaf('discardSavedFile', path, 'discard_saved_file');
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
