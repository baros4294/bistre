import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/power_guard_host.dart';
import '../../shell/controller/folio_controller.dart';

/// Opens the guided Android Accessibility setup modal for Phone use.
Future<void> showAndroidPhoneUseSetupModal(
  BuildContext context, {
  required FolioController controller,
}) {
  return Navigator.of(context).push<void>(
    PageRouteBuilder<void>(
      opaque: false,
      transitionDuration: Duration.zero,
      reverseTransitionDuration: Duration.zero,
      pageBuilder: (routeCtx, _, _) => _AndroidPhoneUseSetupModal(
        controller: controller,
        onClose: () => Navigator.of(routeCtx).pop(),
      ),
    ),
  );
}

/// Opens the guided Android Termux `RUN_COMMAND` permission and `allow-external-apps` modal.
Future<void> showAndroidTermuxSetupModal(
  BuildContext context, {
  required FolioController controller,
  bool showReinstallHint = false,
}) {
  return Navigator.of(context).push<void>(
    PageRouteBuilder<void>(
      opaque: false,
      transitionDuration: Duration.zero,
      reverseTransitionDuration: Duration.zero,
      pageBuilder: (routeCtx, _, _) => _AndroidTermuxSetupModal(
        controller: controller,
        showReinstallHint: showReinstallHint,
        onClose: () => Navigator.of(routeCtx).pop(),
      ),
    ),
  );
}

class _AndroidPhoneUseSetupModal extends StatelessWidget {
  const _AndroidPhoneUseSetupModal({
    required this.controller,
    required this.onClose,
  });

  final FolioController controller;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final media = MediaQuery.sizeOf(context);
    final maxW = (media.width - 32).clamp(280.0, 460.0);

    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final a11y = controller.androidAccessibilityStatus;
        final showRestrictedNote =
            a11y.hasRestrictedSettingsGate || a11y.sdkInt == 0;
        return FolioModalBackdrop(
          onDismiss: onClose,
          reduceMotionOverride: controller.reduceMotionOverride,
          child: FocusScope(
            autofocus: true,
            child: GestureDetector(
              onTap: () {},
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: maxW,
                  maxHeight: media.height * 0.82,
                ),
                child: FolioSurface(
                  tone: FolioTone.elevated,
                  borderRadius: 14,
                  padding: const EdgeInsetsDirectional.all(BistreSpacing.s16),
                  boxShadow: theme.floatingShadow,
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: InkText(
                                l10n.t(L10nKey.settingsAgentPhoneUseModalTitle),
                                role: InkTextRole.titleMedium,
                              ),
                            ),
                            BistreIconButton(
                              icon: BistreUiIcon.close,
                              size: 14,
                              dimension: 36,
                              semanticsLabel: l10n.t(L10nKey.shellClose),
                              onPressed: onClose,
                            ),
                          ],
                        ),
                        const SizedBox(height: BistreSpacing.s12),
                        InkText(
                          l10n.t(L10nKey.settingsAgentPhoneUseModalBody),
                          role: InkTextRole.bodyCompact,
                          color: theme.inkSecondary,
                        ),
                        if (showRestrictedNote) ...[
                          const SizedBox(height: BistreSpacing.s12),
                          FolioSurface(
                            child: InkText(
                              l10n.t(
                                L10nKey.settingsAgentPhoneUseRestrictedNote,
                              ),
                              role: InkTextRole.captionMeta,
                              color: theme.inkSecondary,
                            ),
                          ),
                        ],
                        const SizedBox(height: BistreSpacing.s16),
                        Wrap(
                          alignment: WrapAlignment.end,
                          spacing: BistreSpacing.s8,
                          runSpacing: BistreSpacing.s8,
                          children: [
                            if (showRestrictedNote)
                              EngravedButton(
                                label: l10n.t(
                                  L10nKey.settingsSleepAndroidOpenAppInfo,
                                ),
                                compact: true,
                                onPressed: () => unawaited(
                                  BistrePowerGuardHost.openAndroidAppSettings(),
                                ),
                              ),
                            EngravedButton(
                              label: l10n.t(
                                L10nKey.settingsAgentPhoneUseOpenSettings,
                              ),
                              primary: true,
                              compact: true,
                              onPressed: () => unawaited(
                                BistrePowerGuardHost.openAccessibilitySettings(),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _AndroidTermuxSetupModal extends StatefulWidget {
  const _AndroidTermuxSetupModal({
    required this.controller,
    required this.showReinstallHint,
    required this.onClose,
  });

  final FolioController controller;
  final bool showReinstallHint;
  final VoidCallback onClose;

  @override
  State<_AndroidTermuxSetupModal> createState() =>
      _AndroidTermuxSetupModalState();
}

class _AndroidTermuxSetupModalState extends State<_AndroidTermuxSetupModal> {
  late bool _reinstallHint = widget.showReinstallHint;

  Future<void> _requestPermission() async {
    final res = await widget.controller.requestAndroidTermuxPermission();
    if (!mounted) return;
    if (res.status == 'settings_or_reinstall') {
      setState(() => _reinstallHint = true);
    }
  }

  Future<void> _copySetupCommand(String cmd) async {
    await Clipboard.setData(ClipboardData(text: cmd));
    widget.controller.showToast(L10nKey.toastCopied);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final media = MediaQuery.sizeOf(context);
    final maxW = (media.width - 32).clamp(280.0, 480.0);

    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final status = widget.controller.androidTermuxStatus;
        final badgeLabel = !status.installed
            ? l10n.t(L10nKey.settingsAgentTermuxMissing)
            : !status.permissionGranted
            ? l10n.t(L10nKey.settingsAgentTermuxPermission)
            : l10n.t(L10nKey.settingsAgentTermuxReady);
        final needsPlayWarning = status.installed && !status.permissionDeclared;
        final needsGrant =
            status.installed &&
            status.permissionDeclared &&
            !status.permissionGranted;

        return FolioModalBackdrop(
          onDismiss: widget.onClose,
          reduceMotionOverride: widget.controller.reduceMotionOverride,
          child: FocusScope(
            autofocus: true,
            child: GestureDetector(
              onTap: () {},
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: maxW,
                  maxHeight: media.height * 0.84,
                ),
                child: FolioSurface(
                  tone: FolioTone.elevated,
                  borderRadius: 14,
                  padding: const EdgeInsetsDirectional.all(BistreSpacing.s16),
                  boxShadow: theme.floatingShadow,
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: InkText(
                                l10n.t(L10nKey.settingsAgentTermuxModalTitle),
                                role: InkTextRole.titleMedium,
                              ),
                            ),
                            BistreIconButton(
                              icon: BistreUiIcon.close,
                              size: 14,
                              dimension: 36,
                              semanticsLabel: l10n.t(L10nKey.shellClose),
                              onPressed: widget.onClose,
                            ),
                          ],
                        ),
                        const SizedBox(height: BistreSpacing.s8),
                        Align(
                          alignment: AlignmentDirectional.centerStart,
                          child: WaxSealBadge(
                            label: badgeLabel,
                            status: status.installed && status.permissionGranted
                                ? WaxSealStatus.ok
                                : WaxSealStatus.neutral,
                          ),
                        ),
                        const SizedBox(height: BistreSpacing.s12),
                        InkText(
                          l10n.t(L10nKey.settingsAgentTermuxDesc),
                          role: InkTextRole.bodyCompact,
                          color: theme.inkSecondary,
                        ),
                        if (needsPlayWarning) ...[
                          const SizedBox(height: BistreSpacing.s12),
                          FolioSurface(
                            child: InkText(
                              l10n.t(L10nKey.settingsAgentTermuxModalPlayNote),
                              role: InkTextRole.captionMeta,
                              color: theme.statusWarn,
                            ),
                          ),
                        ] else if (needsGrant || _reinstallHint) ...[
                          const SizedBox(height: BistreSpacing.s12),
                          FolioSurface(
                            child: InkText(
                              l10n.t(
                                L10nKey.settingsAgentTermuxModalReinstallNote,
                              ),
                              role: InkTextRole.captionMeta,
                              color: theme.inkSecondary,
                            ),
                          ),
                        ],
                        const SizedBox(height: BistreSpacing.s12),
                        FolioSurface(
                          child: InkText(
                            status.setupCommand,
                            role: InkTextRole.codeBlock,
                          ),
                        ),
                        const SizedBox(height: BistreSpacing.s16),
                        Wrap(
                          alignment: WrapAlignment.end,
                          spacing: BistreSpacing.s8,
                          runSpacing: BistreSpacing.s8,
                          children: [
                            EngravedButton(
                              label: l10n.t(L10nKey.settingsAgentTermuxCopyCmd),
                              compact: true,
                              onPressed: () => unawaited(
                                _copySetupCommand(status.setupCommand),
                              ),
                            ),
                            if (status.installed)
                              EngravedButton(
                                label: l10n.t(
                                  L10nKey.settingsAgentTermuxOpenApp,
                                ),
                                compact: true,
                                onPressed: () => unawaited(
                                  BistrePowerGuardHost.openTermuxApp(),
                                ),
                              ),
                            if (needsGrant)
                              EngravedButton(
                                label: l10n.t(
                                  L10nKey.settingsSleepAndroidOpenAppInfo,
                                ),
                                compact: true,
                                onPressed: () => unawaited(
                                  BistrePowerGuardHost.openAndroidAppSettings(),
                                ),
                              ),
                            if (needsGrant)
                              EngravedButton(
                                label: l10n.t(L10nKey.settingsAgentTermuxGrant),
                                primary: true,
                                compact: true,
                                onPressed: () =>
                                    unawaited(_requestPermission()),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
