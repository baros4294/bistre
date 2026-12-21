import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../shell/settings_helpers.dart';
import '../shell/settings_rows.dart' show buildSettingsEntityList;

/// Master list pane for `ProjectsSettingsView`: "New project" button and saved project tiles.
Widget buildProjectsSettingsList({
  required BistreThemeData theme,
  required BistreLocalizationController l10n,
  required List<EngineProject> projects,
  required String selectedId,
  required bool phone,
  required VoidCallback onNew,
  required void Function(EngineProject project, bool cardRow) onSelect,
}) => Column(
  crossAxisAlignment: CrossAxisAlignment.stretch,
  children: [
    EngravedButton(
      label: l10n.t(L10nKey.settingsProjectsNew),
      icon: BistreUiIcon.plus,
      iconColor: theme.accentBrass,
      onPressed: onNew,
    ),
    if (projects.isNotEmpty) ...[
      const SizedBox(height: BistreSpacing.s12),
      ...buildSettingsEntityList<EngineProject>(
        projects,
        phone: phone,
        itemBuilder: (p, cardRow) => SettingsEntityTile(
          label: p.name,
          selected: !cardRow && p.id == selectedId,
          cardRow: cardRow,
          leading: BistreIcon(
            BistreUiIcon.folder,
            size: 15,
            color: (!cardRow && p.id == selectedId) || cardRow
                ? theme.accentBrass
                : theme.inkSecondary,
          ),
          onTap: () => onSelect(p, cardRow),
        ),
      ),
    ],
  ],
);

/// Primary and secondary action bar for `ProjectsSettingsView` (Create/Save, Cancel, New chat, Delete).
Widget buildProjectEditorActionBar({
  required BistreLocalizationController l10n,
  required String selectedId,
  required bool inlineModal,
  required VoidCallback onSave,
  required VoidCallback onCancel,
  required VoidCallback onNewChat,
  required VoidCallback onDelete,
}) {
  final creating = selectedId.isEmpty;
  return BistreActionBar(
    primary: EngravedButton(
      label: creating
          ? l10n.t(L10nKey.settingsProjectsCreate)
          : l10n.t(L10nKey.settingsAssistantsSaveAction),
      primary: true,
      onPressed: onSave,
    ),
    secondary: [
      if (creating && inlineModal)
        EngravedButton(
          label: l10n.t(L10nKey.threadCancel),
          onPressed: onCancel,
        ),
      if (!creating) ...[
        EngravedButton(
          label: l10n.t(L10nKey.sidebarProjectNewChat),
          icon: BistreUiIcon.newChat,
          iconSize: 13,
          onPressed: onNewChat,
        ),
        BistreTwoPressConfirmButton.labeled(
          key: ValueKey<String>('project_delete_$selectedId'),
          label: l10n.t(L10nKey.settingsProjectsDelete),
          confirmLabel: l10n.t(L10nKey.settingsProjectsDeleteConfirm),
          icon: BistreUiIcon.trash,
          iconSize: 13,
          compact: false,
          onConfirmed: onDelete,
        ),
      ],
    ],
  );
}
