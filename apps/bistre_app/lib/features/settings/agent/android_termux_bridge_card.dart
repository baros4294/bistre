import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/power_guard_host.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_editorial_surface.dart';
import '../shared/settings_rows.dart';
import '../shell/android_setup_modals.dart';

/// Optional Android Termux Bridge settings card.
class AndroidTermuxBridgeCard extends StatelessWidget {
  const AndroidTermuxBridgeCard({
    required this.controller,
    required this.onToggle,
    required this.onRequestGrant,
    super.key,
  });

  final FolioController controller;
  final ValueChanged<bool> onToggle;
  final VoidCallback onRequestGrant;

  static String _formatStatusLabel(
    BistreLocalizationController l10n,
    AndroidTermuxStatus status,
  ) {
    if (!status.installed) return l10n.t(L10nKey.settingsAgentTermuxMissing);
    if (!status.permissionGranted) {
      return l10n.t(L10nKey.settingsAgentTermuxPermission);
    }
    return l10n.t(L10nKey.settingsAgentTermuxReady);
  }

  Widget _buildActions(
    BuildContext context,
    BistreLocalizationController l10n,
    AndroidTermuxStatus status,
  ) {
    final statusLabel = _formatStatusLabel(l10n, status);
    return bistreWrap(
      [
        if (status.installed && status.permissionGranted)
          BistreStatusNote(label: statusLabel)
        else
          SettingsStatusIndicator(
            label: statusLabel,
            tone: SettingsStatusTone.neutral,
          ),
        if (status.installed &&
            status.permissionDeclared &&
            !status.permissionGranted)
          EngravedButton(
            label: l10n.t(L10nKey.settingsAgentTermuxGrant),
            primary: true,
            compact: true,
            onPressed: onRequestGrant,
          ),
        EngravedButton(
          label: l10n.t(L10nKey.settingsAgentTermuxSetup),
          compact: true,
          onPressed: () => unawaited(
            showAndroidTermuxSetupModal(context, controller: controller),
          ),
        ),
      ],
      spacing: 10,
      runSpacing: 8,
      center: true,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return BistreSettingAnchor(
      anchorKey: 'agent.termux',
      borderRadius: BistreRadius.surface,
      child: SettingsEditorialPanel(
        tone: FolioTone.elevated,
        padding: const EdgeInsetsDirectional.all(18),
        child: bistreColumn([
          bistreRow([
            const BistreIcon.accent(BistreUiIcon.code),
            const SizedBox(width: 8),
            SettingsPageHeader(
              title: l10n.t(L10nKey.settingsAgentTermuxTitle),
              role: InkTextRole.titleMedium,
            ).exp,
            const SizedBox(width: 12),
            BistreSwitch(
              value: controller.settings.termuxBridgeEnabled,
              semanticsLabel: l10n.t(L10nKey.settingsAgentTermuxTitle),
              reduceMotionOverride: controller.reduceMotionOverride,
              onChanged: onToggle,
            ),
          ], max: true),
          const SizedBox(height: 6),
          InkText.compact(
            l10n.t(L10nKey.settingsAgentTermuxDesc),
            color: theme.inkSecondary,
          ),
          const SizedBox(height: 10),
          _buildActions(
            context,
            l10n,
            controller.hostHandoffController.androidTermuxStatus,
          ),
        ], start: true),
      ),
    );
  }
}

/// Android background readiness, battery, and notification permission rows.
List<Widget> buildAndroidPowerSettingsRows(
  FolioController ctrl,
  BistreLocalizationController l10n,
) => <Widget>[
  settingsToggleRow(
    anchorKey: 'agent.android_keep_ready',
    label: l10n.t(L10nKey.settingsSleepAndroidKeepReady),
    description: l10n.t(L10nKey.settingsSleepAndroidKeepReadyDesc),
    value: ctrl.hostHandoffController.androidKeepReadyInBackground,
    reduceMotionOverride: ctrl.reduceMotionOverride,
    onChanged: (v) => unawaited(
      ctrl.hostHandoffController.setAndroidKeepReadyInBackground(v),
    ),
  ),
  BistreSettingRow(
    anchorKey: 'agent.android_battery',
    label: l10n.t(L10nKey.settingsSleepAndroidBattery),
    trailing: ctrl.powerStatus.androidBatteryUnrestricted
        ? BistreStatusNote(label: l10n.t(L10nKey.settingsSleepAndroidBatteryOk))
        : EngravedButton(
            label: l10n.t(L10nKey.settingsSleepAndroidBatteryAllow),
            compact: true,
            onPressed: () => unawaited(
              ctrl.hostHandoffController.requestAndroidBatteryUnrestricted(),
            ),
          ),
  ),
  for (final (show, labelKey, btnKey, onTap)
      in <(bool, L10nKey, L10nKey, VoidCallback)>[
        (
          !ctrl.hostHandoffController.androidPowerState.notificationsEnabled,
          L10nKey.settingsSleepAndroidNotifications,
          L10nKey.settingsSleepAndroidNotificationsAllow,
          () => unawaited(
            ctrl.hostHandoffController.requestAndroidNotificationPermission(),
          ),
        ),
        (
          ctrl.hostHandoffController.androidPowerState.backgroundRestricted ||
              ctrl.hostHandoffController.androidPowerState.isStandbyRestricted,
          L10nKey.settingsSleepAndroidBgRestricted,
          L10nKey.settingsSleepAndroidOpenAppInfo,
          () => unawaited(BistrePowerGuardHost.openAndroidAppSettings()),
        ),
      ])
    if (show)
      BistreSettingRow(
        label: l10n.t(labelKey),
        trailing: EngravedButton(
          label: l10n.t(btnKey),
          compact: true,
          onPressed: onTap,
        ),
      ),
];
