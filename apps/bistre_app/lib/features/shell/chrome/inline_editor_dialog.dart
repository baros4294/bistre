import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/feed/content_direction.dart';
import '../../settings/library/assistants_settings_view.dart';
import '../../settings/library/projects_settings_view.dart';
import '../../settings/shell/android_setup_modals.dart';
import '../controller/folio_controller.dart';

/// Builds a centered inline editor modal using the shared [buildSettingsModalDialog] shell.
Widget buildInlineEditorDialog(
  BuildContext context, {
  required FolioController controller,
  required String title,
  required VoidCallback onClose,
  required VoidCallback onOpenSettings,
  required Widget body,
  required Widget footer,
}) => buildSettingsModalDialog(
  context,
  controller: controller,
  title: title,
  onClose: onClose,
  maxWidthCap: 520,
  maxHeightFactor: 0.86,
  headerTrailing: EngravedButton(
    label: BistreLocalizations.of(context).t(L10nKey.shortcutSettings),
    compact: true,
    onPressed: onOpenSettings,
  ),
  body: [body],
  footer: footer,
);

/// Centered inline modal for creating or editing a project without leaving the active chat.
class InlineProjectEditorModal extends StatelessWidget {
  const InlineProjectEditorModal({super.key, required this.controller});

  final FolioController controller;

  @override
  Widget build(BuildContext context) =>
      ProjectsSettingsView(controller: controller, inlineModal: true);
}

/// Centered inline modal for creating or editing an assistant without leaving the active chat.
class InlineAssistantEditorModal extends StatelessWidget {
  const InlineAssistantEditorModal({super.key, required this.controller});

  final FolioController controller;

  @override
  Widget build(BuildContext context) =>
      AssistantsSettingsView(controller: controller, inlineModal: true);
}

/// Shared folder row used by [ProjectsSettingsView] in both Settings and inline modal modes.
Widget buildProjectFolderRow({
  required BistreThemeData theme,
  required BistreLocalizationController l10n,
  required String folder,
  required VoidCallback onChoose,
  required VoidCallback onClear,
}) => BistreSettingRow(
  anchorKey: 'projects.folder',
  label: l10n.t(L10nKey.settingsProjectsFolder),
  description: l10n.t(L10nKey.settingsProjectsFolderHint),
  bottom: Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (folder.isNotEmpty) ...[
        OwnDirection(
          text: folder,
          child: InkText(
            folder,
            role: InkTextRole.codeBlock,
            color: theme.inkPrimary,
          ),
        ),
        const SizedBox(height: BistreSpacing.s8),
      ],
      Wrap(
        spacing: BistreSpacing.s8,
        runSpacing: BistreSpacing.s8,
        children: [
          EngravedButton(
            label: l10n.t(L10nKey.settingsProjectsChooseFolder),
            compact: true,
            icon: BistreUiIcon.folder,
            iconColor: theme.accentBrass,
            onPressed: onChoose,
          ),
          if (folder.isNotEmpty)
            EngravedButton(
              label: l10n.t(L10nKey.settingsProjectsClearFolder),
              compact: true,
              onPressed: onClear,
            ),
        ],
      ),
    ],
  ),
);
