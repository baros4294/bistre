import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/primitives/bistre_icons.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../shell/controller/folio_controller.dart';

/// Picks a workspace folder via the native OS folder picker and activates it.
Future<void> chooseChatFolder(FolioController ctrl, String title) async {
  final picked = await BistreDesktopHost.pickLocalFolder(title: title);
  if (picked == null || picked.isEmpty) return;
  await ctrl.threadWorkspaceController.addAndActivateWorkspaceFolder(picked);
}

/// The composer's folder button: subtly tinted while the chat can read a folder,
/// with zero resting box fill; opens the native OS folder picker inline.
class ComposerFolderButton extends StatelessWidget {
  const ComposerFolderButton({super.key, required this.controller});

  final FolioController controller;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final hasFolder = controller.workspaceRootPath.isNotEmpty;
    return BistreIconButton(
      icon: BistreUiIcon.folder,
      size: 15,
      dimension: 30,
      toggled: hasFolder,
      color: hasFolder ? theme.accentBrass : null,
      semanticsLabel: l10n.t(L10nKey.settingsAgentAddFolder),
      onPressed: () => unawaited(
        chooseChatFolder(controller, l10n.t(L10nKey.settingsAgentWorkspaceDir)),
      ),
    );
  }
}
