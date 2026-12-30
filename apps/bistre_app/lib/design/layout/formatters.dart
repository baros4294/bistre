import 'dart:ui' show TextDirection;

import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../controls/bistre_dropdown.dart';

final RegExp _trailingZerosPattern = RegExp(r'0+$');

/// Formats integer micro-USD (`1 USD = 1_000_000`) deterministically with zero floats.
/// - Default: `$0.00` (2 decimals, truncated toward zero); negative formats as `-$0.05`.
/// - `showSubCent: true`: 4 decimals when `0 < |micros| < 10_000`.
/// - `exact: true`: exact decimal representation with at least 2 and up to 6 decimals
///   (e.g. `75000 -> 0.075`, `1 -> 0.000001`), used for editable price inputs.
/// - `includeSymbol: false`: omits the leading `$` sign.
/// - `isolateLtr: true`: wraps in LRI (`\u2066...\u2069`) for safe embedding in RTL prose.
String formatMicrosUsd(
  int micros, {
  bool showSubCent = false,
  bool exact = false,
  bool includeSymbol = true,
  bool isolateLtr = false,
}) {
  final sign = micros < 0 ? '-' : '';
  final symbol = includeSymbol ? r'$' : '';
  final abs = micros == -0x8000000000000000 ? 0x7fffffffffffffff : micros.abs();
  final dollars = abs ~/ 1000000;
  final rem = abs % 1000000;
  final frac = exact
      ? rem
            .toString()
            .padLeft(6, '0')
            .replaceFirst(_trailingZerosPattern, '')
            .padRight(2, '0')
      : (showSubCent && abs > 0 && abs < 10000)
      ? (abs ~/ 100).toString().padLeft(4, '0')
      : (rem ~/ 10000).toString().padLeft(2, '0');
  final formatted = '$sign$symbol$dollars.$frac';
  return isolateLtr ? bidiIsolateLtr(formatted) : formatted;
}

/// Formats micro-USD with sub-cent precision and RTL LTR-isolation derived from [l10n].
String formatLocalizedUsd(
  BistreLocalizationController l10n,
  int micros, {
  bool showSubCent = true,
}) => formatMicrosUsd(
  micros,
  showSubCent: showSubCent,
  isolateLtr: l10n.textDirection == TextDirection.rtl,
);

/// Whole percent, the same on the ring and in the breakdown panel (40 for 39.8). A share
/// that is not empty never reads 0, and one that is not full never reads 100.
String contextPercent(int tokens, int limit, {bool isolateLtr = false}) {
  final pct = tokens <= 0 || limit <= 0 ? 0 : (tokens * 100 / limit).round();
  final raw = tokens <= 0 || limit <= 0
      ? '0'
      : tokens >= limit
      ? '$pct'
      : pct < 1
      ? '<1'
      : '${pct > 99 ? 99 : pct}';
  return isolateLtr ? bidiIsolateLtr(raw) : raw;
}

/// Wraps inherently right-to-left [text] in a Unicode RTL Isolate (RLI ... PDI, UAX #9).
String bidiIsolateRtl(String text) => '\u2067$text\u2069';

/// Isolates a numeric percentage group (`<1%`, `40%`) in RTL so `<` never mirrors to `>` and `%` stays trailing.
String isolateRtlPercent(
  BistreLocalizationController l10n,
  String text,
  String pct,
) => l10n.textDirection == TextDirection.rtl
    ? text.replaceFirst('$pct%', bidiIsolateLtr('$pct%'))
    : text;

/// Formats a localized context percentage key with RTL-safe `<1%` isolation.
String formatContextPercent(
  BistreLocalizationController l10n,
  L10nKey key,
  int tokens,
  int limit,
) {
  final pct = contextPercent(tokens, limit);
  return isolateRtlPercent(l10n, l10n.t(key, {'percent': pct}), pct);
}

/// Formats [L10nKey.chatContextGaugeShort] (`used/limit (pct%)`), isolating `used`, `limit`,
/// and percentage runs in RTL so adjacent numbers and localized units never merge.
String? formatContextGaugeShort(
  BistreLocalizationController l10n, {
  required int used,
  required int? limit,
  String? usedLabel,
  String? limitLabel,
}) {
  final usedStr = usedLabel ?? l10n.compactCount(used);
  if (limit == null || limit <= 0) return used == 0 ? null : usedStr;
  final isRtl = l10n.textDirection == TextDirection.rtl;
  final limitStr = limitLabel ?? l10n.compactCount(limit);
  final pct = contextPercent(used, limit);
  final usedArg = isRtl ? '\u2066${bidiIsolateLtr(usedStr)} ' : usedStr;
  final limitArg = isRtl ? ' ${bidiIsolateLtr(limitStr)}\u2069' : limitStr;
  final raw = l10n.t(L10nKey.chatContextGaugeShort, {
    'used': usedArg,
    'limit': limitArg,
    'percent': pct,
  });
  return isolateRtlPercent(l10n, raw, pct);
}

/// Formats [L10nKey.chatBranchCompareDiffSummary], isolating `+{added} / -{removed}` in LRI
/// in RTL locales so signs and line counts never flip.
String formatBranchCompareDiffSummary(
  BistreLocalizationController l10n, {
  required int added,
  required int removed,
}) {
  final raw = l10n.t(L10nKey.chatBranchCompareDiffSummary, {
    'added': added,
    'removed': removed,
  });
  if (l10n.textDirection != TextDirection.rtl) return raw;
  final signedDiff = '+$added / -$removed';
  return raw.replaceFirst(signedDiff, bidiIsolateLtr(signedDiff));
}

/// Normalizes trust preset ids to canonical values, failing closed to `'strict'`.
String normalizeTrustPreset(String raw) => switch (raw) {
  'off' || 'guided_craft' || 'unchained_sandbox' => raw,
  _ => 'strict',
};

/// Canonical localized dropdown options for tool-access trust presets.
List<BistreDropdownOption<String>> trustPresetOptions(
  BistreLocalizationController l10n,
) => <BistreDropdownOption<String>>[
  for (final (value, key) in const [
    ('off', L10nKey.settingsTrustOffLabel),
    ('strict', L10nKey.settingsTrustParchment),
    ('guided_craft', L10nKey.settingsTrustGuided),
    ('unchained_sandbox', L10nKey.settingsTrustUnchained),
  ])
    BistreDropdownOption(value: value, label: l10n.t(key)),
];

String _twoDigits(int n) => n.toString().padLeft(2, '0');

/// Formats a Unix millisecond timestamp as local `YYYY-MM-DD HH:MM:SS` (`tabular-nums`).
String formatLocalIsoTimestamp(int unixMs) {
  if (unixMs <= 0) return '';
  final dt = DateTime.fromMillisecondsSinceEpoch(unixMs).toLocal();
  return '${dt.year}-${_twoDigits(dt.month)}-${_twoDigits(dt.day)} '
      '${_twoDigits(dt.hour)}:${_twoDigits(dt.minute)}:${_twoDigits(dt.second)}';
}

/// Formats a Unix millisecond timestamp as `HH:MM` (24-hour) or `h:MM AM/PM` (12-hour).
String formatCompactClockTime(
  BistreLocalizationController l10n,
  int unixMs, {
  bool use24Hour = true,
}) {
  if (unixMs <= 0) return '';
  final dt = DateTime.fromMillisecondsSinceEpoch(unixMs).toLocal();
  final mm = _twoDigits(dt.minute);
  final raw = use24Hour
      ? '${_twoDigits(dt.hour)}:$mm'
      : '${dt.hour % 12 == 0 ? 12 : dt.hour % 12}:$mm '
            '${l10n.t(dt.hour >= 12 ? L10nKey.appTimePm : L10nKey.appTimeAm)}';
  return l10n.textDirection == TextDirection.rtl ? bidiIsolateLtr(raw) : raw;
}

/// Formats a compact elapsed duration (`<1s`, `12s`, `3m 05s`, `1h 12m`).
String formatElapsedDuration(Duration duration) {
  final secs = duration.inSeconds;
  if (secs < 1) return '<1s';
  if (secs < 60) return '${secs}s';
  final mins = secs ~/ 60;
  final remS = secs % 60;
  if (mins < 60)
    return remS == 0 ? '${mins}m' : '${mins}m ${_twoDigits(remS)}s';
  final hrs = mins ~/ 60;
  final remM = mins % 60;
  return remM == 0 ? '${hrs}h' : '${hrs}h ${_twoDigits(remM)}m';
}
