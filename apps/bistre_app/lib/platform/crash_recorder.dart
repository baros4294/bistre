import 'dart:convert';
import 'dart:io';

import 'private_file_permissions.dart';

/// Local-only, zero-telemetry crash recorder that scrubs secrets before persisting the latest
/// uncaught error to `<dataDir>/last_crash_report.txt` (capped at 16 KiB, owner-only `0600`/ACL).
class CrashRecorder {
  CrashRecorder._();

  static const int maxReportBytes = 16 * 1024;
  static const String _kFileName = 'last_crash_report.txt';
  static const String _kTruncatedSuffix = '\n...[truncated]';
  static int _tmpSeq = 0;

  static final List<RegExp> _secretPatterns = <RegExp>[
    RegExp(r'sk-(?:proj-|ant-|or-v1-)?[A-Za-z0-9_\-]{12,}'),
    RegExp(r'AIzaSy[0-9A-Za-z_\-]{20,}'),
    RegExp(r'xai-[A-Za-z0-9_\-]{16,}'),
    RegExp(r'gsk_[A-Za-z0-9_\-]{16,}'),
    RegExp(r'ghp_[A-Za-z0-9]{20,}'),
    RegExp(r'github_pat_[A-Za-z0-9_]{20,}'),
    RegExp(r'glpat-[A-Za-z0-9_\-]{16,}'),
    RegExp(r'\bAKIA[0-9A-Z]{16}\b'),
    RegExp(
      r'\beyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\b',
    ),
    RegExp(r'ai-provider:v1:[A-Za-z0-9+/=_-]+', caseSensitive: false),
    RegExp(r'(bearer\s+)[A-Za-z0-9._\-+/=]{8,}', caseSensitive: false),
    RegExp(r'(basic\s+)[A-Za-z0-9+/=]{12,}', caseSensitive: false),
    RegExp(r'(https?://)[^/\s:@]+:[^/\s@]+@', caseSensitive: false),
    RegExp(
      r'(["'
      "'"
      r']?(?:api[_-]?key|x-api-key|x-goog-api-key|authorization|token|secret|password|passphrase|key)["'
      "'"
      r']?\s*[:=]\s*["'
      "'"
      r']?)[^\s&;,"'
      "'"
      r'\}]+',
      caseSensitive: false,
    ),
  ];

  static final RegExp _homePathPattern = RegExp(
    r'(?:C:\\Users\\[^\\\s"\x27]+|/(?:Users|home)/[^/\s"\x27]+)',
    caseSensitive: false,
  );

  /// Replaces API keys, provider share codes, bearer tokens, URL credentials, and home paths.
  static String redactSecrets(String raw) {
    var out = raw;
    for (final p in _secretPatterns) {
      out = out.replaceAllMapped(p, (m) {
        if (m.groupCount >= 1 && m.group(1) != null) {
          final prefix = m.group(1)!;
          return prefix.endsWith('://')
              ? '$prefix[REDACTED]@'
              : '$prefix[REDACTED]';
        }
        return '[REDACTED]';
      });
    }
    return out.replaceAll(_homePathPattern, '~');
  }

  static File _reportFile(String dataDir) =>
      File('$dataDir${Platform.pathSeparator}$_kFileName');

  /// Path of the persisted crash report file inside [dataDir].
  static String reportPathFor(String dataDir) => _reportFile(dataDir).path;

  static List<int> _encodeBoundedUtf8(String text, int maxBytes) {
    final raw = utf8.encode(text);
    if (raw.length <= maxBytes) return raw;
    final suffix = utf8.encode(_kTruncatedSuffix);
    var end = maxBytes - suffix.length;
    if (end <= 0) return suffix.sublist(0, maxBytes);
    // Back up past UTF-8 continuation bytes so truncation never splits a multi-byte rune.
    while (end > 0 && (raw[end] & 0xC0) == 0x80) {
      end--;
    }
    return <int>[...raw.sublist(0, end), ...suffix];
  }

  /// Persists a redacted crash report bounded to [maxReportBytes] UTF-8 bytes atomically
  /// via sibling temp file + rename with private owner-only permissions (`0600` on POSIX,
  /// protected owner-only DACL on Windows; refuses symlinks).
  static void recordSync(String dataDir, Object error, StackTrace? stack) {
    if (dataDir.trim().isEmpty) return;
    final raw = StringBuffer()
      ..writeln('Bistre local crash report')
      ..writeln(error.toString());
    if (stack != null) {
      raw.writeln(stack.toString());
    }
    final bytes = _encodeBoundedUtf8(
      redactSecrets(raw.toString()),
      maxReportBytes,
    );
    File? tmp;
    try {
      final file = _reportFile(dataDir);
      if (FileSystemEntity.isLinkSync(dataDir) ||
          FileSystemEntity.isLinkSync(file.path)) {
        return;
      }
      file.parent.createSync(recursive: true);
      restrictPathOwnerOnlySync(file.parent.path, isDir: true);
      final seq = ++_tmpSeq;
      final candidate = File(
        '${file.parent.path}${Platform.pathSeparator}.$_kFileName.$pid.$seq.tmp',
      );
      if (FileSystemEntity.isLinkSync(candidate.path)) {
        return;
      }
      tmp = candidate;
      tmp.writeAsBytesSync(bytes, flush: true);
      restrictPathOwnerOnlySync(tmp.path, isDir: false);
      tmp.renameSync(file.path);
      tmp = null;
      restrictPathOwnerOnlySync(file.path, isDir: false);
    } on FileSystemException {
      // Never throw recursively from an uncaught error handler.
    } finally {
      if (tmp != null && tmp.existsSync()) {
        try {
          tmp.deleteSync();
        } on FileSystemException {
          // Best-effort temp cleanup inside uncaught error handler.
        }
      }
    }
  }

  /// Reads any pending crash report without deleting it so callers can defer cleanup
  /// until after the UI has presented it via [acknowledgeCrashReport].
  static String? peekCrashReport(String dataDir) {
    if (dataDir.trim().isEmpty) return null;
    try {
      final file = _reportFile(dataDir);
      if (FileSystemEntity.isLinkSync(dataDir) ||
          FileSystemEntity.isLinkSync(file.path) ||
          !file.existsSync()) {
        return null;
      }
      final raf = file.openSync();
      final List<int> bytes;
      try {
        bytes = raf.readSync(maxReportBytes);
      } finally {
        raf.closeSync();
      }
      final text = utf8.decode(bytes, allowMalformed: true).trim();
      return text.isEmpty ? null : text;
    } on FileSystemException {
      return null;
    }
  }

  /// Deletes the persisted crash report after the UI has presented or dismissed it.
  static bool acknowledgeCrashReport(String dataDir) {
    if (dataDir.trim().isEmpty) return true;
    try {
      final file = _reportFile(dataDir);
      if (FileSystemEntity.isLinkSync(dataDir) ||
          FileSystemEntity.isLinkSync(file.path)) {
        return false;
      }
      if (file.existsSync()) {
        file.deleteSync();
      }
      return true;
    } on FileSystemException {
      return false;
    }
  }

  /// Reads any crash report left by the previous session and clears it once successfully
  /// read. Prefer [peekCrashReport] + [acknowledgeCrashReport] when clearing must wait
  /// until UI display completes.
  static String? readAndClearPending(String dataDir) {
    final report = peekCrashReport(dataDir);
    if (report == null) return null;
    acknowledgeCrashReport(dataDir);
    return report;
  }
}
