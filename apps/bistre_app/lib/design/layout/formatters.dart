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
  final String formatted;
  if (exact) {
    final frac = rem
        .toString()
        .padLeft(6, '0')
        .replaceFirst(_trailingZerosPattern, '')
        .padRight(2, '0');
    formatted = '$sign$symbol$dollars.$frac';
  } else if (showSubCent && abs > 0 && abs < 10000) {
    final frac4 = (abs ~/ 100).toString().padLeft(4, '0');
    formatted = '$sign$symbol$dollars.$frac4';
  } else {
    final cents = (rem ~/ 10000).toString().padLeft(2, '0');
    formatted = '$sign$symbol$dollars.$cents';
  }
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
  final String raw;
  if (tokens <= 0 || limit <= 0) {
    raw = '0';
  } else if (tokens >= limit) {
    raw = '${(tokens * 100 / limit).round()}';
  } else {
    final pct = (tokens * 100 / limit).round();
    raw = pct < 1 ? '<1' : '${pct > 99 ? 99 : pct}';
  }
  return isolateLtr ? bidiIsolateLtr(raw) : raw;
}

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

/// Normalizes legacy trust preset names (`parchment`, `parchment_safe`) to canonical ids.
String normalizeTrustPreset(String raw) => switch (raw) {
  'off' => 'off',
  'guided_craft' => 'guided_craft',
  'unchained_sandbox' => 'unchained_sandbox',
  'parchment' || 'parchment_safe' || 'strict' => 'strict',
  _ => 'strict',
};

/// Canonical localized dropdown options for tool-access trust presets.
List<BistreDropdownOption<String>> trustPresetOptions(
  BistreLocalizationController l10n,
) => <BistreDropdownOption<String>>[
  BistreDropdownOption(
    value: 'off',
    label: l10n.t(L10nKey.settingsTrustOffLabel),
  ),
  BistreDropdownOption(
    value: 'strict',
    label: l10n.t(L10nKey.settingsTrustParchment),
  ),
  BistreDropdownOption(
    value: 'guided_craft',
    label: l10n.t(L10nKey.settingsTrustGuided),
  ),
  BistreDropdownOption(
    value: 'unchained_sandbox',
    label: l10n.t(L10nKey.settingsTrustUnchained),
  ),
];
