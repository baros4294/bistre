import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

/// Formats a [DateTime]'s timezone offset as `UTC` or `UTC+HH:MM` / `UTC-HH:MM`.
String formatLocalTimezoneLabel(DateTime dt) {
  final offset = dt.timeZoneOffset;
  if (offset == Duration.zero) return 'UTC';
  final sign = offset.isNegative ? '-' : '+';
  final totalMinutes = offset.inMinutes.abs();
  final hours = (totalMinutes ~/ 60).toString().padLeft(2, '0');
  final minutes = (totalMinutes % 60).toString().padLeft(2, '0');
  return 'UTC$sign$hours:$minutes';
}

/// A task's schedule in words, for the two forms core's `cron.rs` reads:
/// `every 30m` (s, m, h, d) and a 5-field cron (with optional `TZ=` / `CRON_TZ=` prefix).
/// When [timezone] (and optional [utcOffset]) is supplied for a bare 5-field UTC cron,
/// the daily time is displayed in that timezone rather than a hardcoded UTC suffix.
/// Defaults to 24-hour `HH:mm` when [use24Hour] is omitted.
String scheduleInWords(
  BistreLocalizationController l10n,
  String expr, {
  String? timezone,
  Duration? utcOffset,
  bool? use24Hour,
}) {
  final raw = expr.trim();
  final tzMatch = RegExp(
    r'^(?:CRON_)?TZ=([^\s]+)\s+(.+)$',
    caseSensitive: false,
  ).firstMatch(raw);
  final explicitZone = tzMatch?.group(1)?.trim();
  final body = tzMatch?.group(2)?.trim() ?? raw;
  final norm = body.toLowerCase();
  if (norm.startsWith('every ')) {
    final spec = norm.substring(6).trim();
    final count = spec.length < 2
        ? null
        : int.tryParse(spec.substring(0, spec.length - 1).trim());
    if (count == null || count <= 0) return raw;
    final key = switch (spec[spec.length - 1]) {
      's' => L10nKey.automationsEverySeconds,
      'm' => L10nKey.automationsEveryMinutes,
      'h' => L10nKey.automationsEveryHours,
      'd' => L10nKey.automationsEveryDays,
      _ => null,
    };
    return key == null ? raw : l10n.t(key, {'count': count});
  }
  final f = norm.split(RegExp(r'\s+'));
  if (f.length != 5 || f[2] != '*' || f[3] != '*' || f[4] != '*') return raw;
  final everyMinutes = RegExp(r'^\*/(\d+)$').firstMatch(f[0]);
  if (f[1] == '*' && (f[0] == '*' || everyMinutes != null)) {
    final n = f[0] == '*' ? 1 : int.tryParse(everyMinutes!.group(1)!);
    if (n == null || n <= 0) return raw;
    return l10n.t(L10nKey.automationsEveryMinutes, {'count': n});
  }
  final minute = int.tryParse(f[0]);
  final hour = int.tryParse(f[1]);
  if (minute == null || hour == null || minute > 59 || hour > 23) return raw;
  var displayMinutes = hour * 60 + minute;
  final effectiveZone = explicitZone ?? timezone?.trim();
  if (explicitZone == null && utcOffset != null && utcOffset != Duration.zero) {
    displayMinutes = (displayMinutes + utcOffset.inMinutes) % 1440;
    if (displayMinutes < 0) displayMinutes += 1440;
  }
  final displayDt = DateTime(
    2000,
    1,
    1,
    displayMinutes ~/ 60,
    displayMinutes % 60,
  );
  final time = l10n.formatClockTime(displayDt, use24Hour: use24Hour);
  if (effectiveZone != null && effectiveZone.isNotEmpty) {
    return l10n.t(L10nKey.automationsDailyAtTz, {
      'time': time,
      'zone': effectiveZone,
    });
  }
  return l10n.t(L10nKey.automationsDailyAt, {'time': time});
}

/// Formats a scheduled job's next-run epoch milliseconds as tabular ISO date +
/// system-aware clock time (`YYYY-MM-DD HH:mm` or `YYYY-MM-DD h:mm AM/PM`).
String? formatScheduleNextRun(
  BistreLocalizationController l10n,
  int nextRunMs, {
  bool? use24Hour,
}) {
  if (nextRunMs <= 0) return null;
  final dt = DateTime.fromMillisecondsSinceEpoch(nextRunMs);
  return l10n.formatIsoDateTime(dt, use24Hour: use24Hour);
}

/// Closed run status parsed once from wire values emitted by the cron scheduler.
enum ScheduleRunStatus {
  idle,
  started,
  completed,
  invalidSchedule,
  failed;

  static ScheduleRunStatus fromWire(String raw) =>
      switch (raw.trim().toLowerCase()) {
        '' || 'idle' => ScheduleRunStatus.idle,
        'triggered' || 'started' => ScheduleRunStatus.started,
        'completed' ||
        'succeeded' ||
        'success' ||
        'ok' => ScheduleRunStatus.completed,
        'invalid_schedule' => ScheduleRunStatus.invalidSchedule,
        _ => ScheduleRunStatus.failed,
      };

  bool get isFailure => switch (this) {
    ScheduleRunStatus.invalidSchedule || ScheduleRunStatus.failed => true,
    ScheduleRunStatus.idle ||
    ScheduleRunStatus.started ||
    ScheduleRunStatus.completed => false,
  };
}

/// Localized label for a parsed [ScheduleRunStatus], or null when idle.
String? scheduleRunStatusLabel(
  BistreLocalizationController l10n,
  ScheduleRunStatus status,
) => switch (status) {
  ScheduleRunStatus.idle => null,
  ScheduleRunStatus.started => l10n.t(L10nKey.automationsLastStarted),
  ScheduleRunStatus.completed => l10n.t(L10nKey.automationsLastCompleted),
  ScheduleRunStatus.invalidSchedule => l10n.t(
    L10nKey.automationsInvalidSchedule,
  ),
  ScheduleRunStatus.failed => l10n.t(L10nKey.automationsLastFailed),
};

/// The last run's outcome in words; nothing before the first run.
String? scheduleStatusInWords(
  BistreLocalizationController l10n,
  String status,
) => scheduleRunStatusLabel(l10n, ScheduleRunStatus.fromWire(status));
