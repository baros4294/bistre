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
            bottom: BistreSegmentedControl<String>(
              expand: true,
              selected: effectivePreset,
              onSelected: (next) =>
                  onChanged(value.copyWith(trustPreset: next)),
              options: <BistreSegmentedOption<String>>[
                BistreSegmentedOption<String>(
                  value: 'off',
                  label: l10n.t(L10nKey.settingsTrustOffLabel),
                ),
                BistreSegmentedOption<String>(
                  value: 'strict',
                  label: l10n.t(L10nKey.settingsTrustParchment),
                ),
                BistreSegmentedOption<String>(
                  value: 'guided_craft',
                  label: l10n.t(L10nKey.settingsTrustGuided),
                ),
                BistreSegmentedOption<String>(
                  value: 'unchained_sandbox',
                  label: l10n.t(L10nKey.settingsTrustUnchained),
                ),
              ],
            ),
          ),
          BistreSettingRow(
            label: l10n.t(L10nKey.chatToolsWebSearch),
            trailing: BistreSegmentedControl<String>(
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
              options: <BistreSegmentedOption<String>>[
                BistreSegmentedOption<String>(
                  value: 'global',
                  label: l10n.t(L10nKey.settingsAssistantToolsInherit),
                ),
                BistreSegmentedOption<String>(
                  value: 'off',
                  label: l10n.t(L10nKey.settingsAgentPermOff),
                ),
                BistreSegmentedOption<String>(
                  value: 'auto',
                  label: l10n.t(L10nKey.settingsAgentWebFreeOss),
                ),
              ],
            ),
          ),
          LayoutBuilder(
            builder: (context, constraints) {
              final textDirection = Directionality.of(context);
              final scaler = MediaQuery.textScalerOf(context);
              final globalLabel = l10n.t(L10nKey.settingsAssistantToolsInherit);
              final askLabel = l10n.t(L10nKey.settingsAgentPermAsk);
              final allowLabel = l10n.t(L10nKey.settingsAgentPermAllow);
              final offLabel = l10n.t(L10nKey.settingsAgentPermOff);
              double measureText(String text, TextStyle style) {
                final tp = TextPainter(
                  text: TextSpan(text: text, style: style),
                  textDirection: textDirection,
                  textScaler: scaler,
                  maxLines: 1,
                )..layout();
                return tp.width;
              }

              final labelStyle = BistreTypography.bodyCompact(
                theme.inkPrimary,
                config: theme.typography,
              );
              final segStyle = BistreTypography.captionMeta(
                theme.inkPrimary,
                config: theme.typography,
              );
              // 4 segments (20 px horizontal padding each) + 6 px outer padding + 6 px gaps + 2 px border.
              final segWidth =
                  measureText(globalLabel, segStyle) +
                  measureText(askLabel, segStyle) +
                  measureText(allowLabel, segStyle) +
                  measureText(offLabel, segStyle) +
                  94;
              var widestLabel = 0.0;
              for (final (_, labelKey) in _kTools) {
                final w = measureText(l10n.t(labelKey), labelStyle);
                if (w > widestLabel) widestLabel = w;
              }
              final rowInnerWidth =
                  constraints.maxWidth - (BistreSpacing.s16 * 2) - 2;
              final useCompactDropdown =
                  widestLabel + 16 + segWidth > rowInnerWidth;

              void setToolPerm(String toolKey, String next) {
                final nextMap = Map<String, String>.from(value.toolPermissions);
                if (next == 'global') {
                  nextMap.remove(toolKey);
                } else {
                  nextMap[toolKey] = next;
                }
                onChanged(value.copyWith(toolPermissions: nextMap));
              }

              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var i = 0; i < _kTools.length; i++) ...[
                    if (i > 0) const FolioDivider(),
                    BistreSettingRow(
                      label: l10n.t(_kTools[i].$2),
                      forceStacked: useCompactDropdown ? null : false,
                      trailing: useCompactDropdown
                          ? BistreDropdown<String>(
                              semanticsLabel: l10n.t(_kTools[i].$2),
                              selected:
                                  value.toolPermissions[_kTools[i].$1] ??
                                  'global',
                              onSelected: (next) =>
                                  setToolPerm(_kTools[i].$1, next),
                              options: <BistreDropdownOption<String>>[
                                BistreDropdownOption<String>(
                                  value: 'global',
                                  label: globalLabel,
                                ),
                                BistreDropdownOption<String>(
                                  value: 'ask',
                                  label: askLabel,
                                ),
                                BistreDropdownOption<String>(
                                  value: 'allow',
                                  label: allowLabel,
                                ),
                                BistreDropdownOption<String>(
                                  value: 'off',
                                  label: offLabel,
                                ),
                              ],
                            )
                          : BistreSegmentedControl<String>(
                              selected:
                                  value.toolPermissions[_kTools[i].$1] ??
                                  'global',
                              onSelected: (next) =>
                                  setToolPerm(_kTools[i].$1, next),
                              options: <BistreSegmentedOption<String>>[
                                BistreSegmentedOption<String>(
                                  value: 'global',
                                  label: globalLabel,
                                ),
                                BistreSegmentedOption<String>(
                                  value: 'ask',
                                  label: askLabel,
                                ),
                                BistreSegmentedOption<String>(
                                  value: 'allow',
                                  label: allowLabel,
                                ),
                                BistreSegmentedOption<String>(
                                  value: 'off',
                                  label: offLabel,
                                ),
                              ],
                            ),
                    ),
                  ],
                ],
              );
            },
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
