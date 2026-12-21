import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'settings_confirm_delete.dart';

/// File manager row for inspecting and deleting local Bistre storage files.
class StorageFileManagerRow extends StatelessWidget {
  const StorageFileManagerRow({required this.controller, super.key});

  final FolioController controller;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final files = controller.storageFiles;
    return BistreSettingRow(
      anchorKey: 'updates.file_manager',
      label: l10n.t(L10nKey.settingsStorageFileManagerTitle),
      trailing: EngravedButton(
        label: l10n.t(L10nKey.settingsStorageRefreshFiles),
        compact: true,
        onPressed: () => unawaited(controller.refreshStorageFiles()),
      ),
      bottom: files.isEmpty
          ? InkText(
              l10n.t(L10nKey.settingsStorageFilesEmpty),
              role: InkTextRole.captionMeta,
              color: theme.inkMuted,
            )
          : SizedBox(
              height: (files.length * 42.0 * textScaleOf(context)).clamp(
                44.0,
                220.0,
              ),
              child: ScrollEdgeFade(
                fadeColor: theme.bgElevated,
                child: ListView.builder(
                  itemCount: files.length,
                  itemBuilder: (_, idx) {
                    final f = files[idx];
                    return Padding(
                      padding: const EdgeInsetsDirectional.only(bottom: 4),
                      child: FolioSurface(
                        borderRadius: BistreRadius.r8,
                        padding: const EdgeInsetsDirectional.fromSTEB(
                          10,
                          5,
                          6,
                          5,
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: InkText(
                                f.relPath,
                                role: InkTextRole.codeBlock,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            const SizedBox(width: 8),
                            InkText(
                              l10n.fileSize(f.sizeBytes),
                              role: InkTextRole.captionMeta,
                              color: theme.inkMuted,
                            ),
                            if (f.deletable) ...[
                              const SizedBox(width: 6),
                              SettingsConfirmDelete.icon(
                                resetKey: f.relPath,
                                size: 12,
                                label: l10n.t(
                                  L10nKey.settingsStorageDeleteFile,
                                ),
                                confirmLabel: l10n.t(
                                  L10nKey.settingsStorageDeleteFileConfirm,
                                ),
                                onConfirmed: () => unawaited(
                                  controller.deleteStorageFile(f.relPath),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
    );
  }
}
