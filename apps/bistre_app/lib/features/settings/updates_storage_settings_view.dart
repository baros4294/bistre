import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../app/shell_notifiers.dart';
import '../../bridge/bistre_engine.dart';
import '../../design/bistre_controls.dart';
import '../../design/bistre_dropdown.dart';
import '../../design/bistre_icons.dart';
import '../../design/bistre_motion_widgets.dart';
import '../../design/bistre_theme.dart';
import '../../design/ink_primitives.dart';
import '../../design/smooth_scroll.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../../platform/desktop_host.dart';
import '../../platform/file_transfer_host.dart';
import '../../platform/power_guard_host.dart';
import '../shell/folio_controller.dart';
import 'diagnostic_log_card.dart';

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
  final TextEditingController _feedUrlCtrl = TextEditingController();
  final FocusNode _feedUrlFocus = FocusNode();
  bool _showOtaDetails = false;

  /// First click on Delete all chats asks; the second deletes.
  bool _confirmingDeleteAll = false;
  bool _confirmingResetSettings = false;
  bool _confirmingErase = false;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_syncFeedUrl);
    _syncFeedUrl();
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
    if (_feedUrlFocus.hasFocus || _feedUrlCtrl.value.composing.isValid) return;
    final desired = widget.controller.settings.otaFeedUrl.isEmpty
        ? _kDefaultRepoSlug
        : widget.controller.settings.otaFeedUrl;
    if (_feedUrlCtrl.text != desired) {
      _feedUrlCtrl.text = desired;
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_syncFeedUrl);
    _feedUrlCtrl.dispose();
    _feedUrlFocus.dispose();
    super.dispose();
  }

  Future<void> _saveFeedAndCheck() async {
    final ctrl = widget.controller;
    final url = _feedUrlCtrl.text.trim();
    if (url != ctrl.settings.otaFeedUrl) {
      await ctrl.updateSettings(
        ctrl.settings.copyWith(otaFeedUrl: url),
        quiet: true,
      );
    }
    await ctrl.checkForUpdates(feedUrlOverride: url.isNotEmpty ? url : null);
  }

  Future<void> _backupDatabase() async {
    final l10n = BistreLocalizations.of(context);
    final outcome = await BistreFileTransferHost.saveFileWith(
      title: l10n.t(L10nKey.settingsStorageBackupDb),
      defaultName: 'bistre-backup.sqlite3',
      filterLabel: l10n.t(L10nKey.fileFilterDatabase),
      filterSpec: '*.sqlite3',
      writeToPath: (path) =>
          widget.controller.backupDatabaseTo(path, notifySuccess: false),
    );
    if (outcome == SaveFileResult.saved) {
      widget.controller.showToast(L10nKey.toastBackupSaved);
    } else if (outcome == SaveFileResult.commitFailed) {
      widget.controller.showToast(
        L10nKey.diagStorageIoError,
        tone: ToastTone.error,
      );
    }
  }

  Future<void> _exportCurrentChat(String format) async {
    final l10n = BistreLocalizations.of(context);
    final ext = format == 'markdown' ? 'md' : 'json';
    final outcome = await BistreFileTransferHost.saveFileWith(
      title: l10n.t(L10nKey.settingsStorageExportCurrent),
      defaultName: 'bistre-chat.$ext',
      filterLabel: l10n.t(L10nKey.fileFilterJson),
      filterSpec: '*.$ext',
      writeToPath: (path) => widget.controller.exportCurrentThreadToFile(
        path,
        format: format,
        notifySuccess: false,
      ),
    );
    if (outcome == SaveFileResult.saved) {
      widget.controller.showToast(L10nKey.toastExported);
    } else if (outcome == SaveFileResult.commitFailed) {
      widget.controller.showToast(
        L10nKey.diagStorageIoError,
        tone: ToastTone.error,
      );
    }
  }

  Future<void> _exportAllChats() async {
    final l10n = BistreLocalizations.of(context);
    // Every chat with the files its messages carry, as one zip import reads back.
    final outcome = await BistreFileTransferHost.saveFileWith(
      title: l10n.t(L10nKey.settingsStorageExportAll),
      defaultName: 'bistre-chats.zip',
      filterLabel: l10n.t(L10nKey.fileFilterZip),
      filterSpec: '*.zip',
      writeToPath: (path) =>
          widget.controller.exportChatsZip(path, notifySuccess: false),
    );
    if (outcome == SaveFileResult.saved) {
      widget.controller.showToast(L10nKey.toastExported);
    } else if (outcome == SaveFileResult.commitFailed) {
      widget.controller.showToast(
        L10nKey.diagStorageIoError,
        tone: ToastTone.error,
      );
    }
  }

  Future<void> _importChats() async {
    final l10n = BistreLocalizations.of(context);
    final chosen = await BistreDesktopHost.pickLocalFile(
      title: l10n.t(L10nKey.settingsStorageImportChats),
      filterLabel: l10n.t(L10nKey.fileFilterZip),
      filterSpec: '*.zip;*.json',
    );
    if (chosen == null || chosen.isEmpty) return;
    if (chosen.toLowerCase().endsWith('.zip')) {
      await widget.controller.importChatsZip(chosen);
    } else {
      await widget.controller.importThreadsFromFile(chosen);
    }
  }

  Future<void> _exportSettings() async {
    final l10n = BistreLocalizations.of(context);
    final outcome = await BistreFileTransferHost.saveFileWith(
      title: l10n.t(L10nKey.settingsStorageExportSettings),
      defaultName: 'bistre-settings.json',
      filterLabel: l10n.t(L10nKey.fileFilterJson),
      filterSpec: '*.json',
      writeToPath: (path) =>
          widget.controller.exportSettingsToFile(path, notifySuccess: false),
    );
    if (outcome == SaveFileResult.saved) {
      widget.controller.showToast(L10nKey.toastExported);
    } else if (outcome == SaveFileResult.commitFailed) {
      widget.controller.showToast(
        L10nKey.diagStorageIoError,
        tone: ToastTone.error,
      );
    }
  }

  Future<void> _importSettings() async {
    final l10n = BistreLocalizations.of(context);
    final chosen = await BistreDesktopHost.pickLocalFile(
      title: l10n.t(L10nKey.settingsStorageImportSettings),
      filterLabel: l10n.t(L10nKey.fileFilterJson),
      filterSpec: '*.json',
    );
    if (chosen == null || chosen.isEmpty) return;
    await widget.controller.importSettingsFromFile(chosen);
  }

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

    return SmoothScrollable(
      builder: (_, scroll) => SingleChildScrollView(
        controller: scroll,
        padding: settingsPagePadding(context, top: 22, bottom: 40),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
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
                  trailing: Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      if (check != null && !check.updateAvailable) ...[
                        WaxSealBadge(
                          label: l10n.t(
                            L10nKey.settingsOtaUpToDate,
                            <String, Object?>{'version': check.currentVersion},
                          ),
                        ),
                        if (check.latestVersion == check.currentVersion &&
                            ctrl.pendingUpdateVersion == null)
                          EngravedButton(
                            label: ctrl.stagingUpdate
                                ? l10n.t(L10nKey.settingsOtaStaging)
                                : l10n.t(L10nKey.settingsOtaReinstall),
                            compact: true,
                            onPressed: ctrl.stagingUpdate
                                ? null
                                : () =>
                                      unawaited(ctrl.reinstallCurrentVersion()),
                          ),
                      ],
                      // Drop to secondary when Download/Install is shown so one primary CTA leads.
                      EngravedButton(
                        label: ctrl.checkingUpdates
                            ? l10n.t(L10nKey.settingsOtaChecking)
                            : l10n.t(L10nKey.settingsOtaCheckButton),
                        primary:
                            !(check != null && check.updateAvailable) &&
                            ctrl.pendingUpdateVersion == null,
                        compact: true,
                        leading: BistreIcon(
                          BistreUiIcon.download,
                          size: 13,
                          color:
                              !(check != null && check.updateAvailable) &&
                                  ctrl.pendingUpdateVersion == null
                              ? theme.onAccentWax
                              : theme.inkSecondary,
                        ),
                        onPressed: ctrl.checkingUpdates
                            ? null
                            : () => unawaited(_saveFeedAndCheck()),
                      ),
                    ],
                  ),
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
                if (check != null && check.updateAvailable)
                  Padding(
                    padding: const EdgeInsetsDirectional.all(BistreSpacing.s16),
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: theme.bgSurface,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: theme.accentBrass.withValues(alpha: 0.45),
                        ),
                      ),
                      child: Padding(
                        padding: const EdgeInsetsDirectional.all(14),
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
                                  WaxSealBadge(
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
                            if (ctrl.pendingUpdateVersion !=
                                check.latestVersion) ...[
                              const SizedBox(height: 10),
                              ValueListenableBuilder<UpdateDownloadProgress?>(
                                valueListenable: ctrl.updateDownloadProgress,
                                builder: (context, progress, _) {
                                  if (!ctrl.stagingUpdate && progress == null) {
                                    return EngravedButton(
                                      label: l10n.t(
                                        L10nKey.settingsOtaDownloadStage,
                                      ),
                                      primary: true,
                                      compact: true,
                                      onPressed: () => unawaited(
                                        ctrl.stageAvailableUpdate(),
                                      ),
                                    );
                                  }
                                  final sample =
                                      progress ??
                                      UpdateDownloadProgress(
                                        version: check.latestVersion,
                                        downloadedBytes: 0,
                                        totalBytes: check.downloadSizeBytes,
                                        phase: 'downloading',
                                      );
                                  final label = sample.isVerifying
                                      ? l10n.t(
                                          L10nKey.settingsOtaVerifying,
                                          <String, Object?>{
                                            'version': sample.version,
                                          },
                                        )
                                      : sample.totalBytes > 0
                                      ? l10n.t(
                                          L10nKey
                                              .settingsOtaDownloadingProgress,
                                          <String, Object?>{
                                            'version': sample.version,
                                            'percent':
                                                '${((sample.downloadedBytes * 100) ~/ sample.totalBytes).clamp(0, 100)}',
                                            'downloaded':
                                                UpdateDownloadProgress.formatBytes(
                                                  sample.downloadedBytes,
                                                ),
                                            'total':
                                                UpdateDownloadProgress.formatBytes(
                                                  sample.totalBytes,
                                                ),
                                          },
                                        )
                                      : l10n.t(
                                          L10nKey.settingsOtaDownloadingBytes,
                                          <String, Object?>{
                                            'version': sample.version,
                                            'downloaded':
                                                UpdateDownloadProgress.formatBytes(
                                                  sample.downloadedBytes,
                                                ),
                                          },
                                        );
                                  return Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    children: [
                                      InkText(
                                        label,
                                        role: InkTextRole.captionMeta,
                                        color: theme.inkSecondary,
                                      ),
                                      const SizedBox(height: 6),
                                      FolioProgressBar(
                                        progress: sample.isVerifying
                                            ? -1
                                            : (sample.fraction ?? -1),
                                        reduceMotionOverride:
                                            ctrl.settings.reduceMotionOverride,
                                      ),
                                    ],
                                  );
                                },
                              ),
                            ],
                          ],
                        ),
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
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: theme.bgSurface,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: theme.statusErr.withValues(alpha: 0.45),
                        ),
                      ),
                      child: Padding(
                        padding: const EdgeInsetsDirectional.all(12),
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
                              label: l10n.t(
                                L10nKey.settingsOtaTechnicalDetails,
                              ),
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
                  ),
                BistreSettingRow(
                  label: l10n.t(L10nKey.settingsOtaAutoCheck),
                  trailing: BistreSwitch(
                    value: s.otaAutoCheck,
                    semanticsLabel: l10n.t(L10nKey.settingsOtaAutoCheck),
                    reduceMotionOverride: ctrl.reduceMotionOverride,
                    onChanged: (v) => unawaited(
                      ctrl.updateSettings(s.copyWith(otaAutoCheck: v)),
                    ),
                  ),
                ),
                BistreSettingRow(
                  label: l10n.t(L10nKey.settingsOtaChannel),
                  trailing: BistreDropdown<String>(
                    key: const ValueKey<String>('updates_ota_channel_dropdown'),
                    semanticsLabel: l10n.t(L10nKey.settingsOtaChannel),
                    selected: s.otaChannel,
                    onSelected: (v) => unawaited(
                      ctrl.updateSettings(s.copyWith(otaChannel: v)),
                    ),
                    options: <BistreDropdownOption<String>>[
                      BistreDropdownOption<String>(
                        value: 'stable',
                        label: l10n.t(L10nKey.settingsOtaChannelStable),
                      ),
                      BistreDropdownOption<String>(
                        value: 'beta',
                        label: l10n.t(L10nKey.settingsOtaChannelBeta),
                      ),
                    ],
                  ),
                ),
                BistreSettingRow(
                  label: l10n.t(L10nKey.settingsOtaFeedUrl),
                  description: l10n.t(L10nKey.settingsOtaRepoHint),
                  bottom: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      QuillInput(
                        controller: _feedUrlCtrl,
                        focusNode: _feedUrlFocus,
                        placeholder: l10n.t(L10nKey.placeholderOwnerRepo),
                        maxLines: 1,
                        submitOnEnter: false,
                        onSubmitted: () => unawaited(_saveFeedAndCheck()),
                      ),
                      const SizedBox(height: 8),
                      Align(
                        alignment: AlignmentDirectional.centerEnd,
                        child: EngravedButton(
                          label: l10n.t(L10nKey.settingsAppearanceFontReset),
                          compact: true,
                          onPressed: () {
                            setState(
                              () => _feedUrlCtrl.text = _kDefaultRepoSlug,
                            );
                            unawaited(
                              ctrl.updateSettings(
                                s.copyWith(otaFeedUrl: _kDefaultRepoSlug),
                                quiet: true,
                              ),
                            );
                          },
                        ),
                      ),
                    ],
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
                  bottom: Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      EngravedButton(
                        label: l10n.t(L10nKey.settingsStorageExportCurrentMd),
                        compact: true,
                        onPressed: ctrl.activeThread == null
                            ? null
                            : () => unawaited(_exportCurrentChat('markdown')),
                      ),
                      EngravedButton(
                        label: l10n.t(L10nKey.settingsStorageExportCurrentJson),
                        compact: true,
                        onPressed: ctrl.activeThread == null
                            ? null
                            : () => unawaited(_exportCurrentChat('json')),
                      ),
                      EngravedButton(
                        label: l10n.t(L10nKey.settingsStorageExportAll),
                        compact: true,
                        onPressed: () => unawaited(_exportAllChats()),
                      ),
                      EngravedButton(
                        label: l10n.t(L10nKey.settingsStorageImportChats),
                        compact: true,
                        onPressed: () => unawaited(_importChats()),
                      ),
                    ],
                  ),
                ),
                BistreSettingRow(
                  label: l10n.t(L10nKey.settingsStorageSettingsDataLabel),
                  bottom: Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      EngravedButton(
                        label: l10n.t(L10nKey.settingsStorageExportSettings),
                        compact: true,
                        onPressed: () => unawaited(_exportSettings()),
                      ),
                      EngravedButton(
                        label: l10n.t(L10nKey.settingsStorageImportSettings),
                        compact: true,
                        onPressed: () => unawaited(_importSettings()),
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
                  trailing: Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      if (ctrl.isDevEnvironment)
                        WaxSealBadge(
                          label: l10n.t(L10nKey.settingsStorageDevBadge),
                          status: WaxSealStatus.warn,
                        ),
                      EngravedButton(
                        label: l10n.t(L10nKey.settingsStorageOpenFolder),
                        compact: true,
                        leading: BistreIcon(
                          BistreUiIcon.folder,
                          size: 13,
                          color: theme.accentBrass,
                        ),
                        onPressed: () => unawaited(ctrl.openDataFolder()),
                      ),
                    ],
                  ),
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
                  trailing: Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      if (stats != null)
                        WaxSealBadge(
                          label: l10n.fileSize(stats.dbSizeBytes),
                          status: WaxSealStatus.neutral,
                        ),
                      EngravedButton(
                        label: l10n.t(L10nKey.settingsStorageBackupDb),
                        compact: true,
                        onPressed: () => unawaited(_backupDatabase()),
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
                    trailing: EngravedButton(
                      label: _confirmingDeleteAll
                          ? l10n.t(
                              L10nKey.sidebarClearAllConfirm,
                              <String, Object?>{'count': ctrl.threads.length},
                            )
                          : l10n.t(L10nKey.sidebarClearAll),
                      compact: true,
                      leading: BistreIcon(
                        BistreUiIcon.trash,
                        size: 13,
                        color: _confirmingDeleteAll
                            ? theme.statusErr
                            : theme.inkMuted,
                      ),
                      onPressed: () {
                        if (!_confirmingDeleteAll) {
                          setState(() => _confirmingDeleteAll = true);
                          return;
                        }
                        setState(() => _confirmingDeleteAll = false);
                        unawaited(ctrl.clearAllThreads());
                      },
                    ),
                  ),
                // Reset user settings immediately (keeps chats and provider API keys).
                BistreSettingRow(
                  label: l10n.t(L10nKey.settingsStorageResetSettings),
                  description: l10n.t(L10nKey.settingsStorageResetSettingsHint),
                  trailing: EngravedButton(
                    label: l10n.t(
                      _confirmingResetSettings
                          ? L10nKey.settingsStorageResetSettingsConfirm
                          : L10nKey.settingsStorageResetSettingsAction,
                    ),
                    compact: true,
                    leading: BistreIcon(
                      BistreUiIcon.refresh,
                      size: 13,
                      color: _confirmingResetSettings
                          ? theme.statusErr
                          : theme.inkMuted,
                    ),
                    onPressed: () {
                      if (!_confirmingResetSettings) {
                        setState(() => _confirmingResetSettings = true);
                        return;
                      }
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
                      : EngravedButton(
                          label: l10n.t(
                            _confirmingErase
                                ? L10nKey.settingsStorageEraseConfirm
                                : L10nKey.settingsStorageEraseAction,
                          ),
                          compact: true,
                          leading: BistreIcon(
                            BistreUiIcon.trash,
                            size: 13,
                            color: _confirmingErase
                                ? theme.statusErr
                                : theme.inkMuted,
                          ),
                          onPressed: () {
                            if (!_confirmingErase) {
                              setState(() => _confirmingErase = true);
                              return;
                            }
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
                      : ConstrainedBox(
                          constraints: const BoxConstraints(maxHeight: 220),
                          child: SmoothScrollable(
                            builder: (_, scroll) => SingleChildScrollView(
                              controller: scroll,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  for (final f in ctrl.storageFiles.take(80))
                                    Padding(
                                      padding: const EdgeInsetsDirectional.only(
                                        bottom: 4,
                                      ),
                                      child: FolioSurface(
                                        borderRadius: 7,
                                        padding:
                                            const EdgeInsetsDirectional.fromSTEB(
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
                                                dimension: 24,
                                                semanticsLabel: l10n.t(
                                                  L10nKey.threadDelete,
                                                ),
                                                onPressed: () => unawaited(
                                                  ctrl.deleteStorageFile(
                                                    f.relPath,
                                                  ),
                                                ),
                                              ),
                                            ],
                                          ],
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                        ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  static const String _kDefaultRepoSlug = 'baros4294/bistre';
}
