import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../shell/controller/folio_controller.dart';

/// Picks a folder for the open chat via the native OS folder picker.
/// In a project chat with its own folder, updates that project's folder path inline;
/// otherwise [add] appends a workspace folder or replaces the app workspace root.
Future<void> chooseChatFolder(
  FolioController ctrl,
  String title, {
  required bool add,
}) async {
  final picked = await BistreDesktopHost.pickLocalFolder(title: title);
  if (picked == null || picked.isEmpty) return;
  if (ctrl.folderProject case final project?) {
    await ctrl.saveProject(
      EngineProject(
        id: project.id,
        name: project.name,
        folderPath: picked,
        instructions: project.instructions,
        createdAtMs: project.createdAtMs,
      ),
    );
    return;
  }
  if (add) {
    await ctrl.addWorkspaceFolder(picked);
  } else {
    await ctrl.setWorkspaceRootPath(picked);
  }
}

/// The composer's folder button: lit while the chat can read a folder; opens the native
/// OS folder picker inline (updating the project's folder in project chats).
class ComposerFolderButton extends StatelessWidget {
  const ComposerFolderButton({super.key, required this.controller});

  final FolioController controller;

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    final project = controller.folderProject;
    return BistreIconButton(
      icon: BistreUiIcon.folder,
      size: 15,
      dimension: 30,
      active: controller.workspaceRootPath.isNotEmpty,
      semanticsLabel: project == null
          ? l10n.t(L10nKey.settingsAgentAddFolder)
          : l10n.t(L10nKey.settingsProjectsChooseFolder),
      onPressed: () => unawaited(
        chooseChatFolder(
          controller,
          l10n.t(L10nKey.settingsAgentWorkspaceDir),
          add: true,
        ),
      ),
    );
  }
}
