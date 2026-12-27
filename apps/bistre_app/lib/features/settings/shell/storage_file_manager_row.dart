import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../shell/controller/folio_controller.dart';

/// File manager row for inspecting and deleting local Bistre storage files.
class StorageFileManagerRow extends StatelessWidget {
  const StorageFileManagerRow({required this.controller, super.key});

  final FolioController controller;

  Widget _buildFileItem(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineStorageFileEntry f,
  ) => BistreSpacing.xy(0, 6).pad(
    bistreRow([
      InkText(f.relPath, role: InkTextRole.codeBlock, singleLine: true).exp,
      const SizedBox(width: 8),
      InkText.caption(
        l10n.fileSize(f.sizeBytes),
        color: theme.inkMuted,
        tabularFigures: true,
      ),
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
          onConfirmed: () => unawaited(
            controller.otaStorageController.deleteStorageFile(f.relPath),
          ),
        ),
      ],
    ], max: true),
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final files = controller.otaStorageController.storageFiles;
    return BistreSettingRow(
      anchorKey: 'updates.file_manager',
      label: l10n.t(L10nKey.settingsStorageFileManagerTitle),
      trailing: EngravedButton(
        label: l10n.t(L10nKey.settingsStorageRefreshFiles),
        compact: true,
        onPressed: () =>
            unawaited(controller.otaStorageController.refreshStorageFiles()),
      ),
      bottom: files.isEmpty
          ? FolioEmptyState.compact(
              icon: BistreUiIcon.folder,
              title: l10n.t(L10nKey.settingsStorageFilesEmpty),
            )
          : SizedBox(
              height: (files.length * 42.0 * textScaleOf(context)).clamp(
                44.0,
                220.0,
              ),
              child: ScrollEdgeFade(
                fadeColor: theme.bgElevated,
                child: ListView.separated(
                  itemCount: files.length,
                  separatorBuilder: (_, _) => const FolioDivider(),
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
    controller.threadTransferController.saveFileWithOutcome(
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

  Widget _buildChatsRow(BistreLocalizationController l10n) {
    final tr = l10n.t, c = controller;
    return BistreSettingRow(
      anchorKey: 'updates.export_chats',
      label: tr(L10nKey.settingsStorageChatsDataLabel),
      bottom: BistreActionBar(
        secondary: [
          _btn(
            tr(L10nKey.settingsStorageExportAll),
            () => _save(
              l10n,
              L10nKey.settingsStorageExportAll,
              'bistre-chats.zip',
              L10nKey.fileFilterZip,
              '*.zip',
              (p) => c.threadTransferController.exportChatsZip(
                p,
                notifySuccess: false,
              ),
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
                  ? c.threadTransferController.importChatsZip(p)
                  : c.threadTransferController.importThreadsFromFile(p),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSettingsRow(BistreLocalizationController l10n) {
    final tr = l10n.t, c = controller;
    return BistreSettingRow(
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
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    return BistreSettingsSection(
      title: l10n.t(L10nKey.settingsStorageExportImportTitle),
      subtitle: l10n.t(L10nKey.settingsStorageExportImportHint),
      children: [_buildChatsRow(l10n), _buildSettingsRow(l10n)],
    );
  }
}

/// Database backup, two-step validated restore, and unused-file cleanup bar.
class StorageDatabaseActions extends StatefulWidget {
  const StorageDatabaseActions({
    super.key,
    required this.controller,
    required this.onBackup,
  });

  final FolioController controller;
  final VoidCallback onBackup;

  @override
  State<StorageDatabaseActions> createState() => _StorageDatabaseActionsState();
}

class _StorageDatabaseActionsState extends State<StorageDatabaseActions> {
  String? _pendingRestorePath;
  bool _busy = false;

  Future<void> _pickRestoreFile() async {
    final l10n = BistreLocalizations.of(context);
    final chosen = await BistreDesktopHost.pickLocalFile(
      title: l10n.t(L10nKey.settingsStorageRestoreDb),
      filterLabel: l10n.t(L10nKey.fileFilterDatabase),
      filterSpec: '*.sqlite3',
    );
    if (chosen != null && chosen.isNotEmpty && mounted) {
      setState(() => _pendingRestorePath = chosen);
    }
  }

  Future<void> _restoreDatabase(String srcPath) async {
    if (_busy) return;
    setState(() => _busy = true);
    final ctrl = widget.controller;
    try {
      await ctrl.gateway.restoreDatabase(srcPath);
      await ctrl.rehydrateAfterDatabaseRestore();
      if (ctrl.disposed) return;
      ctrl.showToast(L10nKey.toastDatabaseRestored, tone: ToastTone.ok);
    } catch (e) {
      ctrl.noteNonFatal('restore_database', e);
      ctrl.showToast(L10nKey.diagStorageIoError, tone: ToastTone.error);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        tr = BistreLocalizations.of(context).t;
    final ctrl = widget.controller;
    EngravedButton btn(
      L10nKey k,
      VoidCallback? onTap, {
      Key? key,
      BistreUiIcon? icon,
      Color? iconColor,
    }) => EngravedButton(
      key: key,
      label: tr(k),
      compact: true,
      icon: icon,
      iconColor: iconColor,
      onPressed: onTap,
    );
    return ListenableBuilder(
      listenable: ctrl.session,
      builder: (context, _) {
        final blocked = _busy || ctrl.hasAnyActiveRun;
        final bar = BistreActionBar(
          secondary: [
            btn(
              L10nKey.settingsStorageBackupDb,
              widget.onBackup,
              icon: BistreUiIcon.download,
              iconColor: theme.accentBrass,
            ),
            if (_pendingRestorePath case final restorePath?) ...[
              EngravedButton(
                key: const Key('storage.restore.confirm'),
                label: tr(L10nKey.settingsStorageRestoreDbConfirm, {
                  'name': restorePath.split(RegExp(r'[/\\]')).last,
                }),
                compact: true,
                icon: BistreUiIcon.refresh,
                iconColor: theme.statusErr,
                onPressed: blocked
                    ? null
                    : () {
                        setState(() => _pendingRestorePath = null);
                        unawaited(_restoreDatabase(restorePath));
                      },
              ),
              btn(
                L10nKey.settingsStorageRestoreDbCancel,
                () => setState(() => _pendingRestorePath = null),
                key: const Key('storage.restore.cancel'),
              ),
            ] else
              btn(
                L10nKey.settingsStorageRestoreDb,
                blocked ? null : () => unawaited(_pickRestoreFile()),
                key: const Key('storage.restore'),
                icon: BistreUiIcon.refresh,
              ),
            btn(
              L10nKey.settingsStorageCleanUnused,
              blocked
                  ? null
                  : () => unawaited(
                      ctrl.otaStorageController.cleanUnusedStorageFiles(),
                    ),
              key: const Key('storage.cleanUnused'),
              icon: BistreUiIcon.trash,
            ),
          ],
        );
        if (!ctrl.hasAnyActiveRun) return bar;
        return bistreColumn(
          [
            bar,
            InkText.caption(
              tr(L10nKey.settingsStorageActiveRunsNotice),
              color: theme.statusWarn,
            ),
          ],
          spacing: 6,
          start: true,
        );
      },
    );
  }
}
