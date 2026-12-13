import 'dart:io';

/// Local-only, zero-telemetry crash recorder that scrubs secrets before persisting the latest
/// uncaught error to `<dataDir>/last_crash_report.txt` (capped at 16 KiB).
class CrashRecorder {
  CrashRecorder._();

  static const int maxReportBytes = 16 * 1024;
  static const String _kFileName = 'last_crash_report.txt';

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

  /// Replaces API keys, bearer tokens, URL credentials, and home paths with redacted tokens.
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

  /// Persists a redacted crash report bounded to [maxReportBytes].
  static void recordSync(String dataDir, Object error, StackTrace? stack) {
    if (dataDir.trim().isEmpty) return;
    final raw = StringBuffer()
      ..writeln('Bistre local crash report')
      ..writeln(error.toString());
    if (stack != null) {
      raw.writeln(stack.toString());
    }
    var clean = redactSecrets(raw.toString());
    if (clean.length > maxReportBytes) {
      clean = '${clean.substring(0, maxReportBytes)}\n...[truncated]';
    }
    try {
      final file = _reportFile(dataDir);
      file.parent.createSync(recursive: true);
      file.writeAsStringSync(clean, flush: true);
    } on FileSystemException {
      // Never throw recursively from an uncaught error handler.
    }
  }

  /// Reads any crash report left by the previous session and clears it once consumed.
  static String? readAndClearPending(String dataDir) {
    if (dataDir.trim().isEmpty) return null;
    try {
      final file = _reportFile(dataDir);
      if (!file.existsSync()) return null;
      final text = file.readAsStringSync().trim();
      file.deleteSync();
      return text.isEmpty ? null : text;
    } on FileSystemException {
      return null;
    }
  }
}
