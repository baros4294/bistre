import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/layout/fuzzy_search.dart';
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

export 'storage_reset_ledger.dart' show StorageDatabaseActions;

/// Unlimited-item storage file manager with fuzzy search and virtualized list.
class StorageFileManagerRow extends StatefulWidget {
  const StorageFileManagerRow({required this.controller, super.key});

  final FolioController controller;

  static Color categoryRubric(
    BistreThemeData theme,
    EngineStorageFileCategory category,
  ) => switch (category) {
    EngineStorageFileCategory.database => theme.accentWax,
    EngineStorageFileCategory.attachments ||
    EngineStorageFileCategory.media => theme.accentBrass,
    EngineStorageFileCategory.updates ||
    EngineStorageFileCategory.cache => theme.statusWarn,
    EngineStorageFileCategory.other => theme.borderHairline,
  };

  @override
  State<StorageFileManagerRow> createState() => _StorageFileManagerRowState();
}

class _StorageFileManagerRowState extends State<StorageFileManagerRow> {
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  String _query = '';
  FuzzySearchIndex<EngineStorageFileEntry>? _index;
  int _indexSig = 0;

  @override
  void dispose() {
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  List<EngineStorageFileEntry> _filterFiles(
    List<EngineStorageFileEntry> files,
  ) {
    if (_query.trim().isEmpty) return files;
    final sig = Object.hashAll([for (final f in files) f.relPath]);
    if (_index == null || _indexSig != sig) {
      _indexSig = sig;
      _index = FuzzySearchIndex<EngineStorageFileEntry>(
        files,
        fieldsOf: (f) => <String>[f.relPath, f.category.name],
      );
    }
    return _index!.search(_query);
  }

  Widget _buildFileItem(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineStorageFileEntry f,
  ) => SettingsRubricRow(
    rubricColor: StorageFileManagerRow.categoryRubric(theme, f.category),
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
            widget.controller.otaStorageController.deleteStorageFile(f.relPath),
          ),
        ),
      ],
    ], max: true),
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final files = ctrl.otaStorageController.storageFiles;
    final visible = _filterFiles(files);
    return BistreSettingRow(
      anchorKey: 'updates.file_manager',
      label: l10n.t(L10nKey.settingsStorageFileManagerTitle),
      trailing: SettingsQuietActionButton(
        key: const Key('storage_files_refresh_btn'),
        label: l10n.t(L10nKey.settingsStorageRefreshFiles),
        icon: BistreUiIcon.refresh,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        onPressed: () => ctrl.otaStorageController.refreshStorageFiles(),
      ),
      bottom: files.isEmpty
          ? FolioEmptyState.compact(
              icon: BistreUiIcon.folder,
              title: l10n.t(L10nKey.settingsStorageFilesEmpty),
            )
          : bistreColumn([
              if (files.length > 4 || _query.isNotEmpty)
                SettingsLedgerSearchField(
                  controller: _searchCtrl,
                  focusNode: _searchFocus,
                  query: _query,
                  inputKey: const Key('storage_files_search_input'),
                  countKey: const Key('storage_files_match_count'),
                  placeholder: l10n.t(L10nKey.settingsSearchPlaceholder),
                  semanticsLabel: l10n.t(
                    L10nKey.settingsStorageFileManagerTitle,
                  ),
                  clearSemanticsLabel: l10n.t(L10nKey.settingsClearSearch),
                  visibleCount: visible.length,
                  totalCount: files.length,
                  compact: true,
                  onChanged: (v) => setState(() => _query = v),
                  onClear: () {
                    _searchCtrl.clear();
                    setState(() => _query = '');
                  },
                ),
              if (visible.isEmpty)
                InkText.caption(
                  l10n.t(L10nKey.commonNoMatches),
                  color: theme.inkMuted,
                )
              else
                SizedBox(
                  height: (visible.length * 48.0 * textScaleOf(context)).clamp(
                    48.0,
                    240.0,
                  ),
                  child: ScrollEdgeFade(
                    fadeColor: theme.bgElevated,
                    child: ListView.separated(
                      itemCount: visible.length,
                      separatorBuilder: (_, _) => const FolioDivider(),
                      itemBuilder: (ctx, idx) =>
                          _buildFileItem(ctx, theme, l10n, visible[idx]),
                    ),
                  ),
                ),
            ], spacing: 8),
    );
  }
}

/// Data, Backup & Import-Export Ledger for Settings > Data > Storage.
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

  Widget _buildDataLedgerRow({
    required String anchorKey,
    required String label,
    required Key rubricKey,
    required Color rubricColor,
    required List<Widget> headerWidgets,
    required List<Widget> actions,
  }) => BistreSettingRow(
    anchorKey: anchorKey,
    label: label,
    bottom: SettingsRubricRow(
      rubricKey: rubricKey,
      rubricColor: rubricColor,
      padding: const EdgeInsetsDirectional.fromSTEB(12, 4, 0, 4),
      rubricInset: 2,
      child: bistreColumn(
        [...headerWidgets, BistreActionBar(secondary: actions)],
        spacing: 6,
        start: true,
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final tr = l10n.t, c = controller;
    final health = c.health, stats = c.storageStats;
    final chatMetrics = <Widget>[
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
    final snapshotStamp = formatSystemIsoTimestamp(
      context,
      l10n,
      c.clock().millisecondsSinceEpoch,
    );

    return BistreSettingsSection(
      title: tr(L10nKey.settingsStorageExportImportTitle),
      subtitle: tr(L10nKey.settingsStorageExportImportHint),
      children: [
        _buildDataLedgerRow(
          anchorKey: 'updates.export_chats',
          label: tr(L10nKey.settingsStorageChatsDataLabel),
          rubricKey: const Key('data_ledger_chats_rubric'),
          rubricColor: theme.accentWax,
          headerWidgets: [
            if (chatMetrics.isNotEmpty)
              bistreWrap(chatMetrics, spacing: 10, runSpacing: 2),
          ],
          actions: [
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
        _buildDataLedgerRow(
          anchorKey: 'updates.export_settings',
          label: tr(L10nKey.settingsStorageSettingsDataLabel),
          rubricKey: const Key('data_ledger_settings_rubric'),
          rubricColor: theme.accentBrass,
          headerWidgets: [
            SettingsLtrMetricText(
              snapshotStamp,
              key: const Key('data_ledger_snapshot_ts'),
              color: theme.inkMuted,
            ),
          ],
          actions: [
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
    );
  }
}
