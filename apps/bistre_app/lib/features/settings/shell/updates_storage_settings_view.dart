import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../../platform/file_transfer_host.dart';
import '../../../platform/power_guard_host.dart';
import '../../shell/chrome/chat_header_actions.dart' show ChatExportFormat;
import '../../shell/controller/folio_controller.dart';
import '../../shell/screen/folio_shell_parts.dart' show UpdateTopBanner;
import 'diagnostic_log_card.dart';
import 'settings_helpers.dart';
import 'settings_rows.dart';
import 'settings_sub_tab_bar.dart';
import 'snapshot_sync_controller.dart';
import 'snapshot_sync_section.dart';
import 'storage_file_manager_row.dart';

/// Updates & Local Storage Studio:
/// - Real zero-telemetry Track-A/B OTA update checks + offline Ed25519 signature verification
/// - Release channel (`Stable | Beta`), configurable manifest feed URL, active-run deferral banner
/// - Local storage folder inspector with Dev Environment isolation badge, OS "Open folder",
///   and WAL-safe `VACUUM INTO` database backup.
class UpdatesStorageSettingsView extends StatefulWidget {
  const UpdatesStorageSettingsView({super.key, required this.controller});

  final FolioController controller;

  @override
  State<UpdatesStorageSettingsView> createState() =>
      _UpdatesStorageSettingsViewState();
}

class _UpdatesStorageSettingsViewState extends State<UpdatesStorageSettingsView>
    with SettingsSubTabMixin<UpdatesStorageSettingsView, UpdatesSubTab> {
  final _feedUrlCtrl = TextEditingController();
  final _feedUrlFocus = FocusNode();
  String _syncedFeedUrl = '';
  bool _showOtaDetails = false, _feedUrlInvalid = false;

  @override
  FolioController get subTabController => widget.controller;
  @override
  UpdatesSubTab get initialSubTab => UpdatesSubTab.updates;
  @override
  UpdatesSubTab? resolveSubTab(String? sec, String? anc) =>
      resolveUpdatesSubTab(sec, anc);

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onControllerChanged);
    _syncFeedUrl(force: true);
    syncSubTabTarget(fromInit: true);
    unawaited(widget.controller.ensureLibraryLoaded());
    unawaited(widget.controller.refreshStorageFiles());
  }

  @override
  void didUpdateWidget(covariant UpdatesStorageSettingsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final changed = !identical(oldWidget.controller, widget.controller);
    rebindListenable(
      oldWidget.controller,
      widget.controller,
      _onControllerChanged,
    );
    _syncFeedUrl(force: changed);
    syncSubTabTarget();
  }

  void _onControllerChanged() {
    if (!mounted) return;
    _syncFeedUrl();
    syncSubTabTarget();
  }

  void _syncFeedUrl({bool force = false}) {
    if (!force &&
        (_feedUrlFocus.hasFocus || isImeComposing(_feedUrlCtrl.value))) {
      return;
    }
    final desired = widget.controller.settings.otaFeedUrl.isEmpty
        ? _kDefaultRepoSlug
        : widget.controller.settings.otaFeedUrl;
    if (force || desired != _syncedFeedUrl) {
      _syncedFeedUrl = desired;
      if (_feedUrlCtrl.text != desired) _feedUrlCtrl.text = desired;
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerChanged);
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
      await ctrl.updateSettings(
        ctrl.settings.copyWith(otaFeedUrl: url),
        quiet: true,
      );
    }
    await ctrl.checkForUpdates(feedUrlOverride: url.isNotEmpty ? url : null);
  }

  Future<void> _saveFileWithToast(
    L10nKey titleKey,
    String defaultName,
    L10nKey filterKey,
    String filterSpec,
    Future<bool> Function(String path) writeToPath, {
    L10nKey successToast = L10nKey.toastExported,
  }) async {
    final l10n = BistreLocalizations.of(context);
    final outcome = await BistreFileTransferHost.saveFileWith(
      title: l10n.t(titleKey),
      defaultName: defaultName,
      filterLabel: l10n.t(filterKey),
      filterSpec: filterSpec,
      writeToPath: writeToPath,
    );
    if (outcome == SaveFileResult.saved) {
      widget.controller.showToast(successToast);
    } else if (outcome == SaveFileResult.commitFailed) {
      widget.controller.showToast(
        L10nKey.diagStorageIoError,
        tone: ToastTone.error,
      );
    }
  }

  Widget _buildOtaProgressPanel(UpdateDownloadProgress? progress) {
    final ctrl = widget.controller;
    final sample =
        progress ??
        UpdateDownloadProgress(
          version:
              ctrl.updateCheck?.latestVersion ?? ctrl.health?.coreVersion ?? '',
          downloadedBytes: 0,
          totalBytes: ctrl.updateCheck?.downloadSizeBytes ?? 0,
          phase: 'downloading',
        );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 6,
      children: [
        InkText(
          UpdateTopBanner.progressLabel(
            BistreLocalizations.of(context),
            sample,
          ),
          role: InkTextRole.captionMeta,
          color: BistreTheme.of(context).inkSecondary,
        ),
        FolioProgressBar(
          progress: sample.isVerifying ? -1 : (sample.fraction ?? -1),
          reduceMotionOverride: ctrl.settings.reduceMotionOverride,
        ),
      ],
    );
  }

  Widget _compactBtn(
    L10nKey key,
    VoidCallback? onPressed, {
    bool primary = false,
    BistreUiIcon? icon,
    Color? iconColor,
    bool? expanded,
    double? iconSize,
  }) => EngravedButton(
    label: BistreLocalizations.of(context).t(key),
    primary: primary,
    compact: true,
    icon: icon,
    iconColor: iconColor,
    iconSize: iconSize,
    expanded: expanded,
    onPressed: onPressed,
  );

  Widget _exportButton(
    L10nKey labelKey,
    String defaultName,
    L10nKey filterKey,
    String filterSpec,
    Future<bool> Function(String path) writeToPath, {
    L10nKey? titleKey,
    bool enabled = true,
  }) => _compactBtn(
    labelKey,
    !enabled
        ? null
        : () => unawaited(
            _saveFileWithToast(
              titleKey ?? labelKey,
              defaultName,
              filterKey,
              filterSpec,
              writeToPath,
            ),
          ),
  );

  Widget _importButton(
    L10nKey labelKey,
    L10nKey filterKey,
    String filterSpec,
    Future<void> Function(String path) onPicked,
  ) {
    final l10n = BistreLocalizations.of(context);
    return _compactBtn(
      labelKey,
      () => unawaited(() async {
        final chosen = await BistreDesktopHost.pickLocalFile(
          title: l10n.t(labelKey),
          filterLabel: l10n.t(filterKey),
          filterSpec: filterSpec,
        );
        if (chosen != null && chosen.isNotEmpty) await onPicked(chosen);
      }()),
    );
  }

  Widget _confirmBtn(
    L10nKey labelKey,
    L10nKey confirmKey,
    BistreUiIcon icon,
    Future<void> Function() action, [
    Map<String, Object?> confirmArgs = const {},
  ]) {
    final tr = BistreLocalizations.of(context).t;
    return BistreTwoPressConfirmButton.labeled(
      label: tr(labelKey),
      confirmLabel: tr(confirmKey, confirmArgs),
      icon: icon,
      iconSize: 13,
      onConfirmed: () => unawaited(action()),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final tr = l10n.t;
    final ctrl = widget.controller;
    final body = ScrollEdgeFade(
      fadeColor: theme.bgCanvas,
      child: ListView(
        controller: subTabScroll,
        padding: settingsPagePadding(context, top: 22, bottom: 40),
        children: [
          SettingsSubTabBar<UpdatesSubTab>(
            keyPrefix: 'updates',
            options: kUpdatesSubTabs,
            selected: subTab,
            onSelected: selectSubTab,
            semanticsLabel: tr(L10nKey.settingsTabUpdates),
          ),
          const SizedBox(height: BistreSpacing.s16),
          if (subTab == UpdatesSubTab.updates)
            _buildUpdatesTab(theme, l10n, ctrl),
          if (subTab == UpdatesSubTab.storage)
            ..._buildStorageTab(theme, l10n, ctrl),
          if (subTab == UpdatesSubTab.sync)
            SnapshotSyncSection(controller: ctrl),
        ],
      ),
    );
    return SettingsScrollAnchorHost(controller: subTabScroll, child: body);
  }

  Widget _buildUpdatesTab(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final tr = l10n.t;
    final s = ctrl.settings;
    final check = ctrl.updateCheck;
    final installedVersion = ctrl.health?.coreVersion;
    final isUpToDate = check != null && !check.updateAvailable;
    final checkIsPrimary =
        !(check != null && check.updateAvailable) &&
        ctrl.pendingUpdateVersion == null;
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
                : () => unawaited(ctrl.reinstallCurrentVersion()),
          )
        : null;
    return BistreSettingsSection(
      title: tr(L10nKey.settingsOtaSectionTitle),
      subtitle: tr(L10nKey.settingsOtaSectionSubtitle),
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
                  builder: (_, progress, _) => Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      BistreActionBar(
                        primary: checkButton,
                        secondary: [?reinstallButton],
                      ),
                      if (ctrl.stagingUpdate || progress != null) ...[
                        const SizedBox(height: 10),
                        _buildOtaProgressPanel(progress),
                      ],
                    ],
                  ),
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
                  : () => unawaited(ctrl.installUpdate()),
              primary: true,
            ),
          ),
        if (check != null &&
            check.updateAvailable &&
            ctrl.pendingUpdateVersion != check.latestVersion)
          ColoredBox(
            color: theme.bgSurface.withValues(alpha: 0.45),
            child: Padding(
              padding: const EdgeInsetsDirectional.all(BistreSpacing.s16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      InkText(
                        tr(L10nKey.settingsOtaUpdateAvailable, {
                          'version': check.latestVersion,
                        }),
                        role: InkTextRole.labelStrong,
                        color: theme.inkPrimary,
                      ),
                      if (check.downloadSizeBytes > 0)
                        InkText(
                          UpdateDownloadProgress.formatBytes(
                            check.downloadSizeBytes,
                          ),
                          role: InkTextRole.captionMeta,
                        ),
                      if (check.signatureVerified)
                        BistreStatusNote(
                          label: tr(L10nKey.settingsOtaSignatureVerified),
                        ),
                    ],
                  ),
                  if (check.releaseNotes.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    InkText(
                      check.releaseNotes,
                      role: InkTextRole.bodyCompact,
                      color: theme.inkSecondary,
                    ),
                  ],
                  if (ctrl.hasAnyActiveRun || check.activeRunsBlocking) ...[
                    const SizedBox(height: 8),
                    InkText(
                      tr(L10nKey.settingsOtaActiveRunsNotice),
                      role: InkTextRole.captionMeta,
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
                            () => unawaited(ctrl.stageAvailableUpdate()),
                            primary: true,
                          )
                        : _buildOtaProgressPanel(progress),
                  ),
                ],
              ),
            ),
          ),
        if (ctrl.lastOtaDiagnostic case final otaDiag?)
          Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(16, 0, 16, 12),
            child: SettingsNoticeBox(
              isError: true,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 6,
                children: [
                  InkText(
                    tr(L10nKey.settingsOtaCheckErrorTitle),
                    role: InkTextRole.labelStrong,
                    color: theme.statusErr,
                  ),
                  InkText(
                    l10n.tRawKey(otaDiag),
                    role: InkTextRole.bodyCompact,
                    color: theme.inkSecondary,
                  ),
                  _compactBtn(
                    L10nKey.settingsOtaTechnicalDetails,
                    () => setState(() => _showOtaDetails = !_showOtaDetails),
                    expanded: _showOtaDetails,
                    icon: _showOtaDetails
                        ? BistreUiIcon.chevronUp
                        : BistreUiIcon.chevronDown,
                    iconSize: 12,
                  ),
                  if (_showOtaDetails)
                    InkText(
                      [otaDiag, ?ctrl.lastOtaDetail].join(': '),
                      role: InkTextRole.codeBlock,
                      color: theme.inkMuted,
                    ),
                ],
              ),
            ),
          ),
        SettingsToggleRow(
          anchorKey: 'updates.auto_check',
          label: tr(L10nKey.settingsOtaAutoCheck),
          value: s.otaAutoCheck,
          reduceMotionOverride: ctrl.reduceMotionOverride,
          onChanged: (v) =>
              unawaited(ctrl.updateSettings(s.copyWith(otaAutoCheck: v))),
        ),
        SettingsDropdownRow<String>(
          anchorKey: 'updates.channel',
          dropdownKey: const ValueKey('updates_ota_channel_dropdown'),
          label: tr(L10nKey.settingsOtaChannel),
          selected: s.otaChannel,
          onSelected: (v) =>
              unawaited(ctrl.updateSettings(s.copyWith(otaChannel: v))),
          options: settingsDropdownOptions(l10n, const [
            ('stable', L10nKey.settingsOtaChannelStable),
            ('beta', L10nKey.settingsOtaChannelBeta),
          ]),
        ),
        SettingsInputRow(
          anchorKey: 'updates.feed_url',
          label: tr(L10nKey.settingsOtaFeedUrl),
          description: tr(L10nKey.settingsOtaRepoHint),
          controller: _feedUrlCtrl,
          focusNode: _feedUrlFocus,
          placeholder: tr(L10nKey.placeholderOwnerRepo),
          errorText: _feedUrlInvalid
              ? tr(L10nKey.settingsOtaInvalidFeedUrl)
              : null,
          onChanged: (_) {
            if (_feedUrlInvalid) setState(() => _feedUrlInvalid = false);
          },
          onSubmitted: () => unawaited(_saveFeedAndCheck()),
          bottomExtra: Align(
            alignment: AlignmentDirectional.centerEnd,
            child: _compactBtn(L10nKey.settingsAppearanceFontReset, () {
              setState(() {
                _feedUrlCtrl.text = _kDefaultRepoSlug;
                _feedUrlInvalid = false;
              });
              unawaited(
                ctrl.updateSettings(
                  s.copyWith(otaFeedUrl: _kDefaultRepoSlug),
                  quiet: true,
                ),
              );
            }),
          ),
        ),
      ],
    );
  }

  List<Widget> _buildStorageTab(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final tr = l10n.t;
    final health = ctrl.health;
    final stats = ctrl.storageStats;
    return [
      BistreSettingsSection(
        title: tr(L10nKey.settingsStorageExportImportTitle),
        subtitle: tr(L10nKey.settingsStorageExportImportHint),
        children: [
          BistreSettingRow(
            anchorKey: 'updates.export_chats',
            label: tr(L10nKey.settingsStorageChatsDataLabel),
            bottom: BistreActionBar(
              breakpoint: 520,
              secondary: [
                for (final fmt in ChatExportFormat.values)
                  _exportButton(
                    fmt.settingsKey,
                    'bistre-chat.${fmt.ext}',
                    fmt.filterKey,
                    '*.${fmt.ext}',
                    (p) => ctrl.exportCurrentThreadToFile(
                      p,
                      format: fmt.name,
                      notifySuccess: false,
                    ),
                    titleKey: L10nKey.settingsStorageExportCurrent,
                    enabled: ctrl.activeThread != null,
                  ),
                _exportButton(
                  L10nKey.settingsStorageExportAll,
                  'bistre-chats.zip',
                  L10nKey.fileFilterZip,
                  '*.zip',
                  (p) => ctrl.exportChatsZip(p, notifySuccess: false),
                ),
                _importButton(
                  L10nKey.settingsStorageImportChats,
                  L10nKey.fileFilterZip,
                  '*.zip;*.json',
                  (p) => p.toLowerCase().endsWith('.zip')
                      ? ctrl.importChatsZip(p)
                      : ctrl.importThreadsFromFile(p),
                ),
              ],
            ),
          ),
          BistreSettingRow(
            anchorKey: 'updates.export_settings',
            label: tr(L10nKey.settingsStorageSettingsDataLabel),
            bottom: BistreActionBar(
              breakpoint: 520,
              secondary: [
                _exportButton(
                  L10nKey.settingsStorageExportSettings,
                  'bistre-settings.json',
                  L10nKey.fileFilterJson,
                  '*.json',
                  (p) => ctrl.exportSettingsToFile(p, notifySuccess: false),
                ),
                _importButton(
                  L10nKey.settingsStorageImportSettings,
                  L10nKey.fileFilterJson,
                  '*.json',
                  ctrl.importSettingsFromFile,
                ),
              ],
            ),
          ),
        ],
      ),
      const SizedBox(height: BistreSpacing.s24),
      BistreSettingsSection(
        title: tr(L10nKey.settingsStorageSectionTitle),
        subtitle: tr(L10nKey.settingsEngineTelemetry),
        children: [
          BistreSettingRow(
            anchorKey: 'updates.data_dir',
            label: tr(L10nKey.settingsStorageDataDir),
            description: stats?.dataDir ?? '',
            trailing: _compactBtn(
              L10nKey.settingsStorageOpenFolder,
              () => unawaited(ctrl.openDataFolder()),
              icon: BistreUiIcon.folder,
              iconColor: theme.accentBrass,
            ),
            bottom: ctrl.isDevEnvironment
                ? Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: WaxSealBadge(
                      label: tr(L10nKey.settingsStorageDevBadge),
                      status: WaxSealStatus.warn,
                    ),
                  )
                : null,
          ),
          BistreSettingRow(
            anchorKey: 'updates.db_size',
            label: tr(L10nKey.settingsStorageDbSize),
            description: health != null
                ? tr(L10nKey.settingsEngineMetrics, {
                    'version': health.coreVersion,
                    'schema': health.schemaVersion,
                    'threads': health.threadCount,
                    'nodes': health.nodeCount,
                    'runs': health.activeRuns,
                  })
                : null,
            trailing: stats != null
                ? InkText(
                    l10n.fileSize(stats.dbSizeBytes),
                    role: InkTextRole.labelStrong,
                    color: theme.inkSecondary,
                  )
                : null,
            bottom: StorageDatabaseActions(
              controller: ctrl,
              onBackup: () => unawaited(
                _saveFileWithToast(
                  L10nKey.settingsStorageBackupDb,
                  'bistre-backup.sqlite3',
                  L10nKey.fileFilterDatabase,
                  '*.sqlite3',
                  (p) => ctrl.backupDatabaseTo(p, notifySuccess: false),
                  successToast: L10nKey.toastBackupSaved,
                ),
              ),
            ),
          ),
          if (ctrl.threads.isNotEmpty)
            BistreSettingRow(
              label: tr(L10nKey.settingsStorageDeleteAllChats),
              trailing: _confirmBtn(
                L10nKey.sidebarClearAll,
                L10nKey.sidebarClearAllConfirm,
                BistreUiIcon.trash,
                ctrl.clearAllThreads,
                {'count': ctrl.threads.length},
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
            ),
          ),
          BistreSettingRow(
            anchorKey: 'updates.erase_all',
            label: tr(L10nKey.settingsStorageEraseAll),
            description: tr(
              ctrl.dataWipePending
                  ? L10nKey.settingsStorageErasePending
                  : L10nKey.settingsStorageEraseHint,
            ),
            trailing: ctrl.dataWipePending
                ? _compactBtn(
                    L10nKey.settingsStorageEraseCancel,
                    () => unawaited(ctrl.cancelDataWipe()),
                  )
                : _confirmBtn(
                    L10nKey.settingsStorageEraseAction,
                    L10nKey.settingsStorageEraseConfirm,
                    BistreUiIcon.trash,
                    ctrl.requestDataWipe,
                  ),
          ),
          DiagnosticLogCard(controller: ctrl),
          StorageFileManagerRow(controller: ctrl),
        ],
      ),
    ];
  }

  static const String _kDefaultRepoSlug = 'baros4294/bistre';
}
