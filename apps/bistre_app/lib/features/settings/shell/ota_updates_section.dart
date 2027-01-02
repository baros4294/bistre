import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/sliding_rubric_rail.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart'
    show FolioCarvedWell, folioBorderColor, folioRecessedFill;
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/power_guard_host.dart';
import '../../shell/controller/folio_controller.dart';
import '../../shell/screen/folio_shell_parts.dart' show updateProgressLabel;
import '../shared/schema_settings_sheet.dart';
import '../shared/settings_helpers.dart'
    show SettingsControllerListenerMixin, isValidOtaFeedInput;
import '../shared/settings_rows.dart';

/// OTA update check, staged install, release notes, error disclosure, and feed URL.
class OtaUpdatesSection extends StatefulWidget {
  const OtaUpdatesSection({
    super.key,
    required this.controller,
    required this.feedUrlCtrl,
    required this.feedUrlFocus,
  });

  final FolioController controller;
  final TextEditingController feedUrlCtrl;
  final FocusNode feedUrlFocus;

  @override
  State<OtaUpdatesSection> createState() => _OtaUpdatesSectionState();
}

class _OtaUpdatesSectionState extends State<OtaUpdatesSection>
    with SettingsControllerListenerMixin<OtaUpdatesSection> {
  static const String _kDefaultRepoSlug = 'baros4294/bistre';

  bool _showOtaDetails = false, _feedUrlInvalid = false;

  TextEditingController get _feedUrlCtrl => widget.feedUrlCtrl;
  FocusNode get _feedUrlFocus => widget.feedUrlFocus;

  String get _desiredFeedUrl {
    final raw = widget.controller.settings.otaFeedUrl;
    return raw.isEmpty ? _kDefaultRepoSlug : raw;
  }

  @override
  Listenable get listenedController => widget.controller.prefs;

  @override
  void onListenedControllerChanged() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    if (_feedUrlCtrl.text.isEmpty && !isImeComposing(_feedUrlCtrl.value)) {
      _feedUrlCtrl.text = _desiredFeedUrl;
    }
  }

  bool _commitFeedUrl({required bool fromDeactivate}) {
    final url = _feedUrlCtrl.text.trim();
    if (!isValidOtaFeedInput(url)) {
      if (!fromDeactivate && mounted) setState(() => _feedUrlInvalid = true);
      return false;
    }
    if (!fromDeactivate && _feedUrlInvalid && mounted) {
      setState(() => _feedUrlInvalid = false);
    }
    if (url != widget.controller.settings.otaFeedUrl) {
      unawaited(
        widget.controller.applySettingMutation(
          EngineSettingMutation.textValue('ota_feed_url', url),
          quiet: true,
        ),
      );
    }
    return true;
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
    await ctrl.otaStorageController.checkForUpdates(
      feedUrlOverride: url.isNotEmpty ? url : null,
    );
  }

  Widget _compactBtn(
    BuildContext context,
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

  Widget _buildProgressPanel(
    BuildContext context,
    UpdateDownloadProgress? progress,
  ) {
    final ctrl = widget.controller, check = ctrl.updateCheck;
    final sample =
        progress ??
        UpdateDownloadProgress(
          version:
              check?.latestVersion ?? ctrl.session.health?.coreVersion ?? '',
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

  Widget _buildAvailableCard(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineUpdateCheck check,
  ) {
    final tr = l10n.t, ctrl = widget.controller;
    return Padding(
      padding: const EdgeInsetsDirectional.symmetric(vertical: 12),
      child: FolioCarvedWell(
        fill: folioRecessedFill(theme, host: theme.bgElevated),
        borderColor: folioBorderColor(theme),
        depth: 0.62,
        child: Padding(
          padding: BistreSpacing.xy(BistreSpacing.s16, 14),
          child: bistreColumn([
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
                    l10n.fileSize(check.downloadSizeBytes),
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
              InkText.compact(check.releaseNotes, color: theme.inkSecondary),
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
              builder: (ctx, progress, _) =>
                  !ctrl.stagingUpdate && progress == null
                  ? _compactBtn(
                      ctx,
                      L10nKey.settingsOtaDownloadStage,
                      () => unawaited(
                        ctrl.otaStorageController.stageAvailableUpdate(),
                      ),
                      primary: true,
                    )
                  : _buildProgressPanel(ctx, progress),
            ),
          ], start: true),
        ),
      ),
    );
  }

  Widget _buildErrorNotice(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    String otaDiag,
  ) {
    final tr = l10n.t, ctrl = widget.controller;
    return SettingsNoticeBox(
      isError: true,
      flat: true,
      child: bistreColumn(
        [
          BistrePanelHeader(
            title: tr(L10nKey.settingsOtaCheckErrorTitle),
            titleColor: theme.statusErr,
          ),
          InkText.compact(l10n.tRawKey(otaDiag), color: theme.inkSecondary),
          EngravedButton(
            label: tr(L10nKey.settingsOtaTechnicalDetails),
            compact: true,
            expanded: _showOtaDetails,
            trailing: VSyncDisclosureChevron(
              open: _showOtaDetails,
              vertical: true,
              color: theme.inkMuted,
              reduceMotionOverride: ctrl.reduceMotionOverride,
            ),
            onPressed: () => setState(() => _showOtaDetails = !_showOtaDetails),
          ),
          DisclosureReveal(
            open: _showOtaDetails,
            reduceMotionOverride: ctrl.reduceMotionOverride,
            childBuilder: (_) => InkText(
              [otaDiag, ?ctrl.otaStorageController.lastOtaDetail].join(': '),
              role: InkTextRole.codeBlock,
              color: theme.inkMuted,
            ),
          ),
        ],
        spacing: 6,
        start: true,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final tr = l10n.t, ctrl = widget.controller, check = ctrl.updateCheck;
    final installedVersion = ctrl.session.health?.coreVersion;
    final isUpToDate = check != null && !check.updateAvailable;
    final checkIsPrimary =
        check?.updateAvailable != true && ctrl.pendingUpdateVersion == null;
    final checkButton = _compactBtn(
      context,
      ctrl.checkingUpdates
          ? L10nKey.settingsOtaChecking
          : L10nKey.settingsOtaCheckButton,
      ctrl.checkingUpdates ? null : () => unawaited(_saveFeedAndCheck()),
      primary: checkIsPrimary,
      icon: BistreUiIcon.download,
      iconColor: checkIsPrimary ? null : theme.inkSecondary,
    );
    final reinstallButton =
        isUpToDate &&
            check.latestVersion == check.currentVersion &&
            ctrl.pendingUpdateVersion == null
        ? _compactBtn(
            context,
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
                  builder: (ctx, progress, _) => bistreColumn([
                    BistreActionBar(
                      primary: checkButton,
                      secondary: [?reinstallButton],
                    ),
                    if (ctrl.stagingUpdate || progress != null)
                      _buildProgressPanel(ctx, progress),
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
              context,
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
          _buildAvailableCard(context, theme, l10n, check),
        if (ctrl.otaStorageController.lastOtaDiagnostic case final otaDiag?)
          _buildErrorNotice(theme, l10n, otaDiag),
        SchemaSettingsSheet(
          controller: ctrl,
          sectionIds: const ['data.updates'],
          excludeRowIds: const {'ota_feed_url'},
          wrapInSection: false,
        ),
        AutoCommitSettingsField(
          controller: _feedUrlCtrl,
          focusNode: _feedUrlFocus,
          syncedValue: _desiredFeedUrl,
          autoSync: !_feedUrlInvalid,
          onCommit: _commitFeedUrl,
          builder: (context, markDirty) => SettingsInputRow(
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
            onChanged: (_) {
              markDirty();
              if (_feedUrlInvalid) setState(() => _feedUrlInvalid = false);
            },
            onSubmitted: () => unawaited(_saveFeedAndCheck()),
            bottomExtra: _compactBtn(
              context,
              L10nKey.settingsAppearanceFontReset,
              () {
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
              },
            ).align(AlignmentDirectional.centerEnd),
          ),
        ),
      ],
    );
  }
}
