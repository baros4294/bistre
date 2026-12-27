import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/power_guard_host.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/schema_settings_sheet.dart';
import '../shared/settings_rows.dart';
import '../shell/android_setup_modals.dart';
import 'android_termux_bridge_card.dart';

/// Background survival, keep-awake, and unattended approval policy section for Agent > Background.
Widget buildAgentSleepSection(
  BuildContext context, {
  required FolioController ctrl,
  required BistreLocalizationController l10n,
}) {
  final isAndroid = BistrePowerGuardHost.isAndroid;
  final exclude = <String>{
    if (!ctrl.powerStatus.daemonConnected) 'daemon_keep_alive_when_active',
    if (isAndroid) 'android_keep_ready',
  };
  return SchemaSettingsSheet(
    controller: ctrl,
    sectionIds: const ['agent.sleep'],
    excludeRowIds: exclude,
    sectionExtraChildren: {
      if (isAndroid) 'agent.sleep': buildAndroidPowerSettingsRows(ctrl, l10n),
    },
  );
}

/// Computer Use, Phone Use, and Android Termux bridge controls for Agent > Device Control.
List<Widget> buildAgentDeviceSection(
  BuildContext context, {
  required FolioController ctrl,
  required BistreLocalizationController l10n,
  required ValueChanged<bool> onTogglePhoneUse,
  required ValueChanged<bool> onToggleTermux,
  required VoidCallback onRequestTermuxGrant,
}) {
  final isAndroid = BistrePowerGuardHost.isAndroid;
  final hideComputerUse =
      Platform.isLinux &&
      (Platform.environment['WAYLAND_DISPLAY'] ?? '').isNotEmpty;
  return [
    SchemaSettingsSheet(
      controller: ctrl,
      sectionIds: const ['agent.device'],
      excludeRowIds: isAndroid
          ? const {'termux_bridge_enabled'}
          : const <String>{},
      customRowBuilders: {
        if (!hideComputerUse)
          'computer_use_enabled': (ctx) =>
              _phoneUseRow(ctx, ctrl, l10n, isAndroid, onTogglePhoneUse),
      },
      sectionExtraChildren: {
        if (isAndroid)
          'agent.device': [
            _phoneUseRow(context, ctrl, l10n, true, onTogglePhoneUse),
          ],
      },
    ),
    if (isAndroid)
      AndroidTermuxBridgeCard(
        controller: ctrl,
        onToggle: onToggleTermux,
        onRequestGrant: onRequestTermuxGrant,
      ),
  ];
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
        : (ctrl.hostHandoffController.androidAccessibilityStatus.enabled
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
