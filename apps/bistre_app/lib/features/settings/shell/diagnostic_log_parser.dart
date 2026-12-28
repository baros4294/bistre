import 'package:flutter/foundation.dart';

import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

/// Severity classification for a parsed diagnostic log line.
enum DiagnosticLogSeverity { error, warn, info }

/// Filter modes for the diagnostic log inspector dropdown.
enum DiagnosticLogFilter { all, error, warn, info, core, ui }

/// A single structured row in the diagnostic log ledger.
@immutable
class DiagnosticLogEntry {
  const DiagnosticLogEntry({
    required this.timestamp,
    required this.subsystem,
    required this.severity,
    required this.message,
    required this.rawLine,
  });

  final String timestamp;
  final String subsystem;
  final DiagnosticLogSeverity severity;
  final String message;
  final String rawLine;
}

/// Parsed diagnostic report containing header metadata and structured log entries.
@immutable
class ParsedDiagnosticReport {
  const ParsedDiagnosticReport({required this.metadata, required this.entries});

  final Map<String, String> metadata;
  final List<DiagnosticLogEntry> entries;
}

final RegExp _kTimePattern = RegExp(
  r'^(?:\d{4}-\d{2}-\d{2}[T\s])?(\d{1,2}):(\d{2})(?::\d{2}(?:\.\d+)?)?(?:Z|[+-]\d{2}:?\d{2})?\s*',
);

final RegExp _kBracketTag = RegExp(r'^\[([^\]]+)\]\s*');

/// Parses [raw] output from `buildDebugLogReport()` into structured runtime
/// metadata and typed [DiagnosticLogEntry] rows with clock timestamps honoring
/// [BistreLocalizationController.use24HourClock].
ParsedDiagnosticReport parseDiagnosticLogReport(
  String raw,
  BistreLocalizationController l10n,
) {
  final metadata = <String, String>{};
  final entries = <DiagnosticLogEntry>[];
  var section = '';
  for (final rawLine in raw.split('\n')) {
    final line = rawLine.trim();
    if (line.isEmpty) continue;
    if (line == '--- core ---') {
      section = 'core';
      continue;
    }
    if (line == '--- ui ---') {
      section = 'ui';
      continue;
    }
    if (section.isEmpty) {
      if (line.startsWith('Bistre app log')) continue;
      if (_tryParseMetadataLine(line, metadata)) continue;
    }
    entries.add(_parseEntryLine(line, section, l10n));
  }
  return ParsedDiagnosticReport(metadata: metadata, entries: entries);
}

bool _tryParseMetadataLine(String line, Map<String, String> out) {
  final tokens = line.split(RegExp(r'\s+'));
  var found = 0;
  for (final token in tokens) {
    final eq = token.indexOf('=');
    if (eq <= 0 || eq >= token.length - 1) return false;
    found++;
  }
  if (found == 0) return false;
  for (final token in tokens) {
    final eq = token.indexOf('=');
    out[token.substring(0, eq)] = token.substring(eq + 1);
  }
  return true;
}

DiagnosticLogEntry _parseEntryLine(
  String line,
  String section,
  BistreLocalizationController l10n,
) {
  var rest = line;
  var timestamp = '';
  final timeMatch = _kTimePattern.firstMatch(rest);
  if (timeMatch != null) {
    final h = int.tryParse(timeMatch.group(1) ?? '');
    final m = int.tryParse(timeMatch.group(2) ?? '');
    if (h != null && m != null && h >= 0 && h <= 23 && m >= 0 && m <= 59) {
      timestamp = l10n.formatClockTime(DateTime(2000, 1, 1, h, m));
      rest = rest.substring(timeMatch.end).trimLeft();
    }
  }

  var subsystem = section.isEmpty ? 'sys' : section;
  DiagnosticLogSeverity? explicitSeverity;
  for (var i = 0; i < 3; i++) {
    final tagMatch = _kBracketTag.firstMatch(rest);
    if (tagMatch == null) break;
    final tag = tagMatch.group(1)!.trim().toLowerCase();
    if (tag == 'ui' || tag == 'core') {
      subsystem = tag;
      rest = rest.substring(tagMatch.end).trimLeft();
    } else if (_severityFromTag(tag) case final sev?) {
      explicitSeverity = sev;
      rest = rest.substring(tagMatch.end).trimLeft();
    } else {
      break;
    }
  }

  final severity = explicitSeverity ?? _inferSeverity(rest);
  return DiagnosticLogEntry(
    timestamp: timestamp,
    subsystem: subsystem,
    severity: severity,
    message: rest.isEmpty ? line : rest,
    rawLine: line,
  );
}

DiagnosticLogSeverity? _severityFromTag(String tag) {
  if (tag == 'error' || tag == 'err' || tag == 'fatal') {
    return DiagnosticLogSeverity.error;
  }
  if (tag == 'warn' || tag == 'warning') return DiagnosticLogSeverity.warn;
  if (tag == 'info' || tag == 'debug' || tag == 'trace') {
    return DiagnosticLogSeverity.info;
  }
  return null;
}

DiagnosticLogSeverity _inferSeverity(String text) {
  final lower = text.toLowerCase();
  if (lower.contains('error') ||
      lower.contains('failed') ||
      lower.contains('exception') ||
      lower.contains('unavailable')) {
    return DiagnosticLogSeverity.error;
  }
  if (lower.contains('warn') || lower.contains('timeout')) {
    return DiagnosticLogSeverity.warn;
  }
  return DiagnosticLogSeverity.info;
}

/// Returns whether [entry] satisfies [filter].
bool matchesDiagnosticFilter(
  DiagnosticLogEntry entry,
  DiagnosticLogFilter filter,
) => switch (filter) {
  DiagnosticLogFilter.all => true,
  DiagnosticLogFilter.error => entry.severity == DiagnosticLogSeverity.error,
  DiagnosticLogFilter.warn => entry.severity == DiagnosticLogSeverity.warn,
  DiagnosticLogFilter.info => entry.severity == DiagnosticLogSeverity.info,
  DiagnosticLogFilter.core => entry.subsystem == 'core',
  DiagnosticLogFilter.ui => entry.subsystem == 'ui',
};

/// Returns the localized label for [filter].
String diagnosticFilterLabel(
  BistreLocalizationController l10n,
  DiagnosticLogFilter filter,
) => switch (filter) {
  DiagnosticLogFilter.all => l10n.t(L10nKey.settingsDiagFilterAll),
  DiagnosticLogFilter.error => l10n.t(L10nKey.settingsDiagFilterError),
  DiagnosticLogFilter.warn => l10n.t(L10nKey.settingsDiagFilterWarn),
  DiagnosticLogFilter.info => l10n.t(L10nKey.settingsDiagFilterInfo),
  DiagnosticLogFilter.core => l10n.t(L10nKey.settingsDiagFilterCore),
  DiagnosticLogFilter.ui => l10n.t(L10nKey.settingsDiagFilterUi),
};

/// Counts entries per [DiagnosticLogFilter] for tabular dropdown badges.
Map<DiagnosticLogFilter, int> diagnosticFilterCounts(
  List<DiagnosticLogEntry> entries,
) => <DiagnosticLogFilter, int>{
  for (final filter in DiagnosticLogFilter.values)
    filter: entries.where((e) => matchesDiagnosticFilter(e, filter)).length,
};
