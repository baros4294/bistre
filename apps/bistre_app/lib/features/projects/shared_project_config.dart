import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_controls.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../settings/agent/workspace_hooks_card.dart';
import '../settings/shell/settings_helpers.dart';
import '../settings/shell/settings_rows.dart' show SettingsInputRow;
import '../shell/chrome/inline_editor_dialog.dart' show buildProjectFolderRow;

/// Shared project configuration fields (name, folder, instructions) and optional
/// workspace hooks review card, reused by `ProjectsSettingsView` and `ProjectWorkspaceView`.
Widget buildProjectConfigFields(
  BuildContext context, {
  required SettingsTextFields fields,
  required String folderPath,
  required bool nameRequiredError,
  required ValueChanged<String> onNameChanged,
  required ValueChanged<String> onInstructionsChanged,
  required VoidCallback onSubmitName,
  required VoidCallback onChooseFolder,
  required VoidCallback onClearFolder,
  EngineWorkspaceHooksStatus? hooks,
  bool showHooks = true,
  VoidCallback? onAllowHooks,
}) {
  final t = BistreTheme.of(context), l = BistreLocalizations.of(context);
  return bistreColumn([
    BistreSettingsSection(
      children: [
        SettingsInputRow(
          anchorKey: 'projects.name',
          label: l.t(L10nKey.settingsAssistantsNameLabel),
          controller: fields.ctrls[0],
          focusNode: fields.focus[0],
          placeholder: l.t(L10nKey.settingsProjectsNamePlaceholder),
          errorText: nameRequiredError
              ? l.t(L10nKey.diagValidationInvalidInput)
              : null,
          onChanged: onNameChanged,
          onSubmitted: onSubmitName,
        ),
        buildProjectFolderRow(
          theme: t,
          l10n: l,
          folder: folderPath.trim(),
          onChoose: onChooseFolder,
          onClear: onClearFolder,
        ),
        SettingsInputRow(
          anchorKey: 'projects.instructions',
          label: l.t(L10nKey.settingsProjectsInstructions),
          description: l.t(L10nKey.settingsProjectsInstructionsHint),
          controller: fields.ctrls[1],
          focusNode: fields.focus[1],
          placeholder: l.t(L10nKey.settingsProjectsInstructionsPlaceholder),
          maxLines: 5,
          minLines: 4,
          onChanged: onInstructionsChanged,
        ),
      ],
    ),
    if (hooks case final h? when showHooks && onAllowHooks != null) ...[
      const SizedBox(height: BistreSpacing.s16),
      buildWorkspaceHooksCard(l, hooks: h, onAllow: onAllowHooks),
    ],
  ]);
}
