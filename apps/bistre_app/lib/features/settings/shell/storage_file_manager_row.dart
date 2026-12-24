import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../shell/chrome/chat_header_actions.dart' show ChatExportFormat;
import '../../shell/controller/folio_controller.dart';

/// File manager row for inspecting and deleting local Bistre storage files.
class StorageFileManagerRow extends StatelessWidget {
  const StorageFileManagerRow({required this.controller, super.key});

  final FolioController controller;

  Widget _buildFileItem(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineStorageFileEntry f,
  ) => BistreSpacing.only(b: 4).pad(
    FolioSurface(
      borderRadius: BistreRadius.r8,
      padding: BistreSpacing.steb(10, 5, 6, 5),
      child: Row(
        children: [
          InkText(f.relPath, role: InkTextRole.codeBlock, singleLine: true).exp,
          const SizedBox(width: 8),
          InkText.caption(l10n.fileSize(f.sizeBytes), color: theme.inkMuted),
          if (f.deletable) ...[
            const SizedBox(width: 6),
            BistreTwoPressConfirmButton.icon(
              key: ValueKey('storage_delete_${f.relPath}'),
              iconSize: 12,
              semanticsLabel: l10n.t(L10nKey.settingsStorageDeleteFile, {
                'name': f.relPath,
              }),
              confirmLabel: l10n.t(L10nKey.threadConfirmDelete),
              confirmSemanticsLabel: l10n.t(
                L10nKey.settingsStorageDeleteFileConfirm,
              ),
              onConfirmed: () =>
                  unawaited(controller.deleteStorageFile(f.relPath)),
            ),
          ],
        ],
      ),
    ),
  );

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
          ? InkText.caption(
              l10n.t(L10nKey.settingsStorageFilesEmpty),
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
                  itemBuilder: (_, idx) =>
                      _buildFileItem(theme, l10n, files[idx]),
                ),
              ),
            ),
    );
  }
}

/// Export & import chats and settings section for Data > Storage & Backup.
class StorageExportImportSection extends StatelessWidget {
  const StorageExportImportSection({required this.controller, super.key});

  final FolioController controller;

  Widget _btn(String label, VoidCallback? onPressed) =>
      EngravedButton(label: label, compact: true, onPressed: onPressed);

  void _save(
    BistreLocalizationController l10n,
    L10nKey titleKey,
    String name,
    L10nKey filterKey,
    String spec,
    Future<bool> Function(String) write,
  ) => unawaited(
    controller.saveFileWithOutcome(
      title: l10n.t(titleKey),
      defaultName: name,
      filterLabel: l10n.t(filterKey),
      filterSpec: spec,
      writeToPath: write,
      okKey: L10nKey.toastExported,
    ),
  );

  void _pick(
    BistreLocalizationController l10n,
    L10nKey labelKey,
    L10nKey filterKey,
    String spec,
    Future<void> Function(String) onPicked,
  ) => unawaited(() async {
    final p = await BistreDesktopHost.pickLocalFile(
      title: l10n.t(labelKey),
      filterLabel: l10n.t(filterKey),
      filterSpec: spec,
    );
    if (p != null && p.isNotEmpty) await onPicked(p);
  }());

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context), tr = l10n.t, c = controller;
    return BistreSettingsSection(
      title: tr(L10nKey.settingsStorageExportImportTitle),
      subtitle: tr(L10nKey.settingsStorageExportImportHint),
      children: [
        BistreSettingRow(
          anchorKey: 'updates.export_chats',
          label: tr(L10nKey.settingsStorageChatsDataLabel),
          bottom: BistreActionBar(
            secondary: [
              for (final f in ChatExportFormat.values)
                _btn(
                  tr(f.settingsKey),
                  c.activeThread == null
                      ? null
                      : () => _save(
                          l10n,
                          L10nKey.settingsStorageExportCurrent,
                          'bistre-chat.${f.ext}',
                          f.filterKey,
                          '*.${f.ext}',
                          (p) => c.exportCurrentThreadToFile(
                            p,
                            format: f.name,
                            notifySuccess: false,
                          ),
                        ),
                ),
              _btn(
                tr(L10nKey.settingsStorageExportAll),
                () => _save(
                  l10n,
                  L10nKey.settingsStorageExportAll,
                  'bistre-chats.zip',
                  L10nKey.fileFilterZip,
                  '*.zip',
                  (p) => c.exportChatsZip(p, notifySuccess: false),
                ),
              ),
              _btn(
                tr(L10nKey.settingsStorageImportChats),
                () => _pick(
                  l10n,
                  L10nKey.settingsStorageImportChats,
                  L10nKey.fileFilterZip,
                  '*.zip;*.json',
                  (p) => p.toLowerCase().endsWith('.zip')
                      ? c.importChatsZip(p)
                      : c.importThreadsFromFile(p),
                ),
              ),
            ],
          ),
        ),
        BistreSettingRow(
          anchorKey: 'updates.export_settings',
          label: tr(L10nKey.settingsStorageSettingsDataLabel),
          bottom: BistreActionBar(
            secondary: [
              _btn(
                tr(L10nKey.settingsStorageExportSettings),
                () => _save(
                  l10n,
                  L10nKey.settingsStorageExportSettings,
                  'bistre-settings.json',
                  L10nKey.fileFilterJson,
                  '*.json',
                  (p) => c.exportSettingsToFile(p, notifySuccess: false),
                ),
              ),
              _btn(
                tr(L10nKey.settingsStorageImportSettings),
                () => _pick(
                  l10n,
                  L10nKey.settingsStorageImportSettings,
                  L10nKey.fileFilterJson,
                  '*.json',
                  c.importSettingsFromFile,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
