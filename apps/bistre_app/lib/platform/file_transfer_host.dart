import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'desktop_host.dart';
import 'desktop_host_helpers.dart' show invokeChannelBool;
import 'target_platform.dart';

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
      !kExcludeAndroidHost && (requireSafCommitOverride ?? kTargetIsAndroid);

  static Future<bool> _invokeSaf(String method, String path) =>
      invokeChannelBool(_channel, method, <String, Object?>{'path': path});

  /// Flushes a staged Android SAF export file into its chosen `content://` URI.
  static Future<bool> commitSavedFile(String path) async =>
      !_requiresSafCommit || await _invokeSaf('commitSavedFile', path);

  /// Cleans up a staged Android SAF export file when writing fails before commit.
  static Future<void> discardSavedFile(String path) async {
    if (_requiresSafCommit) await _invokeSaf('discardSavedFile', path);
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
