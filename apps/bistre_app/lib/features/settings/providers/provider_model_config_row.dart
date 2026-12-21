import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'provider_share_import.dart';

/// Default model input + fetch + filterable model list row for a provider.
class ProviderModelConfigRow extends StatelessWidget {
  const ProviderModelConfigRow({
    required this.providerId,
    required this.loadingModels,
    required this.loadedModels,
    required this.filteredModels,
    required this.modelCtrl,
    required this.modelFocus,
    required this.modelFilterCtrl,
    required this.modelFilterFocus,
    required this.onLoadModels,
    required this.onChanged,
    required this.onSubmitted,
    required this.onFilterChanged,
    required this.onSelectModel,
    required this.onConfigureModel,
    required this.onHideModel,
    super.key,
  });

  final String providerId;
  final bool loadingModels;
  final List<EngineProviderModel> loadedModels;
  final List<EngineProviderModel> filteredModels;
  final TextEditingController modelCtrl;
  final FocusNode modelFocus;
  final TextEditingController modelFilterCtrl;
  final FocusNode modelFilterFocus;
  final VoidCallback onLoadModels;
  final VoidCallback onChanged;
  final VoidCallback onSubmitted;
  final ValueChanged<String> onFilterChanged;
  final ValueChanged<String> onSelectModel;
  final ValueChanged<String> onConfigureModel;
  final ValueChanged<String> onHideModel;

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    return BistreSettingRow(
      anchorKey: 'providers.model',
      label: l10n.t(L10nKey.providerFieldModel),
      trailing: EngravedButton(
        label: loadingModels
            ? l10n.t(L10nKey.providerActionLoadingModels)
            : l10n.t(L10nKey.providerActionLoadModels),
        compact: true,
        onPressed: loadingModels ? null : onLoadModels,
      ),
      bottom: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: QuillInput(
                  controller: modelCtrl,
                  focusNode: modelFocus,
                  placeholder: l10n.t(L10nKey.providerFieldModelPlaceholder),
                  semanticsLabel: l10n.t(L10nKey.providerFieldModel),
                  maxLines: 1,
                  submitOnEnter: false,
                  onChanged: (_) => onChanged(),
                  onSubmitted: onSubmitted,
                ),
              ),
              const SizedBox(width: 6),
              ValueListenableBuilder<TextEditingValue>(
                valueListenable: modelCtrl,
                builder: (context, value, _) {
                  final activeModel = value.text.trim();
                  return BistreIconButton(
                    icon: BistreUiIcon.settings,
                    semanticsLabel: l10n.t(L10nKey.providerModelSettings),
                    onPressed: activeModel.isEmpty
                        ? null
                        : () => onConfigureModel(activeModel),
                  );
                },
              ),
            ],
          ),
          if (loadedModels.isNotEmpty)
            ProviderModelsList(
              providerId: providerId,
              selectedModelId: modelCtrl.text.trim(),
              models: filteredModels,
              filterCtrl: modelFilterCtrl,
              filterFocus: modelFilterFocus,
              onFilterChanged: onFilterChanged,
              onSelectModel: onSelectModel,
              onConfigureModel: onConfigureModel,
              onHideModel: onHideModel,
            ),
        ],
      ),
    );
  }
}

/// Compact "Reset" trailing button for the provider Base URL input row.
Widget buildProviderBaseUrlResetButton(
  BistreLocalizationController l10n,
  VoidCallback onReset,
) => EngravedButton(
  label: l10n.t(L10nKey.settingsAppearanceFontReset),
  compact: true,
  onPressed: onReset,
);
