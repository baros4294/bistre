import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/power_guard_host.dart';
import '../../shell/controller/folio_controller.dart';
import '../shell/android_setup_modals.dart';
import '../shell/settings_rows.dart';
import 'android_termux_bridge_card.dart';

/// Sleep, keep-awake, unattended policy, and computer/phone use section for Agent > MCP & Runtime.
Widget buildAgentSleepSection(
  BuildContext context, {
  required FolioController ctrl,
  required BistreLocalizationController l10n,
  required ValueChanged<bool> onTogglePhoneUse,
}) {
  final tr = l10n.t, s = ctrl.settings;
  final isAndroid = BistrePowerGuardHost.isAndroid;
  void patch(EngineSettings next) =>
      unawaited(ctrl.updateSettings(next, quiet: true));
  return BistreSettingsSection(
    title: tr(L10nKey.settingsSleepSectionTitle),
    subtitle: tr(L10nKey.settingsSleepSectionSubtitle),
    children: [
      settingsToggleRow(
        anchorKey: 'agent.keep_awake',
        label: tr(L10nKey.settingsSleepKeepAwake),
        value: s.keepAwakeWhileRunning,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        onChanged: (v) => patch(s.copyWith(keepAwakeWhileRunning: v)),
      ),
      if (ctrl.powerStatus.daemonConnected)
        settingsToggleRow(
          label: tr(L10nKey.settingsSleepDaemonActive),
          description: tr(L10nKey.settingsSleepDaemonActiveDesc),
          value: s.daemonKeepAliveWhenActive,
          reduceMotionOverride: ctrl.reduceMotionOverride,
          onChanged: (v) => patch(s.copyWith(daemonKeepAliveWhenActive: v)),
        ),
      if (Platform.isWindows)
        settingsToggleRow(
          anchorKey: 'agent.windows_battery',
          label: tr(L10nKey.settingsSleepWindowsBattery),
          description: tr(L10nKey.settingsSleepWindowsBatteryDesc),
          value: s.windowsKeepAwakeOnBattery,
          reduceMotionOverride: ctrl.reduceMotionOverride,
          onChanged: (v) => patch(s.copyWith(windowsKeepAwakeOnBattery: v)),
        ),
      settingsDropdownRow<String>(
        anchorKey: 'agent.unattended_policy',
        dropdownKey: const ValueKey('agent_unattended_policy_dropdown'),
        label: tr(L10nKey.settingsSleepUnattendedPolicy),
        selected: s.unattendedPolicy,
        onSelected: (v) => patch(s.copyWith(unattendedPolicy: v)),
        options: settingsDropdownOptions(l10n, const [
          ('pause_and_notify', L10nKey.settingsSleepPolicyPause),
          ('deny_tier2_and_continue', L10nKey.settingsSleepPolicyDeny),
          ('sandbox_worktree_auto', L10nKey.settingsSleepPolicySandbox),
        ]),
      ),
      if (!(Platform.isLinux &&
          (Platform.environment['WAYLAND_DISPLAY'] ?? '').isNotEmpty))
        _phoneUseRow(context, ctrl, l10n, isAndroid, onTogglePhoneUse),
      if (isAndroid) ...buildAndroidPowerSettingsRows(ctrl, l10n),
    ],
  );
}

Widget _phoneUseRow(
  BuildContext context,
  FolioController ctrl,
  BistreLocalizationController l10n,
  bool isAndroid,
  ValueChanged<bool> onTogglePhoneUse,
) {
  final tr = l10n.t;
  return settingsToggleRow(
    key: const ValueKey('agent_phone_use_row'),
    anchorKey: isAndroid ? 'agent.phone_use' : 'agent.computer_use',
    label: tr(
      isAndroid
          ? L10nKey.settingsAgentPhoneUse
          : L10nKey.settingsAgentComputerUse,
    ),
    description: tr(
      isAndroid
          ? L10nKey.settingsAgentPhoneUseHint
          : L10nKey.settingsAgentComputerUseHint,
    ),
    value: ctrl.uiPrefs.computerUseEnabled,
    reduceMotionOverride: ctrl.reduceMotionOverride,
    onChanged: onTogglePhoneUse,
    bottom: !isAndroid
        ? null
        : (ctrl.androidAccessibilityStatus.enabled
                  ? BistreStatusNote(
                      label: tr(L10nKey.settingsAgentPhoneUseEnabled),
                    )
                  : EngravedButton(
                      label: tr(L10nKey.settingsAgentPhoneUseSetup),
                      compact: true,
                      onPressed: () => unawaited(
                        showAndroidPhoneUseSetupModal(
                          context,
                          controller: ctrl,
                        ),
                      ),
                    ))
              .align(AlignmentDirectional.centerStart),
  );
}
