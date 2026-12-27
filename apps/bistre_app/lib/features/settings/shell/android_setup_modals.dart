import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/bistre_modal_dialog.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/power_guard_host.dart';
import '../../shell/controller/folio_controller.dart';
import 'settings_editorial_surface.dart';

/// Pushes an opaque-free modal route backed by [BistreModalDialog].
Future<void> pushSettingsModal(
  BuildContext context,
  Widget Function(VoidCallback onClose) buildModal,
) => pushBistreModal(context, buildModal);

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
    child: bistreColumn([
      ...body,
      if (actions.isNotEmpty) ...[
        const SizedBox(height: BistreSpacing.s16),
        bistreWrap(
          actions,
          spacing: BistreSpacing.s8,
          alignment: WrapAlignment.end,
        ),
      ],
    ]),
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
        : bistreColumn([
            const FolioDivider(),
            BistreSpacing.symV(BistreSpacing.s12).pad(scroll).flexible,
            const FolioDivider(),
            const SizedBox(height: BistreSpacing.s12),
            footer,
          ]),
  );
}

Widget _modalBtn(
  BistreLocalizationController l10n,
  L10nKey label,
  Future<void> Function() action, {
  bool primary = false,
  BistreUiIcon? icon,
}) => EngravedButton(
  label: l10n.t(label),
  icon: icon,
  primary: primary,
  compact: true,
  onPressed: () => unawaited(action()),
);

Widget _androidPhoneUseSetupModal(
  FolioController controller,
  VoidCallback onClose,
) => ListenableBuilder(
  listenable: controller,
  builder: (context, _) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final a11y = controller.hostHandoffController.androidAccessibilityStatus;
    final restricted = a11y.hasRestrictedSettingsGate || a11y.sdkInt == 0;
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
        if (restricted) ...[
          const SizedBox(height: BistreSpacing.s12),
          SettingsEditorialPanel(
            child: InkText.caption(
              l10n.t(L10nKey.settingsAgentPhoneUseRestrictedNote),
              color: theme.inkSecondary,
            ),
          ),
        ],
      ],
      actions: [
        if (restricted)
          _modalBtn(
            l10n,
            L10nKey.settingsSleepAndroidOpenAppInfo,
            BistrePowerGuardHost.openAndroidAppSettings,
          ),
        _modalBtn(
          l10n,
          L10nKey.settingsAgentPhoneUseOpenSettings,
          BistrePowerGuardHost.openAccessibilitySettings,
          primary: true,
        ),
      ],
    );
  },
);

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
    final res = await widget.controller.hostHandoffController
        .requestAndroidTermuxPermission();
    if (mounted && res.status == 'settings_or_reinstall') {
      setState(() => _reinstallHint = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final st = widget.controller.hostHandoffController.androidTermuxStatus;
        final badgeKey = !st.installed
            ? L10nKey.settingsAgentTermuxMissing
            : !st.permissionGranted
            ? L10nKey.settingsAgentTermuxPermission
            : L10nKey.settingsAgentTermuxReady;
        final needsGrant =
            st.installed && st.permissionDeclared && !st.permissionGranted;
        final note = st.installed && !st.permissionDeclared
            ? (L10nKey.settingsAgentTermuxModalPlayNote, theme.statusWarn)
            : (needsGrant || _reinstallHint)
            ? (
                L10nKey.settingsAgentTermuxModalReinstallNote,
                theme.inkSecondary,
              )
            : null;
        return buildSettingsModalDialog(
          context,
          controller: widget.controller,
          title: l10n.t(L10nKey.settingsAgentTermuxModalTitle),
          onClose: widget.onClose,
          maxWidthCap: 480,
          maxHeightFactor: 0.84,
          body: [
            bistreColumn([
              SettingsStatusIndicator(
                label: l10n.t(badgeKey),
                tone: st.installed && st.permissionGranted
                    ? SettingsStatusTone.ok
                    : SettingsStatusTone.neutral,
              ).align(AlignmentDirectional.centerStart),
              InkText.compact(
                l10n.t(L10nKey.settingsAgentTermuxDesc),
                color: theme.inkSecondary,
              ),
              if (note case (final key, final color))
                SettingsEditorialPanel(
                  child: InkText.caption(l10n.t(key), color: color),
                ),
              SettingsEditorialPanel(
                borderRadius: BistreRadius.r8,
                padding: const EdgeInsetsDirectional.all(10),
                child: InkText(st.setupCommand, role: InkTextRole.codeBlock),
              ),
            ], spacing: BistreSpacing.s12),
          ],
          footer: bistreWrap(
            [
              _modalBtn(
                l10n,
                L10nKey.settingsAgentTermuxCopyCmd,
                () => widget.controller.copyText(st.setupCommand),
                primary: !needsGrant,
                icon: BistreUiIcon.copy,
              ),
              if (st.installed)
                _modalBtn(
                  l10n,
                  L10nKey.settingsAgentTermuxOpenApp,
                  BistrePowerGuardHost.openTermuxApp,
                ),
              if (needsGrant) ...[
                _modalBtn(
                  l10n,
                  L10nKey.settingsSleepAndroidOpenAppInfo,
                  BistrePowerGuardHost.openAndroidAppSettings,
                ),
                _modalBtn(
                  l10n,
                  L10nKey.settingsAgentTermuxGrant,
                  _requestPermission,
                  primary: true,
                ),
              ],
            ],
            spacing: BistreSpacing.s8,
            alignment: WrapAlignment.end,
          ),
        );
      },
    );
  }
}
