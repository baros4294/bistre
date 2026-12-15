import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../controls/bistre_dropdown.dart';

/// Formats integer micro-dollars (`MoneyMicros`) as a compact USD label.
String formatMoneyMicros(int micros) {
  final dollars = micros / 1000000.0;
  if (micros == 0) return r'$0.00';
  if (dollars.abs() < 0.01) return '\$${dollars.toStringAsFixed(4)}';
  return '\$${dollars.toStringAsFixed(2)}';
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
  BistreDropdownOption<String>(
    value: 'off',
    label: l10n.t(L10nKey.settingsTrustOffLabel),
  ),
  BistreDropdownOption<String>(
    value: 'strict',
    label: l10n.t(L10nKey.settingsTrustParchment),
  ),
  BistreDropdownOption<String>(
    value: 'guided_craft',
    label: l10n.t(L10nKey.settingsTrustGuided),
  ),
  BistreDropdownOption<String>(
    value: 'unchained_sandbox',
    label: l10n.t(L10nKey.settingsTrustUnchained),
  ),
];
