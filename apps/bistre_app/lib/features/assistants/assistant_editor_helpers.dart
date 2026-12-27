/// Pure parsing, token-estimation, and timestamp helpers for the
/// Assistant & Persona Editor.
library;

import '../../l10n/bistre_localizations.dart';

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

/// Formats an epoch-millisecond timestamp using [BistreLocalizationController].
String formatAssistantCreatedTimestamp(
  int createdAtMs, {
  required BistreLocalizationController l10n,
  bool? use24Hour,
}) => l10n.formatIsoDateTime(
  DateTime.fromMillisecondsSinceEpoch(createdAtMs).toLocal(),
  use24Hour: use24Hour,
);
