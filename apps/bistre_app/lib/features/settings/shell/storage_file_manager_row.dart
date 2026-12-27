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
import '../shared/settings_ledger_widgets.dart';

/// File manager ledger for inspecting and deleting local Bistre storage files.
class StorageFileManagerRow extends StatelessWidget {
  const StorageFileManagerRow({required this.controller, super.key});

  final FolioController controller;

  Color _categoryRubric(BistreThemeData theme, String category) {
    final cat = category.trim().toLowerCase();
    if (cat == 'database' || cat == 'db' || cat == 'sqlite') {
      return theme.accentWax;
    }
    if (cat == 'attachments' ||
        cat == 'attachment' ||
        cat == 'media' ||
        cat == 'blobs') {
      return theme.accentBrass;
    }
    if (cat == 'cache' ||
        cat == 'temp' ||
        cat == 'logs' ||
        cat == 'log' ||
        cat == 'ota') {
      return theme.statusWarn;
    }
    return theme.borderHairline;
  }

  Widget _buildFileItem(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineStorageFileEntry f,
  ) => SettingsRubricRow(
    rubricColor: _categoryRubric(theme, f.category),
    padding: const EdgeInsetsDirectional.fromSTEB(10, 6, 0, 6),
    rubricInset: 4,
    child: bistreRow([
      bistreColumn(
        [
          Directionality(
            textDirection: TextDirection.ltr,
            child: InkText(
              f.relPath,
              role: InkTextRole.codeBlock,
              singleLine: true,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (f.modifiedMs > 0)
            SettingsLtrMetricText(
              formatSystemIsoTimestamp(context, l10n, f.modifiedMs),
              color: theme.inkMuted,
            ),
        ],
        spacing: 2,
        start: true,
      ).exp,
      const SizedBox(width: 8),
      SettingsLtrMetricText(l10n.fileSize(f.sizeBytes), color: theme.inkMuted),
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
      trailing: SettingsQuietActionButton(
        key: const Key('storage_files_refresh_btn'),
        label: l10n.t(L10nKey.settingsStorageRefreshFiles),
        icon: BistreUiIcon.refresh,
        reduceMotionOverride: controller.reduceMotionOverride,
        onPressed: () => controller.otaStorageController.refreshStorageFiles(),
      ),
      bottom: files.isEmpty
          ? FolioEmptyState.compact(
              icon: BistreUiIcon.folder,
              title: l10n.t(L10nKey.settingsStorageFilesEmpty),
            )
          : SizedBox(
              height: (files.length * 48.0 * textScaleOf(context)).clamp(
                48.0,
                240.0,
              ),
              child: ScrollEdgeFade(
                fadeColor: theme.bgElevated,
                child: ListView.separated(
                  itemCount: files.length,
                  separatorBuilder: (_, _) => const FolioDivider(),
                  itemBuilder: (ctx, idx) =>
                      _buildFileItem(ctx, theme, l10n, files[idx]),
                ),
              ),
            ),
    );
  }
}

/// Editorial Data, Backup & Import-Export Ledger for Settings > Data > Storage.
class StorageExportImportSection extends StatelessWidget {
  const StorageExportImportSection({required this.controller, super.key});

  final FolioController controller;

  Future<void> _save(
    BistreLocalizationController l10n,
    L10nKey titleKey,
    String name,
    L10nKey filterKey,
    String spec,
    Future<bool> Function(String) write,
  ) => controller.threadTransferController.saveFileWithOutcome(
    title: l10n.t(titleKey),
    defaultName: name,
    filterLabel: l10n.t(filterKey),
    filterSpec: spec,
    writeToPath: write,
    okKey: L10nKey.toastExported,
  );

  Future<void> _pick(
    BistreLocalizationController l10n,
    L10nKey labelKey,
    L10nKey filterKey,
    String spec,
    Future<void> Function(String) onPicked,
  ) async {
    final p = await BistreDesktopHost.pickLocalFile(
      title: l10n.t(labelKey),
      filterLabel: l10n.t(filterKey),
      filterSpec: spec,
    );
    if (p != null && p.isNotEmpty) await onPicked(p);
  }

  Widget _buildChatsRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final tr = l10n.t, c = controller;
    final health = c.health, stats = c.storageStats;
    final metrics = <Widget>[
      if (health != null)
        SettingsLtrMetricText(
          tr(L10nKey.settingsEngineMetrics, {
            'threads': health.threadCount,
            'nodes': health.nodeCount,
          }),
          color: theme.inkMuted,
        ),
      if (stats != null)
        SettingsLtrMetricText(
          l10n.fileSize(stats.dbSizeBytes),
          color: theme.inkSecondary,
          fontWeight: FontWeight.w500,
        ),
    ];
    return BistreSettingRow(
      anchorKey: 'updates.export_chats',
      label: tr(L10nKey.settingsStorageChatsDataLabel),
      bottom: SettingsRubricRow(
        rubricKey: const Key('data_ledger_chats_rubric'),
        rubricColor: theme.accentWax,
        padding: const EdgeInsetsDirectional.fromSTEB(12, 4, 0, 4),
        rubricInset: 2,
        child: bistreColumn(
          [
            if (metrics.isNotEmpty)
              bistreWrap(metrics, spacing: 10, runSpacing: 2),
            BistreActionBar(
              secondary: [
                SettingsQuietActionButton(
                  key: const Key('data_ledger_export_chats'),
                  label: tr(L10nKey.settingsStorageExportAll),
                  icon: BistreUiIcon.download,
                  iconColor: theme.accentBrass,
                  reduceMotionOverride: c.reduceMotionOverride,
                  onPressed: () => _save(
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
                SettingsQuietActionButton(
                  key: const Key('data_ledger_import_chats'),
                  label: tr(L10nKey.settingsStorageImportChats),
                  icon: BistreUiIcon.folder,
                  reduceMotionOverride: c.reduceMotionOverride,
                  onPressed: () => _pick(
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
          ],
          spacing: 6,
          start: true,
        ),
      ),
    );
  }

  Widget _buildSettingsRow(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final tr = l10n.t, c = controller;
    final snapshotStamp = formatSystemIsoTimestamp(
      context,
      l10n,
      c.clock().millisecondsSinceEpoch,
    );
    return BistreSettingRow(
      anchorKey: 'updates.export_settings',
      label: tr(L10nKey.settingsStorageSettingsDataLabel),
      bottom: SettingsRubricRow(
        rubricKey: const Key('data_ledger_settings_rubric'),
        rubricColor: theme.accentBrass,
        padding: const EdgeInsetsDirectional.fromSTEB(12, 4, 0, 4),
        rubricInset: 2,
        child: bistreColumn(
          [
            SettingsLtrMetricText(
              snapshotStamp,
              key: const Key('data_ledger_snapshot_ts'),
              color: theme.inkMuted,
            ),
            BistreActionBar(
              secondary: [
                SettingsQuietActionButton(
                  key: const Key('data_ledger_export_settings'),
                  label: tr(L10nKey.settingsStorageExportSettings),
                  icon: BistreUiIcon.download,
                  iconColor: theme.accentBrass,
                  reduceMotionOverride: c.reduceMotionOverride,
                  onPressed: () => _save(
                    l10n,
                    L10nKey.settingsStorageExportSettings,
                    'bistre-settings.json',
                    L10nKey.fileFilterJson,
                    '*.json',
                    (p) => c.exportSettingsToFile(p, notifySuccess: false),
                  ),
                ),
                SettingsQuietActionButton(
                  key: const Key('data_ledger_import_settings'),
                  label: tr(L10nKey.settingsStorageImportSettings),
                  icon: BistreUiIcon.folder,
                  reduceMotionOverride: c.reduceMotionOverride,
                  onPressed: () => _pick(
                    l10n,
                    L10nKey.settingsStorageImportSettings,
                    L10nKey.fileFilterJson,
                    '*.json',
                    c.importSettingsFromFile,
                  ),
                ),
              ],
            ),
          ],
          spacing: 6,
          start: true,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return BistreSettingsSection(
      title: l10n.t(L10nKey.settingsStorageExportImportTitle),
      subtitle: l10n.t(L10nKey.settingsStorageExportImportHint),
      children: [
        _buildChatsRow(theme, l10n),
        _buildSettingsRow(context, theme, l10n),
      ],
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
      bool quiet = true,
    }) => EngravedButton(
      key: key,
      label: tr(k),
      compact: true,
      borderless: quiet,
      quiet: quiet,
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
              quiet: false,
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
