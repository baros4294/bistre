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
import '../shared/settings_rows.dart';
import 'model_picker_field.dart';

/// Generous desktop inline column width for Default Models provider, model, and
/// history limit pickers so long model IDs remain legible without truncation.
const double kDefaultModelsControlWidth = 340.0;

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
      leading: LabIcon(
        iconSlug: p.iconSlug,
        customIconPath: p.customIconPath,
        dialect: p.dialect,
        providerName: p.name,
        size: 14,
      ),
      searchTerms: <String>[p.dialect, p.defaultModel],
    ),
];

/// Builds cleanly aligned Provider and Model rows for one Default Models slot
/// (title, translation, read aloud, or speech-to-text).
List<Widget> buildDefaultModelSlotRows(
  BistreLocalizationController l10n, {
  required FolioController controller,
  required String selectedProviderId,
  required TextEditingController modelCtrl,
  required FocusNode modelFocus,
  required ValueChanged<String> onSelectProvider,
  required VoidCallback onSaveModel,
  Key? dropdownKey,
  String? noneLabel,
  VoidCallback? onSelectNone,
}) {
  final options = providerDropdownOptions(
    controller.providers,
    noneLabel: noneLabel,
  );
  final effectiveSelected = options.any((o) => o.value == selectedProviderId)
      ? selectedProviderId
      : (options.isNotEmpty ? options.first.value : '');
  final showModel = noneLabel == null || selectedProviderId.isNotEmpty;
  final providerLabel = l10n.t(L10nKey.settingsAssistantsDefaultProvider);
  final modelLabel = l10n.t(L10nKey.settingsAssistantsDefaultModel);
  return <Widget>[
    options.isEmpty
        ? BistreSettingRow(label: providerLabel, clampedTrailing: true)
        : settingsDropdownRow<String>(
            label: providerLabel,
            dropdownKey: dropdownKey,
            selected: effectiveSelected,
            searchable: true,
            formField: true,
            controlWidth: kDefaultModelsControlWidth,
            minMenuWidth: kDefaultModelsControlWidth,
            reduceMotionOverride: controller.reduceMotionOverride,
            options: options,
            onSelected: (id) {
              if (id.isEmpty) {
                onSelectNone?.call();
              } else {
                unawaited(
                  controller.modelCatalogController.ensureCachedModelsLoaded(
                    id,
                  ),
                );
                onSelectProvider(id);
              }
            },
          ),
    if (showModel)
      BistreSettingRow(
        label: modelLabel,
        clampedTrailing: true,
        maxTrailingWidth: kDefaultModelsControlWidth,
        trailing: ModelPickerField(
          controller: controller,
          providerId: selectedProviderId,
          textController: modelCtrl,
          focusNode: modelFocus,
          formField: true,
          placeholder: modelLabel,
          semanticsLabel: modelLabel,
          onSelectedModel: (_) => onSaveModel(),
        ),
      ),
  ];
}

/// Hairline-separated Provider + Model selector column for inline disclosures.
Widget buildDefaultModelSlotRow(
  BistreLocalizationController l10n, {
  required FolioController controller,
  required String selectedProviderId,
  required TextEditingController modelCtrl,
  required FocusNode modelFocus,
  required ValueChanged<String> onSelectProvider,
  required VoidCallback onSaveModel,
  Key? dropdownKey,
  String? noneLabel,
  VoidCallback? onSelectNone,
}) {
  final rows = buildDefaultModelSlotRows(
    l10n,
    controller: controller,
    selectedProviderId: selectedProviderId,
    modelCtrl: modelCtrl,
    modelFocus: modelFocus,
    onSelectProvider: onSelectProvider,
    onSaveModel: onSaveModel,
    dropdownKey: dropdownKey,
    noneLabel: noneLabel,
    onSelectNone: onSelectNone,
  );
  return bistreColumn([
    for (var i = 0; i < rows.length; i++) ...[
      if (i > 0) const FolioDivider(),
      rows[i],
    ],
  ]);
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
    return bistreColumn([
      for (final (i, (level, labelKey)) in kThinkingSliderStops.indexed) ...[
        if (i > 0) const FolioDivider(),
        BistreSpacing.xy(0, 8).pad(
          LabelControlLayout(
            key: ValueKey('thinking_level_row_$level'),
            label: bistreColumn(
              [
                InkText.compact(
                  l10n.t(labelKey),
                  color: controller.disabledThinkingLevels.contains(level)
                      ? theme.inkMuted
                      : theme.inkPrimary,
                ),
                InkText.caption(l10n.t(_descriptionKey(level))),
              ],
              spacing: 2,
              start: true,
            ),
            control: BistreSwitch(
              value: !controller.disabledThinkingLevels.contains(level),
              semanticsLabel: l10n.t(labelKey),
              reduceMotionOverride: controller.reduceMotionOverride,
              onChanged: (_) => unawaited(
                controller.settingsController.toggleDisabledThinkingLevel(
                  level,
                ),
              ),
            ),
          ),
        ),
      ],
    ]);
  }
}

/// How many of the latest messages a request sends (core cuts before a message you wrote).
class HistoryLimitRow extends StatelessWidget {
  const HistoryLimitRow({super.key, required this.controller});

  final FolioController controller;

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    return settingsDropdownRow<int>(
      anchorKey: 'providers.history_limit',
      dropdownKey: const ValueKey<String>('history_limit_dropdown'),
      label: l10n.t(L10nKey.settingsHistoryLimit),
      description: l10n.t(L10nKey.settingsHistoryLimitHint),
      selected: controller.settingsController.historyMessageLimit,
      searchable: true,
      formField: true,
      controlWidth: kDefaultModelsControlWidth,
      minMenuWidth: kDefaultModelsControlWidth,
      onSelected: (v) =>
          unawaited(controller.settingsController.setHistoryMessageLimit(v)),
      options: [
        for (final limit in kHistoryLimits)
          BistreDropdownOption(
            value: limit,
            label: limit == 0
                ? l10n.t(L10nKey.settingsHistoryLimitAll)
                : l10n.t(L10nKey.settingsHistoryLimitCount, {'count': limit}),
          ),
      ],
    );
  }
}
