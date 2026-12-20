import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../../platform/file_transfer_host.dart';
import '../../../platform/power_guard_host.dart';
import '../../shell/controller/folio_controller.dart';
import 'diagnostic_log_card.dart';
import 'settings_helpers.dart';
import 'settings_rows.dart';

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

class _UpdatesStorageSettingsViewState
    extends State<UpdatesStorageSettingsView> {
  final ScrollController _scrollCtrl = ScrollController();
  final TextEditingController _feedUrlCtrl = TextEditingController();
  final FocusNode _feedUrlFocus = FocusNode();
  bool _showOtaDetails = false;
  bool _feedUrlInvalid = false;

  /// First click on Delete all chats asks; the second deletes.
  bool _confirmingDeleteAll = false,
      _confirmingResetSettings = false,
      _confirmingErase = false;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_syncFeedUrl);
    _syncFeedUrl();
    unawaited(widget.controller.ensureLibraryLoaded());
    unawaited(widget.controller.refreshStorageFiles());
  }

  @override
  void didUpdateWidget(covariant UpdatesStorageSettingsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.removeListener(_syncFeedUrl);
      widget.controller.addListener(_syncFeedUrl);
    }
    _syncFeedUrl();
  }

  void _syncFeedUrl() {
    if (_feedUrlFocus.hasFocus || isImeComposing(_feedUrlCtrl.value)) return;
    final desired = widget.controller.settings.otaFeedUrl.isEmpty
        ? _kDefaultRepoSlug
        : widget.controller.settings.otaFeedUrl;
    if (_feedUrlCtrl.text != desired) _feedUrlCtrl.text = desired;
  }

  @override
  void dispose() {
    widget.controller.removeListener(_syncFeedUrl);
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
    final label = sample.isVerifying
        ? l10n.t(L10nKey.settingsOtaVerifying, <String, Object?>{
            'version': sample.version,
          })
        : sample.totalBytes > 0
        ? l10n.t(L10nKey.settingsOtaDownloadingProgress, <String, Object?>{
            'version': sample.version,
            'percent':
                '${((sample.downloadedBytes * 100) ~/ sample.totalBytes).clamp(0, 100)}',
            'downloaded': UpdateDownloadProgress.formatBytes(
              sample.downloadedBytes,
            ),
            'total': UpdateDownloadProgress.formatBytes(sample.totalBytes),
          })
        : l10n.t(L10nKey.settingsOtaDownloadingBytes, <String, Object?>{
            'version': sample.version,
            'downloaded': UpdateDownloadProgress.formatBytes(
              sample.downloadedBytes,
            ),
          });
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
    required bool confirming,
    required String idleLabel,
    required String confirmLabel,
    required BistreUiIcon icon,
    required VoidCallback onAskConfirm,
    required VoidCallback onConfirmed,
  }) => EngravedButton(
    label: confirming ? confirmLabel : idleLabel,
    compact: true,
    leading: BistreIcon(
      icon,
      size: 13,
      color: confirming ? theme.statusErr : theme.inkMuted,
    ),
    onPressed: confirming ? onConfirmed : onAskConfirm,
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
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
          ? l10n.t(L10nKey.settingsOtaChecking)
          : l10n.t(L10nKey.settingsOtaCheckButton),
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
                ? l10n.t(L10nKey.settingsOtaStaging)
                : l10n.t(L10nKey.settingsOtaReinstall),
            compact: true,
            onPressed: ctrl.stagingUpdate
                ? null
                : () => unawaited(ctrl.reinstallCurrentVersion()),
          )
        : null;

    return ScrollEdgeFade(
      fadeColor: theme.bgCanvas,
      child: ListView(
        controller: _scrollCtrl,
        padding: settingsPagePadding(context, top: 22, bottom: 40),
        children: [
          // Section 1: Software & Data Updates (OTA)
          BistreSettingsSection(
            title: l10n.t(L10nKey.settingsOtaSectionTitle),
            subtitle: l10n.t(L10nKey.settingsOtaSectionSubtitle),
            children: [
              BistreSettingRow(
                label: l10n.t(L10nKey.settingsOtaCurrentVersion),
                description: installedVersion == null
                    ? null
                    : 'v$installedVersion',
                trailing: isUpToDate
                    ? BistreStatusNote(
                        label: l10n.t(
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
                                  if (reinstallButton != null) reinstallButton,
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
                  label: l10n.t(
                    L10nKey.settingsOtaStagedReady,
                    <String, Object?>{'version': pending},
                  ),
                  description: l10n.t(
                    BistrePowerGuardHost.isAndroid
                        ? L10nKey.settingsOtaInstallAndroidHint
                        : L10nKey.settingsOtaInstallDesktopHint,
                  ),
                  trailing: EngravedButton(
                    label: ctrl.installingUpdate
                        ? l10n.t(L10nKey.settingsOtaInstalling)
                        : l10n.t(L10nKey.settingsOtaInstall),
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
                              l10n.t(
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
                                color: theme.inkMuted,
                              ),
                            if (check.signatureVerified)
                              BistreStatusNote(
                                label: l10n.t(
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
                            l10n.t(L10nKey.settingsOtaActiveRunsNotice),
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
                                label: l10n.t(L10nKey.settingsOtaDownloadStage),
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
                    liveRegion: false,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        InkText(
                          l10n.t(L10nKey.settingsOtaCheckErrorTitle),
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
                          label: l10n.t(L10nKey.settingsOtaTechnicalDetails),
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
                label: l10n.t(L10nKey.settingsOtaAutoCheck),
                value: s.otaAutoCheck,
                reduceMotionOverride: ctrl.reduceMotionOverride,
                onChanged: (v) =>
                    unawaited(ctrl.updateSettings(s.copyWith(otaAutoCheck: v))),
              ),
              SettingsDropdownRow<String>(
                dropdownKey: const ValueKey<String>(
                  'updates_ota_channel_dropdown',
                ),
                label: l10n.t(L10nKey.settingsOtaChannel),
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
                label: l10n.t(L10nKey.settingsOtaFeedUrl),
                description: l10n.t(L10nKey.settingsOtaRepoHint),
                controller: _feedUrlCtrl,
                focusNode: _feedUrlFocus,
                placeholder: l10n.t(L10nKey.placeholderOwnerRepo),
                errorText: _feedUrlInvalid
                    ? l10n.t(L10nKey.settingsOtaInvalidFeedUrl)
                    : null,
                onChanged: (_) {
                  if (_feedUrlInvalid) setState(() => _feedUrlInvalid = false);
                },
                onSubmitted: () => unawaited(_saveFeedAndCheck()),
                bottomExtra: Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: EngravedButton(
                    label: l10n.t(L10nKey.settingsAppearanceFontReset),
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
          const SizedBox(height: BistreSpacing.s24),

          // Section 2: Export & Import (Chats + Settings)
          BistreSettingsSection(
            title: l10n.t(L10nKey.settingsStorageExportImportTitle),
            subtitle: l10n.t(L10nKey.settingsStorageExportImportHint),
            children: [
              BistreSettingRow(
                label: l10n.t(L10nKey.settingsStorageChatsDataLabel),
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
                      EngravedButton(
                        label: l10n.t(key),
                        compact: true,
                        onPressed: ctrl.activeThread == null
                            ? null
                            : () => unawaited(
                                _saveFileWithToast(
                                  L10nKey.settingsStorageExportCurrent,
                                  'bistre-chat.$ext',
                                  L10nKey.fileFilterJson,
                                  '*.$ext',
                                  (p) => ctrl.exportCurrentThreadToFile(
                                    p,
                                    format: fmt,
                                    notifySuccess: false,
                                  ),
                                ),
                              ),
                      ),
                    EngravedButton(
                      label: l10n.t(L10nKey.settingsStorageExportAll),
                      compact: true,
                      onPressed: () => unawaited(
                        _saveFileWithToast(
                          L10nKey.settingsStorageExportAll,
                          'bistre-chats.zip',
                          L10nKey.fileFilterZip,
                          '*.zip',
                          (p) => ctrl.exportChatsZip(p, notifySuccess: false),
                        ),
                      ),
                    ),
                    EngravedButton(
                      label: l10n.t(L10nKey.settingsStorageImportChats),
                      compact: true,
                      onPressed: () => unawaited(
                        _pickAndImport(
                          L10nKey.settingsStorageImportChats,
                          L10nKey.fileFilterZip,
                          '*.zip;*.json',
                          (p) => p.toLowerCase().endsWith('.zip')
                              ? ctrl.importChatsZip(p)
                              : ctrl.importThreadsFromFile(p),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              BistreSettingRow(
                label: l10n.t(L10nKey.settingsStorageSettingsDataLabel),
                bottom: BistreActionBar(
                  breakpoint: 520,
                  secondary: [
                    EngravedButton(
                      label: l10n.t(L10nKey.settingsStorageExportSettings),
                      compact: true,
                      onPressed: () => unawaited(
                        _saveFileWithToast(
                          L10nKey.settingsStorageExportSettings,
                          'bistre-settings.json',
                          L10nKey.fileFilterJson,
                          '*.json',
                          (p) => ctrl.exportSettingsToFile(
                            p,
                            notifySuccess: false,
                          ),
                        ),
                      ),
                    ),
                    EngravedButton(
                      label: l10n.t(L10nKey.settingsStorageImportSettings),
                      compact: true,
                      onPressed: () => unawaited(
                        _pickAndImport(
                          L10nKey.settingsStorageImportSettings,
                          L10nKey.fileFilterJson,
                          '*.json',
                          ctrl.importSettingsFromFile,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: BistreSpacing.s24),

          // Section 3: Local Storage, Backups & File Manager
          BistreSettingsSection(
            title: l10n.t(L10nKey.settingsStorageSectionTitle),
            subtitle: l10n.t(L10nKey.settingsEngineTelemetry),
            children: [
              BistreSettingRow(
                label: l10n.t(L10nKey.settingsStorageDataDir),
                description: stats?.dataDir ?? '',
                trailing: EngravedButton(
                  label: l10n.t(L10nKey.settingsStorageOpenFolder),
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
                          label: l10n.t(L10nKey.settingsStorageDevBadge),
                          status: WaxSealStatus.warn,
                        ),
                      )
                    : null,
              ),
              BistreSettingRow(
                label: l10n.t(L10nKey.settingsStorageDbSize),
                description: health != null
                    ? l10n.t(L10nKey.settingsEngineMetrics, <String, Object?>{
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
                bottom: BistreActionBar(
                  breakpoint: 520,
                  secondary: [
                    EngravedButton(
                      label: l10n.t(L10nKey.settingsStorageBackupDb),
                      compact: true,
                      onPressed: () => unawaited(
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
                    EngravedButton(
                      label: l10n.t(L10nKey.settingsStorageCleanUnused),
                      compact: true,
                      onPressed: () =>
                          unawaited(ctrl.cleanUnusedStorageFiles()),
                    ),
                  ],
                ),
              ),
              // Delete every chat: out of the everyday sidebar; the first click asks on the
              // same button, the second deletes.
              if (ctrl.threads.isNotEmpty)
                BistreSettingRow(
                  label: l10n.t(L10nKey.settingsStorageDeleteAllChats),
                  trailing: _confirmButton(
                    theme,
                    confirming: _confirmingDeleteAll,
                    idleLabel: l10n.t(L10nKey.sidebarClearAll),
                    confirmLabel: l10n.t(
                      L10nKey.sidebarClearAllConfirm,
                      <String, Object?>{'count': ctrl.threads.length},
                    ),
                    icon: BistreUiIcon.trash,
                    onAskConfirm: () =>
                        setState(() => _confirmingDeleteAll = true),
                    onConfirmed: () {
                      setState(() => _confirmingDeleteAll = false);
                      unawaited(ctrl.clearAllThreads());
                    },
                  ),
                ),
              // Reset user settings immediately (keeps chats and provider API keys).
              BistreSettingRow(
                label: l10n.t(L10nKey.settingsStorageResetSettings),
                description: l10n.t(L10nKey.settingsStorageResetSettingsHint),
                trailing: _confirmButton(
                  theme,
                  confirming: _confirmingResetSettings,
                  idleLabel: l10n.t(L10nKey.settingsStorageResetSettingsAction),
                  confirmLabel: l10n.t(
                    L10nKey.settingsStorageResetSettingsConfirm,
                  ),
                  icon: BistreUiIcon.refresh,
                  onAskConfirm: () =>
                      setState(() => _confirmingResetSettings = true),
                  onConfirmed: () {
                    setState(() => _confirmingResetSettings = false);
                    unawaited(ctrl.resetUserSettings());
                  },
                ),
              ),
              // Erase everything: marked now, done when Bistre next starts (an open
              // database cannot be erased); two presses, and it can be withdrawn until then.
              BistreSettingRow(
                label: l10n.t(L10nKey.settingsStorageEraseAll),
                description: l10n.t(
                  ctrl.dataWipePending
                      ? L10nKey.settingsStorageErasePending
                      : L10nKey.settingsStorageEraseHint,
                ),
                trailing: ctrl.dataWipePending
                    ? EngravedButton(
                        label: l10n.t(L10nKey.settingsStorageEraseCancel),
                        compact: true,
                        onPressed: () => unawaited(ctrl.cancelDataWipe()),
                      )
                    : _confirmButton(
                        theme,
                        confirming: _confirmingErase,
                        idleLabel: l10n.t(L10nKey.settingsStorageEraseAction),
                        confirmLabel: l10n.t(
                          L10nKey.settingsStorageEraseConfirm,
                        ),
                        icon: BistreUiIcon.trash,
                        onAskConfirm: () =>
                            setState(() => _confirmingErase = true),
                        onConfirmed: () {
                          setState(() => _confirmingErase = false);
                          unawaited(ctrl.requestDataWipe());
                        },
                      ),
              ),
              DiagnosticLogCard(controller: ctrl),
              BistreSettingRow(
                label: l10n.t(L10nKey.settingsStorageFileManagerTitle),
                trailing: EngravedButton(
                  label: l10n.t(L10nKey.settingsStorageRefreshFiles),
                  compact: true,
                  onPressed: () => unawaited(ctrl.refreshStorageFiles()),
                ),
                bottom: ctrl.storageFiles.isEmpty
                    ? InkText(
                        l10n.t(L10nKey.settingsStorageFilesEmpty),
                        role: InkTextRole.captionMeta,
                        color: theme.inkMuted,
                      )
                    : SizedBox(
                        height:
                            (ctrl.storageFiles.length *
                                    42.0 *
                                    textScaleOf(context))
                                .clamp(44.0, 220.0),
                        child: ScrollEdgeFade(
                          fadeColor: theme.bgElevated,
                          child: ListView.builder(
                            itemCount: ctrl.storageFiles.length,
                            itemBuilder: (_, idx) {
                              final f = ctrl.storageFiles[idx];
                              return Padding(
                                padding: const EdgeInsetsDirectional.only(
                                  bottom: 4,
                                ),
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
                                        BistreIconButton(
                                          icon: BistreUiIcon.trash,
                                          size: 12,
                                          dimension: 28,
                                          semanticsLabel: l10n.t(
                                            L10nKey.settingsStorageDeleteFile,
                                          ),
                                          onPressed: () => unawaited(
                                            ctrl.deleteStorageFile(f.relPath),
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
              ),
            ],
          ),
        ],
      ),
    );
  }

  static const String _kDefaultRepoSlug = 'baros4294/bistre';
}
