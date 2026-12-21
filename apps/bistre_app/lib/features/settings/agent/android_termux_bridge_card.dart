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
import '../shell/android_setup_modals.dart';
import '../shell/settings_rows.dart';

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
    return Wrap(
      spacing: 10,
      runSpacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (status.installed && status.permissionGranted)
          BistreStatusNote(label: statusLabel)
        else
          WaxSealBadge(label: statusLabel, status: WaxSealStatus.neutral),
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
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return BistreSettingAnchor(
      anchorKey: 'agent.termux',
      borderRadius: BistreRadius.surface,
      child: FolioSurface(
        tone: FolioTone.elevated,
        padding: const EdgeInsetsDirectional.all(18),
        boxShadow: theme.cardShadow,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                BistreIcon(
                  BistreUiIcon.code,
                  size: 16,
                  color: theme.accentBrass,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: InkText(
                    l10n.t(L10nKey.settingsAgentTermuxTitle),
                    role: InkTextRole.titleMedium,
                  ),
                ),
                const SizedBox(width: 12),
                BistreSwitch(
                  value: controller.settings.termuxBridgeEnabled,
                  semanticsLabel: l10n.t(L10nKey.settingsAgentTermuxTitle),
                  reduceMotionOverride: controller.reduceMotionOverride,
                  onChanged: onToggle,
                ),
              ],
            ),
            const SizedBox(height: 6),
            InkText(
              l10n.t(L10nKey.settingsAgentTermuxDesc),
              role: InkTextRole.bodyCompact,
              color: theme.inkSecondary,
            ),
            const SizedBox(height: 10),
            _buildActions(context, l10n, controller.androidTermuxStatus),
          ],
        ),
      ),
    );
  }
}

/// Android background readiness, battery, and notification permission rows.
List<Widget> buildAndroidPowerSettingsRows(
  FolioController ctrl,
  BistreLocalizationController l10n,
) => <Widget>[
  SettingsToggleRow(
    anchorKey: 'agent.android_keep_ready',
    label: l10n.t(L10nKey.settingsSleepAndroidKeepReady),
    description: l10n.t(L10nKey.settingsSleepAndroidKeepReadyDesc),
    value: ctrl.androidKeepReadyInBackground,
    reduceMotionOverride: ctrl.reduceMotionOverride,
    onChanged: (v) => unawaited(ctrl.setAndroidKeepReadyInBackground(v)),
  ),
  BistreSettingRow(
    anchorKey: 'agent.android_battery',
    label: l10n.t(L10nKey.settingsSleepAndroidBattery),
    trailing: ctrl.powerStatus.androidBatteryUnrestricted
        ? BistreStatusNote(label: l10n.t(L10nKey.settingsSleepAndroidBatteryOk))
        : EngravedButton(
            label: l10n.t(L10nKey.settingsSleepAndroidBatteryAllow),
            compact: true,
            onPressed: () =>
                unawaited(ctrl.requestAndroidBatteryUnrestricted()),
          ),
  ),
  for (final (show, labelKey, btnKey, onTap)
      in <(bool, L10nKey, L10nKey, VoidCallback)>[
        (
          !ctrl.androidPowerState.notificationsEnabled,
          L10nKey.settingsSleepAndroidNotifications,
          L10nKey.settingsSleepAndroidNotificationsAllow,
          () => unawaited(ctrl.requestAndroidNotificationPermission()),
        ),
        (
          ctrl.androidPowerState.backgroundRestricted ||
              ctrl.androidPowerState.isStandbyRestricted,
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
