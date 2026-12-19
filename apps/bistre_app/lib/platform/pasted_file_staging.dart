import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;

import 'private_file_permissions.dart';

/// Maximum JSON size accepted when importing chats or settings (`32 MiB`, matches core).
const int kMaxImportJsonBytes = 32 * 1024 * 1024;

/// Maximum JSON size accepted when importing an `.mcp.json` server config (`4 MiB`).
const int kMaxMcpConfigBytes = 4 * 1024 * 1024;

/// Maximum size accepted when reading a workspace `.git/HEAD` file (`16 KiB`).
const int kMaxGitHeadBytes = 16 * 1024;

/// Maximum size accepted for a single pasted attachment staged on disk (`50 MiB`, matches core).
const int kMaxStagedPasteBytes = 50 * 1024 * 1024;

/// Thrown when a bounded streaming read or staged write exceeds its byte ceiling (`A-042`).
class FileSizeLimitException extends FileSystemException {
  const FileSizeLimitException(String path, this.maxBytes)
    : super(
        'diag.validation.invalid_input: file exceeds $maxBytes byte limit',
        path,
      );

  final int maxBytes;
}

/// Streams [file] into memory up to [maxBytes] bytes, aborting immediately on overflow (`A-042`).
Future<Uint8List> readFileBytesCapped(File file, int maxBytes) async {
  RangeError.checkNotNegative(maxBytes, 'maxBytes');
  final builder = BytesBuilder(copy: false);
  await for (final chunk in file.openRead()) {
    if (builder.length + chunk.length > maxBytes) {
      throw FileSizeLimitException(file.path, maxBytes);
    }
    builder.add(chunk);
  }
  return builder.takeBytes();
}

/// Streams [file] up to [maxBytes] raw bytes and decodes with [encoding] (`A-042`).
Future<String> readFileStringCapped(
  File file,
  int maxBytes, {
  Encoding encoding = utf8,
}) async {
  final bytes = await readFileBytesCapped(file, maxBytes);
  return encoding.decode(bytes);
}

const String _kOpenXml = 'application/vnd.openxmlformats-officedocument.';
const String _kOpenDoc = 'application/vnd.oasis.opendocument.';

/// File-picker filter specification for supported composer attachment extensions.
const String kComposerAttachmentFilterSpec =
    '*.png;*.jpg;*.jpeg;*.webp;*.gif;*.pdf;*.docx;*.doc;*.dotx;*.odt;'
    '*.xlsx;*.xls;*.ods;*.pptx;*.ppt;*.odp;*.mp3;*.wav;*.ogg;*.m4a;*.aac;'
    '*.flac;*.mp4;*.webm;*.mov;*.txt;*.md;*.csv;*.tsv;*.json;*.xml;*.yaml;'
    '*.yml;*.rs;*.dart;*.py;*.js;*.ts';

/// Infers attachment MIME type and image flag from [fileName]'s extension.
({String mimeType, bool isImage}) inferAttachmentFileMeta(String fileName) {
  final ext = fileName.contains('.')
      ? fileName.split('.').last.toLowerCase()
      : '';
  final isImage =
      ext == 'png' ||
      ext == 'jpg' ||
      ext == 'jpeg' ||
      ext == 'webp' ||
      ext == 'gif';
  final mimeType = switch (ext) {
    'png' => 'image/png',
    'jpg' || 'jpeg' => 'image/jpeg',
    'webp' => 'image/webp',
    'gif' => 'image/gif',
    'pdf' => 'application/pdf',
    'docx' => '${_kOpenXml}wordprocessingml.document',
    'dotx' => '${_kOpenXml}wordprocessingml.template',
    'doc' => 'application/msword',
    'xlsx' => '${_kOpenXml}spreadsheetml.sheet',
    'xls' => 'application/vnd.ms-excel',
    'pptx' => '${_kOpenXml}presentationml.presentation',
    'ppt' => 'application/vnd.ms-powerpoint',
    'odt' => '${_kOpenDoc}text',
    'ods' => '${_kOpenDoc}spreadsheet',
    'odp' => '${_kOpenDoc}presentation',
    'mp3' => 'audio/mpeg',
    'wav' => 'audio/wav',
    'ogg' => 'audio/ogg',
    'm4a' => 'audio/mp4',
    'aac' => 'audio/aac',
    'flac' => 'audio/flac',
    'mp4' => 'video/mp4',
    'webm' => 'video/webm',
    'mov' => 'video/quicktime',
    'csv' => 'text/csv',
    'tsv' => 'text/tab-separated-values',
    'json' => 'application/json',
    'xml' => 'application/xml',
    _ => 'text/plain',
  };
  return (mimeType: mimeType, isImage: isImage);
}

/// Manages private, owner-only temp staging for pasted composer attachments (`A-042`).
///
/// Pasted files are written with CSPRNG hex filenames inside `<dataDir>/tmp_paste` (or a
/// randomized owner-only directory in `Directory.systemTemp` when no persistent data dir is
/// available), locked to `0700`/`0600` (POSIX) or protected owner-only DACL (Windows),
/// tracked in memory, and unlinked as soon as they are sent, removed, or wiped.
class PastedFileStaging {
  PastedFileStaging({String? dataDir}) : _dataDir = _normalizeDataDir(dataDir);

  static const String stageSubdirName = 'tmp_paste';
  static const int _kRandomBytes = 16;

  static final Random _rng = Random.secure();
  static final Expando<PastedFileStaging> _byOwner = Expando<PastedFileStaging>(
    'bistre_pasted_file_staging',
  );

  String? _dataDir;
  String? _stageDirPath;
  bool _wipedDir = false;
  Future<void> _cleanupQueue = Future<void>.value();
  final Set<String> _trackedPaths = <String>{};
  final Set<String> _pendingAttach = <String>{};

  /// Returns (creating on demand) the staging manager associated with [owner].
  static PastedFileStaging forOwner(Object owner, {String? dataDir}) {
    final existing = _byOwner[owner];
    if (existing != null) {
      existing.configureDataDir(dataDir);
      return existing;
    }
    final created = PastedFileStaging(dataDir: dataDir);
    _byOwner[owner] = created;
    return created;
  }

  /// Clears the pending-attach guard once [path] has been registered on the composer store.
  static void markAttachedFor(Object owner, String path) {
    _byOwner[owner]?.markAttached(path);
  }

  /// Reconciles tracked staged files for [owner] against currently referenced composer paths,
  /// unlinking sent/removed/evicted files immediately and wiping staging when [wipeRequested].
  static void reconcileOwner(
    Object owner,
    Iterable<String> Function() collectActivePaths, {
    bool wipeRequested = false,
    String? dataDir,
  }) {
    final existing = _byOwner[owner];
    if (wipeRequested) {
      final cleanDir = _normalizeDataDir(dataDir);
      if (existing != null) {
        if (!existing._wipedDir) {
          existing._wipedDir = true;
          unawaited(existing.wipeAll(dataDir: cleanDir));
        }
      } else if (cleanDir != null) {
        final created = forOwner(owner, dataDir: cleanDir);
        created._wipedDir = true;
        unawaited(created.wipeAll(dataDir: cleanDir));
      }
      return;
    }
    if (existing == null || existing._trackedPaths.isEmpty) return;
    unawaited(existing.unlinkUnreferenced(collectActivePaths()));
  }

  /// Wipes all staged files and the staging directory associated with [owner].
  static Future<void> wipeOwner(Object owner, {String? dataDir}) async {
    final existing = _byOwner[owner];
    if (existing == null) return;
    await existing.wipeAll(dataDir: dataDir);
  }

  /// Waits for any queued async unlink/wipe tasks for [owner] to complete on disk.
  @visibleForTesting
  static Future<void> flushOwnerForTesting(Object owner) =>
      _byOwner[owner]?.flushPendingCleanup() ?? Future<void>.value();

  /// Waits for any queued async unlink/wipe tasks on this staging instance to finish.
  @visibleForTesting
  Future<void> flushPendingCleanup() => _cleanupQueue;

  Future<void> _enqueueCleanup(Future<void> Function() task) {
    final next = _cleanupQueue.then((_) => task());
    _cleanupQueue = next.catchError((Object error, StackTrace _) {
      debugPrint('[bistre] pasted staging cleanup error: $error');
    });
    return next;
  }

  /// Updates the managed app data directory if a real path becomes available after boot.
  void configureDataDir(String? dataDir) {
    final clean = _normalizeDataDir(dataDir);
    if (clean != null) _dataDir = clean;
  }

  /// Currently tracked staged file paths managed by this instance.
  Set<String> get trackedPaths => Set<String>.unmodifiable(_trackedPaths);

  /// Active staging directory path once created, or `null` before first stage / after wipe.
  String? get stageDirPath => _stageDirPath;

  /// Returns `true` when [path] is currently tracked as a staged paste file.
  bool isStagedPath(String path) => _trackedPaths.contains(path);

  /// Releases the pending-attach guard once [path] has been added to composer attachments.
  void markAttached(String path) {
    _pendingAttach.remove(path);
  }

  /// Stages [bytes] under the private owner-only staging directory with a randomized filename.
  Future<String> stageBytes(
    List<int> bytes, {
    required String fileName,
    bool markPendingAttach = false,
  }) async {
    if (bytes.length > kMaxStagedPasteBytes) {
      throw FileSizeLimitException(fileName, kMaxStagedPasteBytes);
    }
    await _cleanupQueue;
    final dirPath = await _ensurePrivateStageDir();
    final ext = _safeExtension(fileName);
    final filePath = '$dirPath${Platform.pathSeparator}${_randomHex()}.$ext';
    final file = File(filePath);
    await file.writeAsBytes(bytes, flush: true);
    await _verifyContained(dirPath, file.path, isDir: false);
    restrictPathOwnerOnlySync(file.path, isDir: false);
    _wipedDir = false;
    _trackedPaths.add(file.path);
    if (markPendingAttach) {
      _pendingAttach.add(file.path);
    }
    return file.path;
  }

  /// Immediately unlinks [path] if present and stops tracking it.
  Future<void> unlink(String path) {
    _pendingAttach.remove(path);
    _trackedPaths.remove(path);
    return _enqueueCleanup(() => _deleteFileQuietly(path));
  }

  /// Unlinks every tracked staged file no longer present in [activePaths].
  Future<void> unlinkUnreferenced(Iterable<String> activePaths) {
    if (_trackedPaths.isEmpty) return Future<void>.value();
    final active = activePaths.toSet();
    final stale = <String>[
      for (final p in _trackedPaths)
        if (!active.contains(p) && !_pendingAttach.contains(p)) p,
    ];
    if (stale.isEmpty) return Future<void>.value();
    _trackedPaths.removeAll(stale);
    return _enqueueCleanup(() async {
      for (final p in stale) {
        await _deleteFileQuietly(p);
      }
    });
  }

  /// Unlinks all tracked files and removes the entire private staging directory.
  Future<void> wipeAll({String? dataDir}) {
    final paths = _trackedPaths.toList(growable: false);
    _trackedPaths.clear();
    _pendingAttach.clear();
    final dirs = <String>{};
    final activeDir = _stageDirPath;
    _stageDirPath = null;
    if (activeDir != null && activeDir.isNotEmpty) {
      dirs.add(activeDir);
    }
    final cleanData = _normalizeDataDir(dataDir) ?? _dataDir;
    if (cleanData != null) {
      dirs.add('$cleanData${Platform.pathSeparator}$stageSubdirName');
    }
    return _enqueueCleanup(() async {
      for (final p in paths) {
        await _deleteFileQuietly(p);
      }
      for (final dirPath in dirs) {
        await _deleteDirQuietly(dirPath);
      }
    });
  }

  Future<String> _ensurePrivateStageDir() async {
    final target =
        _stageDirPath ??
        (_dataDir != null
            ? '$_dataDir${Platform.pathSeparator}$stageSubdirName'
            : '${Directory.systemTemp.path}${Platform.pathSeparator}'
                  'bistre-paste-stage-${_randomHex()}');
    final dir = Directory(target);
    await dir.create(recursive: true);
    await _verifyContained(dir.parent.path, dir.path, isDir: true);
    restrictPathOwnerOnlySync(dir.path, isDir: true);
    _stageDirPath = dir.path;
    return dir.path;
  }

  static Future<void> _verifyContained(
    String parentPath,
    String childPath, {
    required bool isDir,
  }) async {
    final parentResolved = await Directory(parentPath).resolveSymbolicLinks();
    final childResolved = isDir
        ? await Directory(childPath).resolveSymbolicLinks()
        : await File(childPath).resolveSymbolicLinks();
    final sep = Platform.pathSeparator;
    final prefix = parentResolved.endsWith(sep)
        ? parentResolved
        : '$parentResolved$sep';
    final inside = Platform.isWindows
        ? childResolved.toLowerCase().startsWith(prefix.toLowerCase())
        : childResolved.startsWith(prefix);
    if (!inside) {
      throw FileSystemException(
        'diag.storage.io_error: staged path escaped private directory',
        childPath,
      );
    }
  }

  static String? _normalizeDataDir(String? raw) {
    final trimmed = raw?.trim();
    if (trimmed == null || trimmed.isEmpty || trimmed == 'memory') return null;
    final clean = trimmed.replaceFirst(RegExp(r'[/\\]+$'), '');
    return clean.isEmpty ? trimmed : clean;
  }

  static String _randomHex() {
    final buf = StringBuffer();
    for (var i = 0; i < _kRandomBytes; i++) {
      buf.write(_rng.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return buf.toString();
  }

  static String _safeExtension(String fileName) {
    final dot = fileName.lastIndexOf('.');
    if (dot < 0 || dot + 1 >= fileName.length) return 'bin';
    final clean = fileName
        .substring(dot + 1)
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]'), '');
    if (clean.isEmpty || clean.length > 12) return 'bin';
    return clean;
  }

  static bool _isNotFoundError(FileSystemException e) {
    if (e is PathNotFoundException) return true;
    final code = e.osError?.errorCode;
    return code == 2 || code == 3;
  }

  static Future<void> _deleteFileQuietly(String path) async {
    try {
      await File(path).delete();
    } on FileSystemException catch (e) {
      if (!_isNotFoundError(e)) {
        debugPrint('[bistre] pasted staging file delete failed: ${e.message}');
      }
    }
  }

  static Future<void> _deleteDirQuietly(String path) async {
    try {
      await Directory(path).delete(recursive: true);
    } on FileSystemException catch (e) {
      if (!_isNotFoundError(e)) {
        debugPrint('[bistre] pasted staging dir delete failed: ${e.message}');
      }
    }
  }
}
