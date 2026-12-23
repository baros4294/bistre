import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/layout/formatters.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/composer/composer_tools_control.dart'
    show trustPresetDescriptionKey;
import '../../shell/controller/assistant_tool_config.dart';
import '../shell/settings_rows.dart';

const List<(String, L10nKey)> _kAssistantOverrideTools = <(String, L10nKey)>[
  ('read', L10nKey.settingsAgentToolReadFile),
  ('edit', L10nKey.settingsAgentToolEditFile),
  ('grep', L10nKey.settingsAgentToolGrep),
  ('glob', L10nKey.settingsAgentToolGlob),
  ('shell', L10nKey.settingsAgentToolShell),
  ('web_fetch', L10nKey.settingsAgentToolWebFetch),
  ('web_search', L10nKey.chatToolsWebSearch),
  ('mcp', L10nKey.settingsAgentToolMcp),
];

/// Per-assistant `Tools & Agent` override section inside `AssistantsSettingsView`.
/// When custom overrides are off, the assistant inherits global tool settings.
Widget buildAssistantToolsSection(
  BistreLocalizationController l10n, {
  required AssistantToolConfig value,
  required String globalTrustPreset,
  required bool reduceMotionOverride,
  required ValueChanged<AssistantToolConfig> onChanged,
}) {
  final enabled = value.hasCustomOverrides;
  final effectivePreset =
      value.trustPreset ?? normalizeTrustPreset(globalTrustPreset);
  final webMode = value.webSearchEndpoint == null
      ? 'global'
      : value.webSearchEndpoint!.trim().isEmpty
      ? 'off'
      : 'auto';
  final toolPermOpts = settingsDropdownOptions(l10n, const [
    ('global', L10nKey.settingsAssistantToolsInherit),
    ('ask', L10nKey.settingsAgentPermAsk),
    ('allow', L10nKey.settingsAgentPermAllow),
    ('off', L10nKey.settingsAgentPermOff),
  ]);

  return BistreSettingsSection(
    title: l10n.t(L10nKey.settingsAssistantToolsHeading),
    children: [
      SettingsToggleRow(
        anchorKey: 'assistants.custom_tools',
        label: l10n.t(L10nKey.settingsAssistantToolsCustomToggle),
        description: l10n.t(L10nKey.settingsAssistantToolsCustomHint),
        value: enabled,
        reduceMotionOverride: reduceMotionOverride,
        onChanged: (on) => onChanged(
          on
              ? value.copyWith(
                  trustPreset:
                      value.trustPreset ??
                      normalizeTrustPreset(globalTrustPreset),
                )
              : AssistantToolConfig.empty,
        ),
      ),
      if (enabled) ...[
        SettingsDropdownRow(
          dropdownKey: const ValueKey('assistant_tool_access_dropdown'),
          label: l10n.t(L10nKey.settingsTrustPresetHeading),
          description: l10n.t(trustPresetDescriptionKey(effectivePreset)),
          selected: normalizeTrustPreset(effectivePreset),
          onSelected: (next) => onChanged(value.copyWith(trustPreset: next)),
          options: trustPresetOptions(l10n),
        ),
        SettingsDropdownRow(
          dropdownKey: const ValueKey('assistant_web_search_dropdown'),
          label: l10n.t(L10nKey.chatToolsWebSearch),
          selected: webMode,
          onSelected: (next) {
            if (next == 'global') {
              onChanged(value.copyWith(webSearchEndpoint: null));
            } else if (next == 'off') {
              onChanged(value.copyWith(webSearchEndpoint: ''));
            } else {
              final lift = effectivePreset == 'off'
                  ? 'guided_craft'
                  : value.trustPreset;
              onChanged(
                value.copyWith(webSearchEndpoint: 'auto', trustPreset: lift),
              );
            }
          },
          options: settingsDropdownOptions(l10n, const [
            ('global', L10nKey.settingsAssistantToolsInherit),
            ('off', L10nKey.settingsAgentPermOff),
            ('auto', L10nKey.settingsAgentWebFree),
          ]),
        ),
        for (final (toolKey, labelKey) in _kAssistantOverrideTools)
          SettingsDropdownRow(
            dropdownKey: ValueKey('assistant_tool_perm_dropdown_$toolKey'),
            label: l10n.t(labelKey),
            selected: value.toolPermissions[toolKey] ?? 'global',
            onSelected: (next) {
              final nextMap = Map<String, String>.from(value.toolPermissions);
              if (next == 'global') {
                nextMap.remove(toolKey);
              } else {
                nextMap[toolKey] = next;
              }
              onChanged(value.copyWith(toolPermissions: nextMap));
            },
            options: toolPermOpts,
          ),
        BistreSpacing.steb(16, 4, 16, 12).pad(
          InkText.caption(l10n.t(L10nKey.settingsAssistantToolsCustomHint)),
        ),
      ],
    ],
  );
}

/// Optional milli-scaled parameter slider row (e.g. temperature, top-p) for
/// `AssistantsSettingsView`.
Widget buildAssistantMilliSliderRow(
  BistreLocalizationController l10n, {
  String? anchorKey,
  required L10nKey labelKey,
  required int? milli,
  required int defaultMilli,
  required double min,
  required double max,
  required bool reduceMotionOverride,
  required ValueChanged<int?> onChanged,
}) {
  final val = (milli ?? defaultMilli) / 1000.0;
  final label = l10n.t(labelKey);
  return SettingsToggleRow(
    anchorKey: anchorKey,
    label: label,
    description: milli != null
        ? val.toStringAsFixed(2)
        : l10n.t(L10nKey.settingsAssistantsModelDefaultNotSent),
    value: milli != null,
    reduceMotionOverride: reduceMotionOverride,
    onChanged: (on) => onChanged(on ? defaultMilli : null),
    bottom: milli != null
        ? BistreSlider(
            value: val,
            min: min,
            max: max,
            step: 0.05,
            semanticsLabel: label,
            onChanged: (v) => onChanged((v * 1000).round()),
          )
        : null,
  );
}
