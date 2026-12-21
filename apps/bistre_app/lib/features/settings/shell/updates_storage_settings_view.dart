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

enum _StorageConfirm { deleteAll, resetSettings, erase }

class _UpdatesStorageSettingsViewState extends State<UpdatesStorageSettingsView>
    with SettingsSubTabMixin<UpdatesStorageSettingsView, UpdatesSubTab> {
  final ScrollController _scrollCtrl = ScrollController();
  final TextEditingController _feedUrlCtrl = TextEditingController();
  final FocusNode _feedUrlFocus = FocusNode();
  String _syncedFeedUrl = '';
  bool _showOtaDetails = false;
  bool _feedUrlInvalid = false;

  /// First click on a destructive action asks; the second executes it.
  _StorageConfirm? _confirmTarget;

  @override
  FolioController get subTabController => widget.controller;
  @override
  ScrollController get subTabScroll => _scrollCtrl;
  @override
  UpdatesSubTab get initialSubTab => UpdatesSubTab.updates;
  @override
  UpdatesSubTab? resolveSubTab({String? sectionKey, String? anchorKey}) =>
      resolveUpdatesSubTab(sectionKey: sectionKey, anchorKey: anchorKey);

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
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.removeListener(_onControllerChanged);
      widget.controller.addListener(_onControllerChanged);
      _syncFeedUrl(force: true);
    } else {
      _syncFeedUrl();
    }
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
    disposeNotifiers(<ChangeNotifier>[
      _scrollCtrl,
      _feedUrlCtrl,
      _feedUrlFocus,
    ]);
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

  Future<void> _pickAndImport(
    L10nKey titleKey,
    L10nKey filterKey,
    String filterSpec,
    Future<void> Function(String path) onPicked,
  ) async {
    final l10n = BistreLocalizations.of(context);
    final chosen = await BistreDesktopHost.pickLocalFile(
      title: l10n.t(titleKey),
      filterLabel: l10n.t(filterKey),
      filterSpec: filterSpec,
    );
    if (chosen != null && chosen.isNotEmpty) await onPicked(chosen);
  }

  Widget _buildOtaProgressPanel(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
    UpdateDownloadProgress? progress,
    EngineUpdateCheck? check,
  ) {
    final sample =
        progress ??
        UpdateDownloadProgress(
          version: check?.latestVersion ?? ctrl.health?.coreVersion ?? '',
          downloadedBytes: 0,
          totalBytes: check?.downloadSizeBytes ?? 0,
          phase: 'downloading',
        );
    final label = UpdateTopBanner.progressLabel(l10n, sample);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkText(
          label,
          role: InkTextRole.captionMeta,
          color: theme.inkSecondary,
        ),
        const SizedBox(height: 6),
        FolioProgressBar(
          progress: sample.isVerifying ? -1 : (sample.fraction ?? -1),
          reduceMotionOverride: ctrl.settings.reduceMotionOverride,
        ),
      ],
    );
  }

  Widget _confirmButton(
    BistreThemeData theme, {
    required _StorageConfirm target,
    required String idleLabel,
    required String confirmLabel,
    required BistreUiIcon icon,
    required Future<Object?> Function() onConfirmed,
  }) {
    final confirming = _confirmTarget == target;
    return EngravedButton(
      label: confirming ? confirmLabel : idleLabel,
      compact: true,
      leading: BistreIcon(
        icon,
        size: 13,
        color: confirming ? theme.statusErr : theme.inkMuted,
      ),
      onPressed: () {
        if (confirming) {
          setState(() => _confirmTarget = null);
          unawaited(onConfirmed());
        } else {
          setState(() => _confirmTarget = target);
        }
      },
    );
  }

  Widget _exportButton(
    BistreLocalizationController l10n,
    L10nKey labelKey,
    String defaultName,
    L10nKey filterKey,
    String filterSpec,
    Future<bool> Function(String path) writeToPath, {
    L10nKey? titleKey,
    L10nKey successToast = L10nKey.toastExported,
    bool enabled = true,
  }) => EngravedButton(
    label: l10n.t(labelKey),
    compact: true,
    onPressed: !enabled
        ? null
        : () => unawaited(
            _saveFileWithToast(
              titleKey ?? labelKey,
              defaultName,
              filterKey,
              filterSpec,
              writeToPath,
              successToast: successToast,
            ),
          ),
  );

  Widget _importButton(
    BistreLocalizationController l10n,
    L10nKey labelKey,
    L10nKey filterKey,
    String filterSpec,
    Future<void> Function(String path) onPicked,
  ) => EngravedButton(
    label: l10n.t(labelKey),
    compact: true,
    onPressed: () =>
        unawaited(_pickAndImport(labelKey, filterKey, filterSpec, onPicked)),
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final tr = l10n.t;
    final ctrl = widget.controller;
    final s = ctrl.settings;
    final health = ctrl.health;
    final stats = ctrl.storageStats;
    final check = ctrl.updateCheck;
    final installedVersion = health?.coreVersion;
    final isUpToDate = check != null && !check.updateAvailable;
    final canReinstall =
        isUpToDate &&
        check.latestVersion == check.currentVersion &&
        ctrl.pendingUpdateVersion == null;
    final checkIsPrimary =
        !(check != null && check.updateAvailable) &&
        ctrl.pendingUpdateVersion == null;
    final checkButton = EngravedButton(
      label: ctrl.checkingUpdates
          ? tr(L10nKey.settingsOtaChecking)
          : tr(L10nKey.settingsOtaCheckButton),
      primary: checkIsPrimary,
      compact: true,
      leading: BistreIcon(
        BistreUiIcon.download,
        size: 13,
        color: checkIsPrimary ? theme.onAccentWax : theme.inkSecondary,
      ),
      onPressed: ctrl.checkingUpdates
          ? null
          : () => unawaited(_saveFeedAndCheck()),
    );
    final reinstallButton = canReinstall
        ? EngravedButton(
            label: ctrl.stagingUpdate
                ? tr(L10nKey.settingsOtaStaging)
                : tr(L10nKey.settingsOtaReinstall),
            compact: true,
            onPressed: ctrl.stagingUpdate
                ? null
                : () => unawaited(ctrl.reinstallCurrentVersion()),
          )
        : null;

    final body = ScrollEdgeFade(
      fadeColor: theme.bgCanvas,
      child: ListView(
        controller: _scrollCtrl,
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
          if (subTab == UpdatesSubTab.updates) ...[
            // Section 1: Software & Data Updates (OTA)
            BistreSettingsSection(
              title: tr(L10nKey.settingsOtaSectionTitle),
              subtitle: tr(L10nKey.settingsOtaSectionSubtitle),
              children: [
                BistreSettingRow(
                  anchorKey: 'updates.current_version',
                  label: tr(L10nKey.settingsOtaCurrentVersion),
                  description: installedVersion == null
                      ? null
                      : 'v$installedVersion',
                  trailing: isUpToDate
                      ? BistreStatusNote(
                          label: tr(
                            L10nKey.settingsOtaUpToDate,
                            <String, Object?>{'version': check.currentVersion},
                          ),
                        )
                      : checkButton,
                  bottom: isUpToDate
                      ? ValueListenableBuilder<UpdateDownloadProgress?>(
                          valueListenable: ctrl.updateDownloadProgress,
                          builder: (context, progress, _) {
                            final activeDownload =
                                ctrl.stagingUpdate || progress != null;
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                BistreActionBar(
                                  primary: checkButton,
                                  secondary: [
                                    if (reinstallButton != null)
                                      reinstallButton,
                                  ],
                                ),
                                if (activeDownload) ...[
                                  const SizedBox(height: 10),
                                  _buildOtaProgressPanel(
                                    theme,
                                    l10n,
                                    ctrl,
                                    progress,
                                    check,
                                  ),
                                ],
                              ],
                            );
                          },
                        )
                      : null,
                ),
                if (ctrl.pendingUpdateVersion case final pending?)
                  BistreSettingRow(
                    label: tr(L10nKey.settingsOtaStagedReady, <String, Object?>{
                      'version': pending,
                    }),
                    description: tr(
                      BistrePowerGuardHost.isAndroid
                          ? L10nKey.settingsOtaInstallAndroidHint
                          : L10nKey.settingsOtaInstallDesktopHint,
                    ),
                    trailing: EngravedButton(
                      label: ctrl.installingUpdate
                          ? tr(L10nKey.settingsOtaInstalling)
                          : tr(L10nKey.settingsOtaInstall),
                      primary: true,
                      compact: true,
                      onPressed: ctrl.installingUpdate || ctrl.hasAnyActiveRun
                          ? null
                          : () => unawaited(ctrl.installUpdate()),
                    ),
                  ),
                if (check != null &&
                    check.updateAvailable &&
                    ctrl.pendingUpdateVersion != check.latestVersion)
                  ColoredBox(
                    color: theme.bgSurface.withValues(alpha: 0.45),
                    child: Padding(
                      padding: const EdgeInsetsDirectional.all(
                        BistreSpacing.s16,
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Wrap(
                            spacing: 8,
                            runSpacing: 6,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              InkText(
                                tr(
                                  L10nKey.settingsOtaUpdateAvailable,
                                  <String, Object?>{
                                    'version': check.latestVersion,
                                  },
                                ),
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
                                  label: tr(
                                    L10nKey.settingsOtaSignatureVerified,
                                  ),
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
                          if (ctrl.hasAnyActiveRun ||
                              check.activeRunsBlocking) ...[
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
                            builder: (context, progress, _) {
                              if (!ctrl.stagingUpdate && progress == null) {
                                return EngravedButton(
                                  label: tr(L10nKey.settingsOtaDownloadStage),
                                  primary: true,
                                  compact: true,
                                  onPressed: () =>
                                      unawaited(ctrl.stageAvailableUpdate()),
                                );
                              }
                              return _buildOtaProgressPanel(
                                theme,
                                l10n,
                                ctrl,
                                progress,
                                check,
                              );
                            },
                          ),
                        ],
                      ),
                    ),
                  ),
                if (ctrl.lastOtaDiagnostic case final otaDiag?)
                  Padding(
                    padding: const EdgeInsetsDirectional.fromSTEB(
                      BistreSpacing.s16,
                      0,
                      BistreSpacing.s16,
                      BistreSpacing.s12,
                    ),
                    child: SettingsNoticeBox(
                      isError: true,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          InkText(
                            tr(L10nKey.settingsOtaCheckErrorTitle),
                            role: InkTextRole.labelStrong,
                            color: theme.statusErr,
                          ),
                          const SizedBox(height: 4),
                          InkText(
                            l10n.tRawKey(otaDiag),
                            role: InkTextRole.bodyCompact,
                            color: theme.inkSecondary,
                          ),
                          const SizedBox(height: 6),
                          EngravedButton(
                            label: tr(L10nKey.settingsOtaTechnicalDetails),
                            compact: true,
                            leading: BistreIcon(
                              _showOtaDetails
                                  ? BistreUiIcon.chevronUp
                                  : BistreUiIcon.chevronDown,
                              size: 12,
                              color: theme.inkSecondary,
                            ),
                            onPressed: () => setState(
                              () => _showOtaDetails = !_showOtaDetails,
                            ),
                          ),
                          if (_showOtaDetails) ...[
                            const SizedBox(height: 6),
                            InkText(
                              [otaDiag, ?ctrl.lastOtaDetail].join(': '),
                              role: InkTextRole.codeBlock,
                              color: theme.inkMuted,
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                SettingsToggleRow(
                  anchorKey: 'updates.auto_check',
                  label: tr(L10nKey.settingsOtaAutoCheck),
                  value: s.otaAutoCheck,
                  reduceMotionOverride: ctrl.reduceMotionOverride,
                  onChanged: (v) => unawaited(
                    ctrl.updateSettings(s.copyWith(otaAutoCheck: v)),
                  ),
                ),
                SettingsDropdownRow<String>(
                  anchorKey: 'updates.channel',
                  dropdownKey: const ValueKey<String>(
                    'updates_ota_channel_dropdown',
                  ),
                  label: tr(L10nKey.settingsOtaChannel),
                  selected: s.otaChannel,
                  onSelected: (v) =>
                      unawaited(ctrl.updateSettings(s.copyWith(otaChannel: v))),
                  options: settingsDropdownOptions<String>(
                    l10n,
                    const <(String, L10nKey)>[
                      ('stable', L10nKey.settingsOtaChannelStable),
                      ('beta', L10nKey.settingsOtaChannelBeta),
                    ],
                  ),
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
                    if (_feedUrlInvalid)
                      setState(() => _feedUrlInvalid = false);
                  },
                  onSubmitted: () => unawaited(_saveFeedAndCheck()),
                  bottomExtra: Align(
                    alignment: AlignmentDirectional.centerEnd,
                    child: EngravedButton(
                      label: tr(L10nKey.settingsAppearanceFontReset),
                      compact: true,
                      onPressed: () {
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
                      },
                    ),
                  ),
                ),
              ],
            ),
          ],
          if (subTab == UpdatesSubTab.storage) ...[
            // Section 2: Export & Import (Chats + Settings)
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
                      for (final (key, fmt, ext) in const [
                        (
                          L10nKey.settingsStorageExportCurrentMd,
                          'markdown',
                          'md',
                        ),
                        (
                          L10nKey.settingsStorageExportCurrentJson,
                          'json',
                          'json',
                        ),
                      ])
                        _exportButton(
                          l10n,
                          key,
                          'bistre-chat.$ext',
                          L10nKey.fileFilterJson,
                          '*.$ext',
                          (p) => ctrl.exportCurrentThreadToFile(
                            p,
                            format: fmt,
                            notifySuccess: false,
                          ),
                          titleKey: L10nKey.settingsStorageExportCurrent,
                          enabled: ctrl.activeThread != null,
                        ),
                      _exportButton(
                        l10n,
                        L10nKey.settingsStorageExportAll,
                        'bistre-chats.zip',
                        L10nKey.fileFilterZip,
                        '*.zip',
                        (p) => ctrl.exportChatsZip(p, notifySuccess: false),
                      ),
                      _importButton(
                        l10n,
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
                        l10n,
                        L10nKey.settingsStorageExportSettings,
                        'bistre-settings.json',
                        L10nKey.fileFilterJson,
                        '*.json',
                        (p) =>
                            ctrl.exportSettingsToFile(p, notifySuccess: false),
                      ),
                      _importButton(
                        l10n,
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

            // Section 3: Local Storage, Backups & File Manager
            BistreSettingsSection(
              title: tr(L10nKey.settingsStorageSectionTitle),
              subtitle: tr(L10nKey.settingsEngineTelemetry),
              children: [
                BistreSettingRow(
                  anchorKey: 'updates.data_dir',
                  label: tr(L10nKey.settingsStorageDataDir),
                  description: stats?.dataDir ?? '',
                  trailing: EngravedButton(
                    label: tr(L10nKey.settingsStorageOpenFolder),
                    compact: true,
                    leading: BistreIcon(
                      BistreUiIcon.folder,
                      size: 13,
                      color: theme.accentBrass,
                    ),
                    onPressed: () => unawaited(ctrl.openDataFolder()),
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
                      ? tr(L10nKey.settingsEngineMetrics, <String, Object?>{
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
                    trailing: _confirmButton(
                      theme,
                      target: _StorageConfirm.deleteAll,
                      idleLabel: tr(L10nKey.sidebarClearAll),
                      confirmLabel: tr(L10nKey.sidebarClearAllConfirm, {
                        'count': ctrl.threads.length,
                      }),
                      icon: BistreUiIcon.trash,
                      onConfirmed: ctrl.clearAllThreads,
                    ),
                  ),
                BistreSettingRow(
                  anchorKey: 'updates.reset_settings',
                  label: tr(L10nKey.settingsStorageResetSettings),
                  description: tr(L10nKey.settingsStorageResetSettingsHint),
                  trailing: _confirmButton(
                    theme,
                    target: _StorageConfirm.resetSettings,
                    idleLabel: tr(L10nKey.settingsStorageResetSettingsAction),
                    confirmLabel: tr(
                      L10nKey.settingsStorageResetSettingsConfirm,
                    ),
                    icon: BistreUiIcon.refresh,
                    onConfirmed: ctrl.resetUserSettings,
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
                      ? EngravedButton(
                          label: tr(L10nKey.settingsStorageEraseCancel),
                          compact: true,
                          onPressed: () => unawaited(ctrl.cancelDataWipe()),
                        )
                      : _confirmButton(
                          theme,
                          target: _StorageConfirm.erase,
                          idleLabel: tr(L10nKey.settingsStorageEraseAction),
                          confirmLabel: tr(L10nKey.settingsStorageEraseConfirm),
                          icon: BistreUiIcon.trash,
                          onConfirmed: ctrl.requestDataWipe,
                        ),
                ),
                DiagnosticLogCard(controller: ctrl),
                StorageFileManagerRow(controller: ctrl),
              ],
            ),
          ],
          if (subTab == UpdatesSubTab.sync)
            SnapshotSyncSection(controller: ctrl),
        ],
      ),
    );
    return SettingsScrollAnchorHost(controller: _scrollCtrl, child: body);
  }

  static const String _kDefaultRepoSlug = 'baros4294/bistre';
}
