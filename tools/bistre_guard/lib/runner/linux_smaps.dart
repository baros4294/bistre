import 'dart:io';

/// Parsed Linux `/proc/<pid>/smaps_rollup` private, shared, PSS, and anonymous totals (bytes).
class LinuxSmapsRollup {
  const LinuxSmapsRollup({
    required this.rssBytes,
    required this.pssBytes,
    required this.privateCleanBytes,
    required this.privateDirtyBytes,
    required this.sharedCleanBytes,
    required this.sharedDirtyBytes,
    required this.anonymousBytes,
  });

  final int rssBytes;
  final int pssBytes;
  final int privateCleanBytes;
  final int privateDirtyBytes;
  final int sharedCleanBytes;
  final int sharedDirtyBytes;
  final int anonymousBytes;

  int get privateTotalBytes => privateCleanBytes + privateDirtyBytes;
  int get sharedTotalBytes => sharedCleanBytes + sharedDirtyBytes;
}

int _smapsKb(String text, String key) =>
    int.tryParse(
      RegExp(
            '^$key:\\s*(\\d+)\\s*kB',
            multiLine: true,
          ).firstMatch(text)?.group(1) ??
          '',
    ) ??
    0;

/// Parses Linux `/proc/<pid>/smaps_rollup` into exact private vs shared and PSS byte totals.
LinuxSmapsRollup? parseLinuxSmapsRollup(String text) {
  final rssKb = _smapsKb(text, 'Rss');
  if (rssKb <= 0) return null;
  return LinuxSmapsRollup(
    rssBytes: rssKb * 1024,
    pssBytes: _smapsKb(text, 'Pss') * 1024,
    privateCleanBytes: _smapsKb(text, 'Private_Clean') * 1024,
    privateDirtyBytes: _smapsKb(text, 'Private_Dirty') * 1024,
    sharedCleanBytes: _smapsKb(text, 'Shared_Clean') * 1024,
    sharedDirtyBytes: _smapsKb(text, 'Shared_Dirty') * 1024,
    anonymousBytes: _smapsKb(text, 'Anonymous') * 1024,
  );
}

final RegExp _driverMappingPattern = RegExp(
  r'(libLLVM|libgallium|swrast|llvmpipe|libGL|libEGL|libvulkan|mesa)',
  caseSensitive: false,
);

/// Prints the ten largest resident mappings of [pid] (`/proc/<pid>/smaps`), driver/Mesa RSS,
/// `/proc/<pid>/smaps_rollup` private/shared/PSS breakdown, status summary, and thread counts.
void printRssByMapping(int pid) {
  final List<String> lines;
  try {
    lines = File('/proc/$pid/smaps').readAsLinesSync();
  } on FileSystemException catch (e) {
    stderr.writeln('note: smaps unavailable for $pid: ${e.message}');
    return;
  }
  final header = RegExp(r'^[0-9a-f]+-[0-9a-f]+ \S+ \S+ \S+ \S+\s*(.*)$');
  final kb = <String, int>{};
  var current = '[anon]';
  for (final line in lines) {
    final h = header.firstMatch(line);
    if (h != null) {
      final name = h.group(1)!.trim();
      current = name.isEmpty ? '[anon]' : name;
      continue;
    }
    if (line.startsWith('Rss:')) {
      final v = int.tryParse(line.split(RegExp(r'\s+'))[1]);
      if (v != null) kb[current] = (kb[current] ?? 0) + v;
    }
  }
  final top = kb.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
  final driverKb = kb.entries
      .where((e) => _driverMappingPattern.hasMatch(e.key))
      .fold<int>(0, (sum, e) => sum + e.value);
  stdout.writeln('RSS by mapping (top 10 of ${kb.length}):');
  for (final e in top.take(10)) {
    stdout.writeln(
      '  ${(e.value / 1024).toStringAsFixed(1).padLeft(7)} MB  ${e.key}',
    );
  }
  if (driverKb > 0) {
    stdout.writeln(
      'driver/mesa mapped RSS: ${(driverKb / 1024).toStringAsFixed(1)} MB',
    );
  }
  _printSmapsRollup(pid);
  _printProcThreads(pid);
}

void _printSmapsRollup(int pid) {
  try {
    final rollup = parseLinuxSmapsRollup(
      File('/proc/$pid/smaps_rollup').readAsStringSync(),
    );
    if (rollup == null) return;
    String mb(int b) => (b / (1024 * 1024)).toStringAsFixed(1);
    stdout.writeln(
      'smaps_rollup: rss=${mb(rollup.rssBytes)}MB pss=${mb(rollup.pssBytes)}MB '
      'private=${mb(rollup.privateTotalBytes)}MB '
      '(dirty=${mb(rollup.privateDirtyBytes)}MB clean=${mb(rollup.privateCleanBytes)}MB) '
      'shared=${mb(rollup.sharedTotalBytes)}MB anon=${mb(rollup.anonymousBytes)}MB',
    );
  } on FileSystemException catch (e) {
    stderr.writeln('note: smaps_rollup unavailable for $pid: ${e.message}');
  }
}

void _printProcThreads(int pid) {
  final byName = <String, int>{};
  try {
    for (final t in Directory('/proc/$pid/task').listSync()) {
      final comm = File('${t.path}/comm').readAsStringSync().trim();
      final key = comm.replaceAll(RegExp(r'[0-9]+$'), '#');
      byName[key] = (byName[key] ?? 0) + 1;
    }
    final status = File('/proc/$pid/status')
        .readAsLinesSync()
        .where(
          (l) =>
              RegExp(r'^(VmRSS|RssAnon|RssFile|RssShmem|Threads):').hasMatch(l),
        )
        .map((l) => l.replaceAll(RegExp(r'\s+'), ' '));
    stdout.writeln('status: ${status.join('; ')}');
  } on FileSystemException catch (e) {
    stderr.writeln('note: task list unavailable for $pid: ${e.message}');
  }
  final threads = byName.entries.toList()
    ..sort((a, b) => b.value.compareTo(a.value));
  stdout.writeln(
    'threads: ${threads.map((e) => '${e.key}x${e.value}').join(', ')}',
  );
}
