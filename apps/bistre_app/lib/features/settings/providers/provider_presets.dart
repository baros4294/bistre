import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/layout/vertical_fuzzy_picker.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

/// Builds the searchable preset picker backed by core's canonical FFI catalog.
Widget buildProviderPresetPicker(
  BistreLocalizationController l10n,
  List<EngineProviderPreset> presets, {
  required String selectedDialect,
  required String selectedIconSlug,
  required ValueChanged<EngineProviderPreset> onSelected,
}) => VerticalFuzzyPicker<EngineProviderPreset>(
  items: presets,
  maxHeight: 180,
  searchFieldKey: const ValueKey<String>('provider_preset_search'),
  searchPlaceholder: l10n.t(L10nKey.settingsProvidersSearchPresets),
  labelOf: (tpl) => tpl.name,
  searchFieldsOf: (tpl) => <String>[tpl.name, tpl.dialect, tpl.iconSlug],
  leadingOf: (tpl, _) => LabIcon(iconSlug: tpl.iconSlug, size: 18),
  isSelected: (tpl) =>
      selectedIconSlug == tpl.iconSlug && selectedDialect == tpl.dialect,
  onSelected: onSelected,
);
