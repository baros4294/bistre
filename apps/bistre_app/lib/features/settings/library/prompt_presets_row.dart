import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_two_press_confirm.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';

/// Saved system prompts under an instructions field: Save as preset keeps the field's text
/// (named by its first line), a preset's name puts its text in the field, and its remove
/// button deletes it.
class PromptPresetsRow extends StatelessWidget {
  const PromptPresetsRow({
    super.key,
    required this.controller,
    required this.prompt,
  });

  final FolioController controller;

  /// The instructions field the presets fill and save from.
  final TextEditingController prompt;

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    final presets = controller.promptPresets;
    return Wrap(
      spacing: BistreSpacing.s8,
      runSpacing: BistreSpacing.s8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        ListenableBuilder(
          listenable: prompt,
          builder: (context, _) => EngravedButton(
            label: l10n.t(L10nKey.settingsPresetsSave),
            compact: true,
            icon: BistreUiIcon.plus,
            iconSize: 12,
            onPressed: prompt.text.trim().isEmpty
                ? null
                : () => unawaited(controller.savePromptPreset(prompt.text)),
          ),
        ),
        for (final p in presets)
          Wrap(
            spacing: 2,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              EngravedButton(
                label: p.name,
                compact: true,
                semanticsLabel: l10n.t(L10nKey.settingsPresetsUse, {
                  'name': p.name,
                }),
                onPressed: () => prompt.value = TextEditingValue(
                  text: p.text,
                  selection: TextSelection.collapsed(offset: p.text.length),
                ),
              ),
              BistreTwoPressConfirmButton.icon(
                key: ValueKey('preset_remove_${p.name}'),
                icon: BistreUiIcon.close,
                iconSize: 11,
                dimension: 34,
                semanticsLabel: l10n.t(L10nKey.settingsPresetsRemove, {
                  'name': p.name,
                }),
                confirmLabel: l10n.t(L10nKey.settingsPresetsRemoveConfirm),
                onConfirmed: () => unawaited(controller.deletePromptPreset(p)),
              ),
            ],
          ),
      ],
    );
  }
}
