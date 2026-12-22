import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/composer/thinking_control.dart';
import '../../shell/controller/folio_controller.dart';
import 'model_picker_field.dart';

/// Builds provider dropdown options with each provider's [LabIcon], optionally
/// prefixed by a [noneLabel] entry mapped to `''`.
List<BistreDropdownOption<String>> providerDropdownOptions(
  List<EngineProvider> providers, {
  String? noneLabel,
}) => [
  if (noneLabel != null) BistreDropdownOption(value: '', label: noneLabel),
  for (final p in providers)
    BistreDropdownOption(
      value: p.id,
      label: p.name,
      leading: LabIcon(iconSlug: p.iconSlug, size: 14),
    ),
];

/// Reusable provider + model selector row for one Default Models slot (title, summary,
/// translation, read aloud, or speech-to-text).
class DefaultModelSlotRow extends StatelessWidget {
  const DefaultModelSlotRow({
    super.key,
    required this.controller,
    required this.providers,
    required this.selectedProviderId,
    required this.modelCtrl,
    required this.modelFocus,
    required this.onSelectProvider,
    required this.onSaveModel,
    this.dropdownKey,
    this.noneLabel,
    this.onSelectNone,
  });

  final FolioController controller;
  final List<EngineProvider> providers;
  final String selectedProviderId;
  final TextEditingController modelCtrl;
  final FocusNode modelFocus;
  final ValueChanged<String> onSelectProvider;
  final VoidCallback onSaveModel;
  final Key? dropdownKey;

  /// Optional first entry that clears the pinned slot (e.g. system voice or automatic STT).
  final String? noneLabel;
  final VoidCallback? onSelectNone;

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    final options = providerDropdownOptions(providers, noneLabel: noneLabel);
    final effectiveSelected = options.any((o) => o.value == selectedProviderId)
        ? selectedProviderId
        : (options.isNotEmpty ? options.first.value : '');
    return BistreSettingRow(
      label: l10n.t(L10nKey.settingsAssistantsDefaultModel),
      trailing: options.isEmpty
          ? null
          : BistreDropdown(
              key: dropdownKey,
              semanticsLabel: l10n.t(L10nKey.settingsAssistantsDefaultProvider),
              selected: effectiveSelected,
              onSelected: (id) {
                if (id.isEmpty) {
                  onSelectNone?.call();
                } else {
                  unawaited(controller.ensureCachedModelsLoaded(id));
                  onSelectProvider(id);
                }
              },
              options: options,
            ),
      bottom: (noneLabel == null || selectedProviderId.isNotEmpty)
          ? ModelPickerField(
              controller: controller,
              providerId: selectedProviderId,
              textController: modelCtrl,
              focusNode: modelFocus,
              placeholder: l10n.t(L10nKey.settingsAssistantsDefaultModel),
              semanticsLabel: l10n.t(L10nKey.settingsAssistantsDefaultModel),
              onSelectedModel: (_) => onSaveModel(),
            )
          : null,
    );
  }
}

/// Vertical checklist of the 7 thinking slider levels with plain descriptions and switches (`3A P1-1`).
class ThinkingLevelsChecklist extends StatelessWidget {
  const ThinkingLevelsChecklist({super.key, required this.controller});

  final FolioController controller;

  static L10nKey _descriptionKey(String level) => switch (level) {
    'off' => L10nKey.settingsDefaultModelsThinkingDescOff,
    'minimal' => L10nKey.settingsDefaultModelsThinkingDescMinimal,
    'low' => L10nKey.settingsDefaultModelsThinkingDescLow,
    'medium' => L10nKey.settingsDefaultModelsThinkingDescMedium,
    'high' => L10nKey.settingsDefaultModelsThinkingDescHigh,
    'xhigh' => L10nKey.settingsDefaultModelsThinkingDescXhigh,
    _ => L10nKey.settingsDefaultModelsThinkingDescMax,
  };

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < kThinkingSliderStops.length; i++) ...[
          if (i > 0) const FolioDivider(),
          _buildRow(context, theme, l10n, kThinkingSliderStops[i]),
        ],
      ],
    );
  }

  Widget _buildRow(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    (String, L10nKey) stop,
  ) {
    final enabled = !controller.disabledThinkingLevels.contains(stop.$1);
    final label = l10n.t(stop.$2);
    return Padding(
      key: ValueKey('thinking_level_row_${stop.$1}'),
      padding: BistreSpacing.xy(0, 8),
      child: LabelControlLayout(
        label: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            InkText.compact(
              label,
              color: enabled ? theme.inkPrimary : theme.inkMuted,
            ),
            const SizedBox(height: 2),
            InkText.caption(l10n.t(_descriptionKey(stop.$1))),
          ],
        ),
        control: BistreSwitch(
          value: enabled,
          semanticsLabel: label,
          reduceMotionOverride: controller.reduceMotionOverride,
          onChanged: (_) =>
              unawaited(controller.toggleDisabledThinkingLevel(stop.$1)),
        ),
      ),
    );
  }
}
