import 'dart:async';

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
  (onClose) => _androidPhoneUseSetupModal(controller, onClose),
);

/// Opens the guided Android Termux `RUN_COMMAND` permission and `allow-external-apps` modal.
Future<void> showAndroidTermuxSetupModal(
  BuildContext context, {
  required FolioController controller,
  bool showReinstallHint = false,
}) => pushSettingsModal(
  context,
  (onClose) => _androidTermuxSetupModal(
    controller,
    showReinstallHint: showReinstallHint,
    onClose: onClose,
  ),
);

EngravedButton _modalAction(
  BistreLocalizationController l10n,
  L10nKey key,
  Future<void> Function() action, {
  bool primary = false,
}) => EngravedButton(
  label: l10n.t(key),
  primary: primary,
  compact: true,
  onPressed: () => unawaited(action()),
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
              BistreSpacing.symV(BistreSpacing.s12).pad(scroll).flexible,
              const FolioDivider(),
              const SizedBox(height: BistreSpacing.s12),
              footer,
            ],
          ),
  );
}

Widget _androidPhoneUseSetupModal(
  FolioController controller,
  VoidCallback onClose,
) => ListenableBuilder(
  listenable: controller,
  builder: (context, _) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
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
        InkText.compact(
          l10n.t(L10nKey.settingsAgentPhoneUseModalBody),
          color: theme.inkSecondary,
        ),
        if (showRestrictedNote) ...[
          const SizedBox(height: BistreSpacing.s12),
          FolioSurface(
            child: InkText.caption(
              l10n.t(L10nKey.settingsAgentPhoneUseRestrictedNote),
              color: theme.inkSecondary,
            ),
          ),
        ],
      ],
      actions: [
        if (showRestrictedNote)
          _modalAction(
            l10n,
            L10nKey.settingsSleepAndroidOpenAppInfo,
            BistrePowerGuardHost.openAndroidAppSettings,
          ),
        _modalAction(
          l10n,
          L10nKey.settingsAgentPhoneUseOpenSettings,
          BistrePowerGuardHost.openAccessibilitySettings,
          primary: true,
        ),
      ],
    );
  },
);

Widget _androidTermuxSetupModal(
  FolioController controller, {
  required bool showReinstallHint,
  required VoidCallback onClose,
}) {
  var reinstallHint = showReinstallHint;
  return StatefulBuilder(
    builder: (context, setModalState) => ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final theme = BistreTheme.of(context);
        final l10n = BistreLocalizations.of(context);
        final status = controller.androidTermuxStatus;
        final badgeLabel = l10n.t(
          !status.installed
              ? L10nKey.settingsAgentTermuxMissing
              : !status.permissionGranted
              ? L10nKey.settingsAgentTermuxPermission
              : L10nKey.settingsAgentTermuxReady,
        );
        final needsPlayWarning = status.installed && !status.permissionDeclared;
        final needsGrant =
            status.installed &&
            status.permissionDeclared &&
            !status.permissionGranted;
        final note = needsPlayWarning
            ? (L10nKey.settingsAgentTermuxModalPlayNote, theme.statusWarn)
            : (needsGrant || reinstallHint)
            ? (
                L10nKey.settingsAgentTermuxModalReinstallNote,
                theme.inkSecondary,
              )
            : null;
        Future<void> requestPermission() async {
          final res = await controller.requestAndroidTermuxPermission();
          if (context.mounted && res.status == 'settings_or_reinstall') {
            setModalState(() => reinstallHint = true);
          }
        }

        return buildSettingsModalDialog(
          context,
          controller: controller,
          title: l10n.t(L10nKey.settingsAgentTermuxModalTitle),
          onClose: onClose,
          maxWidthCap: 480,
          maxHeightFactor: 0.84,
          body: [
            WaxSealBadge(
              label: badgeLabel,
              status: status.installed && status.permissionGranted
                  ? WaxSealStatus.ok
                  : WaxSealStatus.neutral,
            ).align(AlignmentDirectional.centerStart),
            const SizedBox(height: BistreSpacing.s12),
            InkText.compact(
              l10n.t(L10nKey.settingsAgentTermuxDesc),
              color: theme.inkSecondary,
            ),
            if (note case (final key, final color)) ...[
              const SizedBox(height: BistreSpacing.s12),
              FolioSurface(child: InkText.caption(l10n.t(key), color: color)),
            ],
            const SizedBox(height: BistreSpacing.s12),
            FolioSurface(
              child: InkText(status.setupCommand, role: InkTextRole.codeBlock),
            ),
          ],
          actions: [
            _modalAction(
              l10n,
              L10nKey.settingsAgentTermuxCopyCmd,
              () => controller.copyText(status.setupCommand),
            ),
            if (status.installed)
              _modalAction(
                l10n,
                L10nKey.settingsAgentTermuxOpenApp,
                BistrePowerGuardHost.openTermuxApp,
              ),
            if (needsGrant) ...[
              _modalAction(
                l10n,
                L10nKey.settingsSleepAndroidOpenAppInfo,
                BistrePowerGuardHost.openAndroidAppSettings,
              ),
              _modalAction(
                l10n,
                L10nKey.settingsAgentTermuxGrant,
                requestPermission,
                primary: true,
              ),
            ],
          ],
        );
      },
    ),
  );
}
