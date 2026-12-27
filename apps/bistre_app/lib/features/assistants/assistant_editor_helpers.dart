/// Pure parsing, token-estimation, and system-aware timestamp helpers for the
/// Assistant & Persona Editor.
library;

/// Formats integer milli-units (`700 -> '0.7'`, `1000 -> '1'`, `null -> ''`).
String formatAssistantMilli(int? milli) {
  if (milli == null) return '';
  return (milli / 1000.0)
      .toStringAsFixed(2)
      .replaceFirst(RegExp(r'\.?0+$'), '');
}

/// Parses a bounded decimal input (`0..max`) into milli-units.
(bool valid, int? value) parseAssistantDecimalMilli(String raw, double max) {
  final t = raw.trim();
  if (t.isEmpty) return (true, null);
  final v = double.tryParse(t);
  if (v == null || !v.isFinite || v < 0 || v > max) return (false, null);
  return (true, (v * 1000).round());
}

/// Parses an optional positive integer input (`> 0`).
(bool valid, int? value) parseAssistantPositiveInt(String raw) {
  final t = raw.trim();
  if (t.isEmpty) return (true, null);
  final v = int.tryParse(t);
  return (v == null || v <= 0) ? (false, null) : (true, v);
}

/// Deterministic fast token estimate (`ceil(chars / 4)`) for live colophon UI.
int estimateAssistantPromptTokens(String text) {
  final trimmed = text.trim();
  if (trimmed.isEmpty) return 0;
  return (trimmed.length + 3) ~/ 4;
}

/// Formats an epoch-millisecond timestamp using system 24-hour preference.
String formatAssistantCreatedTimestamp(
  int createdAtMs, {
  required bool use24Hour,
}) {
  final dt = DateTime.fromMillisecondsSinceEpoch(createdAtMs).toLocal();
  final y = dt.year.toString().padLeft(4, '0');
  final mo = dt.month.toString().padLeft(2, '0');
  final d = dt.day.toString().padLeft(2, '0');
  final min = dt.minute.toString().padLeft(2, '0');
  if (use24Hour) {
    final h = dt.hour.toString().padLeft(2, '0');
    return '$y-$mo-$d $h:$min';
  }
  final period = dt.hour >= 12 ? 'PM' : 'AM';
  final h12 = dt.hour % 12 == 0 ? 12 : dt.hour % 12;
  return '$y-$mo-$d $h12:$min $period';
}
