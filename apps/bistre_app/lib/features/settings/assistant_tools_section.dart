import 'package:flutter/widgets.dart';

import '../../design/bistre_controls.dart';
import '../../design/bistre_dropdown.dart';
import '../../design/bistre_theme.dart';
import '../../design/ink_primitives.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../chat/composer_tools_control.dart' show trustPresetDescriptionKey;
import '../shell/assistant_tool_config.dart';

/// Per-assistant `Tools & Agent` override section inside `AssistantsSettingsView`.
/// When custom overrides are off, the assistant inherits global tool settings.
class AssistantToolsSection extends StatelessWidget {
  const AssistantToolsSection({
    super.key,
    required this.value,
    required this.globalTrustPreset,
    required this.reduceMotionOverride,
    required this.onChanged,
  });

  final AssistantToolConfig value;
  final String globalTrustPreset;
  final bool reduceMotionOverride;
  final ValueChanged<AssistantToolConfig> onChanged;

  static const List<(String, L10nKey)> _kTools = <(String, L10nKey)>[
    ('read', L10nKey.settingsAgentToolReadFile),
    ('edit', L10nKey.settingsAgentToolEditFile),
    ('grep', L10nKey.settingsAgentToolGrep),
    ('glob', L10nKey.settingsAgentToolGlob),
    ('shell', L10nKey.settingsAgentToolShell),
    ('web_fetch', L10nKey.settingsAgentToolWebFetch),
    ('web_search', L10nKey.chatToolsWebSearch),
    ('mcp', L10nKey.settingsAgentToolMcp),
  ];

  String _normalizedGlobal() =>
      (globalTrustPreset == 'parchment' ||
          globalTrustPreset == 'parchment_safe')
      ? 'strict'
      : globalTrustPreset;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final enabled = value.hasCustomOverrides;
    final effectivePreset = value.trustPreset ?? _normalizedGlobal();
    final webMode = value.webSearchEndpoint == null
        ? 'global'
        : value.webSearchEndpoint!.trim().isEmpty
        ? 'off'
        : 'auto';

    return BistreSettingsSection(
      title: l10n.t(L10nKey.settingsAssistantToolsHeading),
      children: [
        BistreSettingRow(
          label: l10n.t(L10nKey.settingsAssistantToolsCustomToggle),
          description: l10n.t(L10nKey.settingsAssistantToolsCustomHint),
          trailing: BistreSwitch(
            value: enabled,
            semanticsLabel: l10n.t(L10nKey.settingsAssistantToolsCustomToggle),
            reduceMotionOverride: reduceMotionOverride,
            onChanged: (on) {
              if (!on) {
                onChanged(AssistantToolConfig.empty);
              } else {
                onChanged(
                  value.copyWith(
                    trustPreset: value.trustPreset ?? _normalizedGlobal(),
                  ),
                );
              }
            },
          ),
        ),
        if (enabled) ...[
          BistreSettingRow(
            label: l10n.t(L10nKey.settingsTrustPresetHeading),
            description: l10n.t(trustPresetDescriptionKey(effectivePreset)),
            trailing: BistreDropdown<String>(
              key: const ValueKey<String>('assistant_tool_access_dropdown'),
              semanticsLabel: l10n.t(L10nKey.settingsTrustPresetHeading),
              selected: effectivePreset,
              onSelected: (next) =>
                  onChanged(value.copyWith(trustPreset: next)),
              options: <BistreDropdownOption<String>>[
                BistreDropdownOption<String>(
                  value: 'off',
                  label: l10n.t(L10nKey.settingsTrustOffLabel),
                ),
                BistreDropdownOption<String>(
                  value: 'strict',
                  label: l10n.t(L10nKey.settingsTrustParchment),
                ),
                BistreDropdownOption<String>(
                  value: 'guided_craft',
                  label: l10n.t(L10nKey.settingsTrustGuided),
                ),
                BistreDropdownOption<String>(
                  value: 'unchained_sandbox',
                  label: l10n.t(L10nKey.settingsTrustUnchained),
                ),
              ],
            ),
          ),
          BistreSettingRow(
            label: l10n.t(L10nKey.chatToolsWebSearch),
            trailing: BistreDropdown<String>(
              key: const ValueKey<String>('assistant_web_search_dropdown'),
              semanticsLabel: l10n.t(L10nKey.chatToolsWebSearch),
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
                    value.copyWith(
                      webSearchEndpoint: 'auto',
                      trustPreset: lift,
                    ),
                  );
                }
              },
              options: <BistreDropdownOption<String>>[
                BistreDropdownOption<String>(
                  value: 'global',
                  label: l10n.t(L10nKey.settingsAssistantToolsInherit),
                ),
                BistreDropdownOption<String>(
                  value: 'off',
                  label: l10n.t(L10nKey.settingsAgentPermOff),
                ),
                BistreDropdownOption<String>(
                  value: 'auto',
                  label: l10n.t(L10nKey.settingsAgentWebFreeOss),
                ),
              ],
            ),
          ),
          for (final (toolKey, labelKey) in _kTools)
            BistreSettingRow(
              label: l10n.t(labelKey),
              trailing: BistreDropdown<String>(
                key: ValueKey<String>('assistant_tool_perm_dropdown_$toolKey'),
                semanticsLabel: l10n.t(labelKey),
                selected: value.toolPermissions[toolKey] ?? 'global',
                onSelected: (next) {
                  final nextMap = Map<String, String>.from(
                    value.toolPermissions,
                  );
                  if (next == 'global') {
                    nextMap.remove(toolKey);
                  } else {
                    nextMap[toolKey] = next;
                  }
                  onChanged(value.copyWith(toolPermissions: nextMap));
                },
                options: <BistreDropdownOption<String>>[
                  BistreDropdownOption<String>(
                    value: 'global',
                    label: l10n.t(L10nKey.settingsAssistantToolsInherit),
                  ),
                  BistreDropdownOption<String>(
                    value: 'ask',
                    label: l10n.t(L10nKey.settingsAgentPermAsk),
                  ),
                  BistreDropdownOption<String>(
                    value: 'allow',
                    label: l10n.t(L10nKey.settingsAgentPermAllow),
                  ),
                  BistreDropdownOption<String>(
                    value: 'off',
                    label: l10n.t(L10nKey.settingsAgentPermOff),
                  ),
                ],
              ),
            ),
          Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(16, 4, 16, 12),
            child: InkText(
              l10n.t(L10nKey.settingsAssistantToolsCustomHint),
              role: InkTextRole.captionMeta,
              color: theme.inkMuted,
            ),
          ),
        ],
      ],
    );
  }
}
