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

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final enabled = value.hasCustomOverrides;
    final effectivePreset =
        value.trustPreset ?? normalizeTrustPreset(globalTrustPreset);
    final webMode = value.webSearchEndpoint == null
        ? 'global'
        : value.webSearchEndpoint!.trim().isEmpty
        ? 'off'
        : 'auto';
    final toolPermOpts = settingsDropdownOptions<String>(
      l10n,
      const <(String, L10nKey)>[
        ('global', L10nKey.settingsAssistantToolsInherit),
        ('ask', L10nKey.settingsAgentPermAsk),
        ('allow', L10nKey.settingsAgentPermAllow),
        ('off', L10nKey.settingsAgentPermOff),
      ],
    );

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
          SettingsDropdownRow<String>(
            dropdownKey: const ValueKey<String>(
              'assistant_tool_access_dropdown',
            ),
            label: l10n.t(L10nKey.settingsTrustPresetHeading),
            description: l10n.t(trustPresetDescriptionKey(effectivePreset)),
            selected: normalizeTrustPreset(effectivePreset),
            onSelected: (next) => onChanged(value.copyWith(trustPreset: next)),
            options: trustPresetOptions(l10n),
          ),
          SettingsDropdownRow<String>(
            dropdownKey: const ValueKey<String>(
              'assistant_web_search_dropdown',
            ),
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
            options: settingsDropdownOptions<String>(
              l10n,
              const <(String, L10nKey)>[
                ('global', L10nKey.settingsAssistantToolsInherit),
                ('off', L10nKey.settingsAgentPermOff),
                ('auto', L10nKey.settingsAgentWebFree),
              ],
            ),
          ),
          for (final (toolKey, labelKey) in _kTools)
            SettingsDropdownRow<String>(
              dropdownKey: ValueKey<String>(
                'assistant_tool_perm_dropdown_$toolKey',
              ),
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
