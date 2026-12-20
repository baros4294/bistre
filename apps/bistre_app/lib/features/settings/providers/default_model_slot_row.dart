import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'model_picker_field.dart';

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
    final options = <BistreDropdownOption<String>>[
      if (noneLabel case final none?)
        BistreDropdownOption<String>(value: '', label: none),
      for (final p in providers)
        BistreDropdownOption<String>(
          value: p.id,
          label: p.name,
          leading: LabIcon(iconSlug: p.iconSlug, size: 14),
        ),
    ];
    final effectiveSelected = options.any((o) => o.value == selectedProviderId)
        ? selectedProviderId
        : (options.isNotEmpty ? options.first.value : '');
    return BistreSettingRow(
      label: l10n.t(L10nKey.settingsAssistantsDefaultModel),
      trailing: options.isEmpty
          ? null
          : BistreDropdown<String>(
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
              onSelectedModel: (_) => onSaveModel(),
            )
          : null,
    );
  }
}
