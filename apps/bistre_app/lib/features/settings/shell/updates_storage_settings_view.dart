import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/power_guard_host.dart';
import '../../chat/feed/content_direction.dart';
import '../../shell/controller/folio_controller.dart';
import '../../shell/screen/folio_shell_parts.dart' show updateProgressLabel;
import '../shared/schema_settings_sheet.dart';
import '../shared/settings_editorial_surface.dart';
import '../shared/settings_helpers.dart';
import '../shared/settings_ledger_widgets.dart';
import '../shared/settings_rows.dart';
import 'diagnostic_log_card.dart';
import 'storage_file_manager_row.dart';
import 'storage_footprint_ledger.dart';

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
  String _syncedFeedUrl = '';
  bool _showOtaDetails = false, _feedUrlInvalid = false;

  @override
  FolioController get hubController => widget.controller;
  @override
  SettingsTab get hubTab => SettingsTab.data;
  @override
  void onListenedControllerChanged() {
    if (!mounted) return;
    _syncFeedUrl();
    syncHubTarget();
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
    _syncFeedUrl(force: true);
    syncHubTarget(fromInit: true);
    unawaited(widget.controller.libraryController.ensureLibraryLoaded());
    unawaited(widget.controller.otaStorageController.refreshStorageFiles());
  }

  @override
  void didUpdateWidget(covariant UpdatesStorageSettingsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncFeedUrl(force: !identical(oldWidget.controller, widget.controller));
    syncHubTarget();
  }

  void _syncFeedUrl({bool force = false}) {
    if (!force &&
        (_feedUrlFocus.hasFocus || isImeComposing(_feedUrlCtrl.value))) {
      return;
    }
    final raw = widget.controller.settings.otaFeedUrl;
    final desired = raw.isEmpty ? _kDefaultRepoSlug : raw;
    if (force || desired != _syncedFeedUrl) {
      _syncedFeedUrl = desired;
      if (_feedUrlCtrl.text != desired) _feedUrlCtrl.text = desired;
    }
  }

  @override
  void dispose() {
    disposeHub();
    disposeNotifiers(<ChangeNotifier>[_feedUrlCtrl, _feedUrlFocus]);
    super.dispose();
  }

  Future<void> _saveFeedAndCheck() async {
    final ctrl = widget.controller;
    final url = _feedUrlCtrl.text.trim();
    if (!isValidOtaFeedInput(url)) {
      setState(() => _feedUrlInvalid = true);
      _feedUrlFocus.requestFocus();
      return;
    }
    if (_feedUrlInvalid) setState(() => _feedUrlInvalid = false);
    if (url != ctrl.settings.otaFeedUrl) {
      final ok = await ctrl.applySettingMutation(
        EngineSettingMutation.textValue('ota_feed_url', url),
        quiet: true,
      );
      if (!ok) return;
    }
    await ctrl.checkForUpdates(feedUrlOverride: url.isNotEmpty ? url : null);
  }

  Future<void> _saveFile(
    L10nKey titleKey,
    String name,
    L10nKey filterKey,
    String spec,
    Future<bool> Function(String) write, [
    L10nKey okKey = L10nKey.toastExported,
  ]) {
    final l10n = BistreLocalizations.of(context);
    return widget.controller.threadTransferController.saveFileWithOutcome(
      title: l10n.t(titleKey),
      defaultName: name,
      filterLabel: l10n.t(filterKey),
      filterSpec: spec,
      writeToPath: write,
      okKey: okKey,
    );
  }

  Widget _buildOtaProgressPanel(UpdateDownloadProgress? progress) {
    final ctrl = widget.controller, check = ctrl.updateCheck;
    final sample =
        progress ??
        UpdateDownloadProgress(
          version: check?.latestVersion ?? ctrl.health?.coreVersion ?? '',
          downloadedBytes: 0,
          totalBytes: check?.downloadSizeBytes ?? 0,
          phase: 'downloading',
        );
    return bistreColumn([
      InkText.caption(
        updateProgressLabel(BistreLocalizations.of(context), sample),
        color: BistreTheme.of(context).inkSecondary,
        tabularFigures: true,
      ),
      FolioProgressBar(
        progress: sample.isVerifying ? -1 : (sample.fraction ?? -1),
        reduceMotionOverride: ctrl.settings.reduceMotionOverride,
      ),
    ], spacing: 6);
  }

  Widget _compactBtn(
    L10nKey key,
    VoidCallback? onPressed, {
    bool primary = false,
    BistreUiIcon? icon,
    Color? iconColor,
  }) => EngravedButton(
    label: BistreLocalizations.of(context).t(key),
    primary: primary,
    compact: true,
    icon: icon,
    iconColor: iconColor,
    onPressed: onPressed,
  );

  Widget _confirmBtn(
    L10nKey labelKey,
    L10nKey confirmKey,
    BistreUiIcon icon,
    Future<void> Function() action, {
    Map<String, Object?> confirmArgs = const {},
    bool dangerHint = false,
  }) => BistreTwoPressConfirmButton.labeled(
    label: BistreLocalizations.of(context).t(labelKey),
    confirmLabel: BistreLocalizations.of(context).t(confirmKey, confirmArgs),
    icon: icon,
    iconSize: 13,
    dangerHint: dangerHint,
    onConfirmed: () => unawaited(action()),
  );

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
          SettingsRubricRow(
            key: const Key('storage_data_dir_pill'),
            rubricKey: const Key('storage_data_dir_rubric'),
            rubricColor: ctrl.isDevEnvironment
                ? theme.statusWarn
                : theme.borderHairline,
            padding: const EdgeInsetsDirectional.fromSTEB(10, 4, 0, 4),
            rubricInset: 4,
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
        _DataPage.updates => [_buildUpdatesTab(theme, l10n, ctrl)],
        _DataPage.storage => _buildStorageTab(theme, l10n, ctrl),
      },
    );
  }

  Widget _buildUpdatesTab(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final tr = l10n.t, check = ctrl.updateCheck;
    final installedVersion = ctrl.health?.coreVersion;
    final isUpToDate = check != null && !check.updateAvailable;
    final checkIsPrimary =
        check?.updateAvailable != true && ctrl.pendingUpdateVersion == null;
    final checkButton = _compactBtn(
      ctrl.checkingUpdates
          ? L10nKey.settingsOtaChecking
          : L10nKey.settingsOtaCheckButton,
      ctrl.checkingUpdates ? null : () => unawaited(_saveFeedAndCheck()),
      primary: checkIsPrimary,
      icon: BistreUiIcon.download,
      iconColor: checkIsPrimary ? theme.onAccentWax : theme.inkSecondary,
    );
    final reinstallButton =
        isUpToDate &&
            check.latestVersion == check.currentVersion &&
            ctrl.pendingUpdateVersion == null
        ? _compactBtn(
            ctrl.stagingUpdate
                ? L10nKey.settingsOtaStaging
                : L10nKey.settingsOtaReinstall,
            ctrl.stagingUpdate
                ? null
                : () => unawaited(
                    ctrl.otaStorageController.reinstallCurrentVersion(),
                  ),
          )
        : null;
    return BistreSettingsSection(
      children: [
        BistreSettingRow(
          anchorKey: 'updates.current_version',
          label: tr(L10nKey.settingsOtaCurrentVersion),
          description: installedVersion == null ? null : 'v$installedVersion',
          trailing: isUpToDate
              ? BistreStatusNote(
                  label: tr(L10nKey.settingsOtaUpToDate, {
                    'version': check.currentVersion,
                  }),
                )
              : checkButton,
          bottom: isUpToDate
              ? ValueListenableBuilder<UpdateDownloadProgress?>(
                  valueListenable: ctrl.updateDownloadProgress,
                  builder: (_, progress, _) => bistreColumn([
                    BistreActionBar(
                      primary: checkButton,
                      secondary: [?reinstallButton],
                    ),
                    if (ctrl.stagingUpdate || progress != null)
                      _buildOtaProgressPanel(progress),
                  ], spacing: 10),
                )
              : null,
        ),
        if (ctrl.pendingUpdateVersion case final pending?)
          BistreSettingRow(
            label: tr(L10nKey.settingsOtaStagedReady, {'version': pending}),
            description: tr(
              BistrePowerGuardHost.isAndroid
                  ? L10nKey.settingsOtaInstallAndroidHint
                  : L10nKey.settingsOtaInstallDesktopHint,
            ),
            trailing: _compactBtn(
              ctrl.installingUpdate
                  ? L10nKey.settingsOtaInstalling
                  : L10nKey.settingsOtaInstall,
              ctrl.installingUpdate || ctrl.hasAnyActiveRun
                  ? null
                  : () => unawaited(ctrl.otaStorageController.installUpdate()),
              primary: true,
            ),
          ),
        if (check != null &&
            check.updateAvailable &&
            ctrl.pendingUpdateVersion != check.latestVersion)
          ColoredBox(
            color: theme.reducedEffects
                ? theme.bgSurface
                : Color.alphaBlend(
                    theme.accentBrass.withValues(alpha: 0.08),
                    theme.bgElevated,
                  ),
            child: BistreSpacing.xy(BistreSpacing.s16, 14).pad(
              bistreColumn([
                bistreWrap(
                  [
                    BistrePanelHeader(
                      title: tr(L10nKey.settingsOtaUpdateAvailable, {
                        'version': check.latestVersion,
                      }),
                      titleColor: theme.inkPrimary,
                    ),
                    if (check.downloadSizeBytes > 0)
                      InkText.caption(
                        UpdateDownloadProgress.formatBytes(
                          check.downloadSizeBytes,
                        ),
                        tabularFigures: true,
                      ),
                    if (check.signatureVerified)
                      BistreStatusNote(
                        label: tr(L10nKey.settingsOtaSignatureVerified),
                      ),
                  ],
                  spacing: 8,
                  runSpacing: 6,
                  center: true,
                ),
                if (check.releaseNotes.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  InkText.compact(
                    check.releaseNotes,
                    color: theme.inkSecondary,
                  ),
                ],
                if (ctrl.hasAnyActiveRun || check.activeRunsBlocking) ...[
                  const SizedBox(height: 8),
                  InkText.caption(
                    tr(L10nKey.settingsOtaActiveRunsNotice),
                    color: theme.statusWarn,
                  ),
                ],
                const SizedBox(height: 10),
                ValueListenableBuilder<UpdateDownloadProgress?>(
                  valueListenable: ctrl.updateDownloadProgress,
                  builder: (_, progress, _) =>
                      !ctrl.stagingUpdate && progress == null
                      ? _compactBtn(
                          L10nKey.settingsOtaDownloadStage,
                          () => unawaited(
                            ctrl.otaStorageController.stageAvailableUpdate(),
                          ),
                          primary: true,
                        )
                      : _buildOtaProgressPanel(progress),
                ),
              ], start: true),
            ),
          ),
        if (ctrl.otaStorageController.lastOtaDiagnostic case final otaDiag?)
          SettingsNoticeBox(
            isError: true,
            flat: true,
            child: bistreColumn(
              [
                BistrePanelHeader(
                  title: tr(L10nKey.settingsOtaCheckErrorTitle),
                  titleColor: theme.statusErr,
                ),
                InkText.compact(
                  l10n.tRawKey(otaDiag),
                  color: theme.inkSecondary,
                ),
                EngravedButton(
                  label: tr(L10nKey.settingsOtaTechnicalDetails),
                  compact: true,
                  expanded: _showOtaDetails,
                  icon: _showOtaDetails
                      ? BistreUiIcon.chevronUp
                      : BistreUiIcon.chevronDown,
                  iconSize: 12,
                  onPressed: () =>
                      setState(() => _showOtaDetails = !_showOtaDetails),
                ),
                if (_showOtaDetails)
                  InkText(
                    [
                      otaDiag,
                      ?ctrl.otaStorageController.lastOtaDetail,
                    ].join(': '),
                    role: InkTextRole.codeBlock,
                    color: theme.inkMuted,
                  ),
              ],
              spacing: 6,
              start: true,
            ),
          ),
        SchemaSettingsSheet(
          controller: ctrl,
          sectionIds: const ['data.updates'],
          excludeRowIds: const {'ota_feed_url'},
          wrapInSection: false,
        ),
        SettingsInputRow(
          anchorKey: 'updates.feed_url',
          label: tr(L10nKey.settingsOtaFeedUrl),
          description: tr(L10nKey.settingsOtaRepoHint),
          controller: _feedUrlCtrl,
          focusNode: _feedUrlFocus,
          placeholder: tr(L10nKey.placeholderOwnerRepo),
          technical: true,
          errorText: _feedUrlInvalid
              ? tr(L10nKey.settingsOtaInvalidFeedUrl)
              : null,
          onChanged: (_) =>
              _feedUrlInvalid ? setState(() => _feedUrlInvalid = false) : null,
          onSubmitted: () => unawaited(_saveFeedAndCheck()),
          bottomExtra: _compactBtn(L10nKey.settingsAppearanceFontReset, () {
            setState(() {
              _feedUrlCtrl.text = _kDefaultRepoSlug;
              _feedUrlInvalid = false;
            });
            unawaited(
              ctrl.applySettingMutation(
                const EngineSettingMutation.textValue(
                  'ota_feed_url',
                  _kDefaultRepoSlug,
                ),
                quiet: true,
              ),
            );
          }).align(AlignmentDirectional.centerEnd),
        ),
      ],
    );
  }

  List<Widget> _buildStorageTab(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final tr = l10n.t, health = ctrl.health, stats = ctrl.storageStats;
    return [
      SettingsTwoColumnBand(
        start: StorageExportImportSection(controller: ctrl),
        end: BistreSettingsSection(
          title: tr(L10nKey.settingsStorageSectionTitle),
          children: [
            BistreSettingRow(
              anchorKey: 'updates.data_dir',
              label: tr(L10nKey.settingsStorageDataDir),
              trailing: _compactBtn(
                L10nKey.settingsStorageOpenFolder,
                () => unawaited(ctrl.threadTransferController.openDataFolder()),
                icon: BistreUiIcon.folder,
                iconColor: theme.accentBrass,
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
                  onBackup: () => unawaited(
                    _saveFile(
                      L10nKey.settingsStorageBackupDb,
                      'bistre-backup.sqlite3',
                      L10nKey.fileFilterDatabase,
                      '*.sqlite3',
                      (p) => ctrl.threadTransferController.backupDatabaseTo(
                        p,
                        notifySuccess: false,
                      ),
                      L10nKey.toastBackupSaved,
                    ),
                  ),
                ),
              ], spacing: 10),
            ),
            if (ctrl.threads.isNotEmpty)
              BistreSettingRow(
                label: tr(L10nKey.settingsStorageDeleteAllChats),
                trailing: _confirmBtn(
                  L10nKey.sidebarClearAll,
                  L10nKey.sidebarClearAllConfirm,
                  BistreUiIcon.trash,
                  ctrl.threadController.clearAllThreads,
                  confirmArgs: {'count': ctrl.threads.length},
                  dangerHint: true,
                ),
              ),
            BistreSettingRow(
              anchorKey: 'updates.reset_settings',
              label: tr(L10nKey.settingsStorageResetSettings),
              description: tr(L10nKey.settingsStorageResetSettingsHint),
              trailing: _confirmBtn(
                L10nKey.settingsStorageResetSettingsAction,
                L10nKey.settingsStorageResetSettingsConfirm,
                BistreUiIcon.refresh,
                ctrl.resetUserSettings,
                dangerHint: true,
              ),
            ),
            BistreSettingRow(
              anchorKey: 'updates.erase_all',
              label: tr(L10nKey.settingsStorageEraseAll),
              description: tr(
                ctrl.libraryController.dataWipePending
                    ? L10nKey.settingsStorageErasePending
                    : L10nKey.settingsStorageEraseHint,
              ),
              trailing: ctrl.libraryController.dataWipePending
                  ? _compactBtn(
                      L10nKey.settingsStorageEraseCancel,
                      () => unawaited(ctrl.libraryController.cancelDataWipe()),
                    )
                  : _confirmBtn(
                      L10nKey.settingsStorageEraseAction,
                      L10nKey.settingsStorageEraseConfirm,
                      BistreUiIcon.trash,
                      ctrl.libraryController.requestDataWipe,
                      dangerHint: true,
                    ),
            ),
            DiagnosticLogCard(controller: ctrl),
            StorageFileManagerRow(controller: ctrl),
          ],
        ),
      ),
    ];
  }

  static const String _kDefaultRepoSlug = 'baros4294/bistre';
}
