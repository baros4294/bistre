import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/bistre_modal_dialog.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/power_guard_host.dart';
import '../../shell/controller/folio_controller.dart';

/// Pushes an opaque-free modal route backed by [BistreModalDialog].
Future<void> pushSettingsModal(
  BuildContext context,
  Widget Function(VoidCallback onClose) buildModal,
) => Navigator.of(context).push<void>(
  PageRouteBuilder<void>(
    opaque: false,
    transitionDuration: Duration.zero,
    reverseTransitionDuration: Duration.zero,
    pageBuilder: (routeCtx, _, _) =>
        buildModal(() => Navigator.of(routeCtx).pop()),
  ),
);

/// Opens the guided Android Accessibility setup modal for Phone use.
Future<void> showAndroidPhoneUseSetupModal(
  BuildContext context, {
  required FolioController controller,
}) => pushSettingsModal(
  context,
  (onClose) =>
      _AndroidPhoneUseSetupModal(controller: controller, onClose: onClose),
);

/// Opens the guided Android Termux `RUN_COMMAND` permission and `allow-external-apps` modal.
Future<void> showAndroidTermuxSetupModal(
  BuildContext context, {
  required FolioController controller,
  bool showReinstallHint = false,
}) => pushSettingsModal(
  context,
  (onClose) => _AndroidTermuxSetupModal(
    controller: controller,
    showReinstallHint: showReinstallHint,
    onClose: onClose,
  ),
);

/// Shared scrollable [BistreModalDialog] layout for settings modals.
Widget buildSettingsModalDialog(
  BuildContext context, {
  required FolioController controller,
  required String title,
  required VoidCallback onClose,
  required double maxWidthCap,
  required double maxHeightFactor,
  required List<Widget> body,
  List<Widget> actions = const <Widget>[],
  Widget? headerTrailing,
  Widget? footer,
}) {
  final theme = BistreTheme.of(context);
  final l10n = BistreLocalizations.of(context);
  final media = MediaQuery.sizeOf(context);
  final scroll = ScrollEdgeFade.singleChild(
    fadeColor: theme.bgElevated,
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ...body,
        if (actions.isNotEmpty) ...[
          const SizedBox(height: BistreSpacing.s16),
          Wrap(
            alignment: WrapAlignment.end,
            spacing: BistreSpacing.s8,
            runSpacing: BistreSpacing.s8,
            children: actions,
          ),
        ],
      ],
    ),
  );
  return BistreModalDialog(
    title: title,
    closeLabel: l10n.t(L10nKey.shellClose),
    onClose: onClose,
    maxWidth: (media.width - 32).clamp(280.0, maxWidthCap),
    maxHeight: media.height * maxHeightFactor,
    reduceMotionOverride: controller.reduceMotionOverride,
    headerTrailing: headerTrailing,
    child: footer == null
        ? scroll
        : Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const FolioDivider(),
              Flexible(
                child: Padding(
                  padding: const EdgeInsetsDirectional.symmetric(
                    vertical: BistreSpacing.s12,
                  ),
                  child: scroll,
                ),
              ),
              const FolioDivider(),
              const SizedBox(height: BistreSpacing.s12),
              footer,
            ],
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
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final a11y = controller.androidAccessibilityStatus;
        final showRestrictedNote =
            a11y.hasRestrictedSettingsGate || a11y.sdkInt == 0;
        return buildSettingsModalDialog(
          context,
          controller: controller,
          title: l10n.t(L10nKey.settingsAgentPhoneUseModalTitle),
          onClose: onClose,
          maxWidthCap: 460,
          maxHeightFactor: 0.82,
          body: [
            InkText(
              l10n.t(L10nKey.settingsAgentPhoneUseModalBody),
              role: InkTextRole.bodyCompact,
              color: theme.inkSecondary,
            ),
            if (showRestrictedNote) ...[
              const SizedBox(height: BistreSpacing.s12),
              FolioSurface(
                child: InkText(
                  l10n.t(L10nKey.settingsAgentPhoneUseRestrictedNote),
                  role: InkTextRole.captionMeta,
                  color: theme.inkSecondary,
                ),
              ),
            ],
          ],
          actions: [
            if (showRestrictedNote)
              EngravedButton(
                label: l10n.t(L10nKey.settingsSleepAndroidOpenAppInfo),
                compact: true,
                onPressed: () =>
                    unawaited(BistrePowerGuardHost.openAndroidAppSettings()),
              ),
            EngravedButton(
              label: l10n.t(L10nKey.settingsAgentPhoneUseOpenSettings),
              primary: true,
              compact: true,
              onPressed: () =>
                  unawaited(BistrePowerGuardHost.openAccessibilitySettings()),
            ),
          ],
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
        return buildSettingsModalDialog(
          context,
          controller: widget.controller,
          title: l10n.t(L10nKey.settingsAgentTermuxModalTitle),
          onClose: widget.onClose,
          maxWidthCap: 480,
          maxHeightFactor: 0.84,
          body: [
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
                  l10n.t(L10nKey.settingsAgentTermuxModalReinstallNote),
                  role: InkTextRole.captionMeta,
                  color: theme.inkSecondary,
                ),
              ),
            ],
            const SizedBox(height: BistreSpacing.s12),
            FolioSurface(
              child: InkText(status.setupCommand, role: InkTextRole.codeBlock),
            ),
          ],
          actions: [
            EngravedButton(
              label: l10n.t(L10nKey.settingsAgentTermuxCopyCmd),
              compact: true,
              onPressed: () =>
                  unawaited(_copySetupCommand(status.setupCommand)),
            ),
            if (status.installed)
              EngravedButton(
                label: l10n.t(L10nKey.settingsAgentTermuxOpenApp),
                compact: true,
                onPressed: () =>
                    unawaited(BistrePowerGuardHost.openTermuxApp()),
              ),
            if (needsGrant)
              EngravedButton(
                label: l10n.t(L10nKey.settingsSleepAndroidOpenAppInfo),
                compact: true,
                onPressed: () =>
                    unawaited(BistrePowerGuardHost.openAndroidAppSettings()),
              ),
            if (needsGrant)
              EngravedButton(
                label: l10n.t(L10nKey.settingsAgentTermuxGrant),
                primary: true,
                compact: true,
                onPressed: () => unawaited(_requestPermission()),
              ),
          ],
        );
      },
    );
  }
}
