import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/feed/content_direction.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_helpers.dart';
import '../shared/settings_layout_surface.dart';
import '../shared/settings_ledger_widgets.dart';
import 'about_specimen_card.dart';
import 'diagnostic_log_card.dart';
import 'ota_updates_section.dart';
import 'storage_file_manager_row.dart';
import 'storage_footprint_ledger.dart';
import 'storage_reset_ledger.dart';

enum _DataPage { storage, updates }

/// Vertical drill-down hub for Data settings: Storage & Backup and Updates.
class UpdatesStorageSettingsView extends StatefulWidget {
  const UpdatesStorageSettingsView({
    super.key,
    required this.controller,
    this.onRegisterBackHandler,
  });

  final FolioController controller;
  final void Function(bool Function()? handler)? onRegisterBackHandler;

  @override
  State<UpdatesStorageSettingsView> createState() =>
      _UpdatesStorageSettingsViewState();
}

class _UpdatesStorageSettingsViewState extends State<UpdatesStorageSettingsView>
    with
        SettingsControllerListenerMixin<UpdatesStorageSettingsView>,
        SettingsHubMixin<UpdatesStorageSettingsView, _DataPage> {
  final _feedUrlCtrl = TextEditingController();
  final _feedUrlFocus = FocusNode();

  @override
  FolioController get hubController => widget.controller;
  @override
  SettingsTab get hubTab => SettingsTab.data;
  @override
  void onListenedControllerChanged() {
    if (mounted) syncHubTarget();
  }

  @override
  void Function(bool Function()? handler)? get backHandlerRegistrar =>
      widget.onRegisterBackHandler;

  static const _kOtaAnc = {
    'updates.current_version',
    'updates.auto_check',
    'updates.channel',
    'updates.feed_url',
  };

  @override
  _DataPage? resolveHubPage(String? sec, String? anc) {
    if (anc != null && anc.isNotEmpty) {
      if (_kOtaAnc.contains(anc)) return _DataPage.updates;
      if (anc.startsWith('updates.')) return _DataPage.storage;
    }
    return const {
      'storage': _DataPage.storage,
      'updates': _DataPage.updates,
    }[sec];
  }

  @override
  void initState() {
    super.initState();
    syncHubTarget(fromInit: true);
    unawaited(widget.controller.libraryController.ensureLibraryLoaded());
    unawaited(widget.controller.otaStorageController.refreshStorageFiles());
  }

  @override
  void didUpdateWidget(covariant UpdatesStorageSettingsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    syncHubTarget();
  }

  @override
  void dispose() {
    _feedUrlCtrl.dispose();
    _feedUrlFocus.dispose();
    disposeHub();
    super.dispose();
  }

  Future<void> _backupDatabase() {
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    return ctrl.threadTransferController.saveFileWithOutcome(
      title: l10n.t(L10nKey.settingsStorageBackupDb),
      defaultName: 'bistre-backup.sqlite3',
      filterLabel: l10n.t(L10nKey.fileFilterDatabase),
      filterSpec: '*.sqlite3',
      writeToPath: (p) => ctrl.threadTransferController.backupDatabaseTo(
        p,
        notifySuccess: false,
      ),
      okKey: L10nKey.toastBackupSaved,
    );
  }

  Widget? _buildDataDirBottom(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
    String dataDir,
  ) {
    if (dataDir.isEmpty && !ctrl.isDevEnvironment) return null;
    return bistreColumn(
      [
        if (dataDir.isNotEmpty)
          bistrePanel(
            theme.reducedEffects
                ? theme.bgSurface
                : theme.recessedSurfaceOn(theme.bgCanvas, lightDepth: 0.04),
            key: const Key('storage_data_dir_pill'),
            radius: BistreRadius.control,
            border: theme.reducedEffects
                ? theme.borderControl
                : theme.borderHairline,
            padding: const EdgeInsetsDirectional.fromSTEB(10, 4, 6, 4),
            child: SettingsRubricRow(
              rubricKey: const Key('storage_data_dir_rubric'),
              rubricColor: ctrl.isDevEnvironment
                  ? theme.statusWarn
                  : theme.borderHairline,
              padding: EdgeInsets.zero,
              child: bistreRow([
                OwnDirection(
                  text: dataDir,
                  child: InkText(
                    dataDir,
                    role: InkTextRole.codeBlock,
                    color: theme.inkPrimary,
                    singleLine: true,
                    overflow: TextOverflow.ellipsis,
                  ),
                ).exp,
                const SizedBox(width: 6),
                BistreIconButton(
                  key: const Key('storage_data_dir_copy'),
                  icon: BistreUiIcon.copy,
                  size: 13,
                  dimension: 28,
                  color: theme.inkSecondary,
                  semanticsLabel: l10n.t(L10nKey.chatActionCopy),
                  onPressed: () => unawaited(ctrl.copyText(dataDir)),
                ),
              ], max: true),
            ),
          ),
        if (ctrl.isDevEnvironment)
          SettingsStatusIndicator(
            label: l10n.t(L10nKey.settingsStorageDevBadge),
            tone: SettingsStatusTone.warn,
          ),
      ],
      spacing: 8,
      start: true,
    );
  }

  static const _kHubItems = [
    (
      'data_hub_storage',
      BistreUiIcon.folder,
      L10nKey.settingsSubtabUpdatesStorageBackup,
      L10nKey.settingsDataStorageHubHint,
      _DataPage.storage,
    ),
    (
      'data_hub_updates',
      BistreUiIcon.download,
      L10nKey.settingsSubtabUpdatesUpdates,
      L10nKey.settingsOtaSectionSubtitle,
      _DataPage.updates,
    ),
  ];

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context), ctrl = widget.controller;
    return buildHubPageView(
      context,
      hubTitle: L10nKey.settingsTabData,
      items: _kHubItems,
      bottom: 40,
      buildPage: (page) => switch (page) {
        _DataPage.updates => [
          AboutSpecimenCard(controller: ctrl),
          OtaUpdatesSection(
            controller: ctrl,
            feedUrlCtrl: _feedUrlCtrl,
            feedUrlFocus: _feedUrlFocus,
          ),
        ],
        _DataPage.storage => _buildStorageTab(theme, l10n, ctrl),
      },
    );
  }

  List<Widget> _buildStorageTab(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final tr = l10n.t, health = ctrl.health, stats = ctrl.storageStats;
    return [
      BistreSettingsSection(
        title: tr(L10nKey.settingsStorageSectionTitle),
        children: [
          BistreSettingRow(
            anchorKey: 'updates.data_dir',
            label: tr(L10nKey.settingsStorageDataDir),
            trailing: SettingsQuietActionButton(
              key: const Key('storage_open_folder_btn'),
              label: tr(L10nKey.settingsStorageOpenFolder),
              icon: BistreUiIcon.folder,
              iconColor: theme.accentBrass,
              reduceMotionOverride: ctrl.reduceMotionOverride,
              onPressed: ctrl.threadTransferController.openDataFolder,
            ),
            bottom: _buildDataDirBottom(
              theme,
              l10n,
              ctrl,
              stats?.dataDir ?? '',
            ),
          ),
          BistreSettingRow(
            anchorKey: 'updates.db_size',
            label: tr(L10nKey.settingsStorageDbSize),
            description: health == null
                ? null
                : tr(L10nKey.settingsEngineMetrics, {
                    'threads': health.threadCount,
                    'nodes': health.nodeCount,
                  }),
            trailing: stats == null
                ? null
                : SettingsLtrMetricText(
                    l10n.fileSize(stats.dbSizeBytes),
                    color: theme.inkSecondary,
                    role: InkTextRole.labelStrong,
                  ),
            bottom: bistreColumn([
              StorageFootprintLedger(
                stats: stats,
                files: ctrl.otaStorageController.storageFiles,
              ),
              StorageDatabaseActions(
                controller: ctrl,
                onBackup: () => unawaited(_backupDatabase()),
              ),
            ], spacing: 10),
          ),
          DiagnosticLogCard(controller: ctrl),
          StorageFileManagerRow(controller: ctrl),
        ],
      ),
      StorageExportImportSection(controller: ctrl),
      StorageResetLedger(controller: ctrl),
    ];
  }
}
