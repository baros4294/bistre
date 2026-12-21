import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

/// Labeled single-line text input with optional reveal toggle for [ProviderQuickSetupCard].
Widget buildQuickSetupField(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required String inputKey,
  required TextEditingController controller,
  required FocusNode focusNode,
  required String label,
  required String placeholder,
  String? errorText,
  required ValueChanged<String> onChanged,
  required VoidCallback onSubmitted,
  bool? revealed,
  String? toggleKey,
  VoidCallback? onToggle,
}) => Column(
  crossAxisAlignment: CrossAxisAlignment.stretch,
  children: [
    InkText(label, role: InkTextRole.labelStrong, color: theme.inkPrimary),
    const SizedBox(height: BistreSpacing.s8),
    QuillInput(
      key: Key(inputKey),
      controller: controller,
      focusNode: focusNode,
      placeholder: placeholder,
      semanticsLabel: label,
      errorText: errorText,
      obscureText: revealed == false,
      maxLines: 1,
      onChanged: onChanged,
      onSubmitted: onSubmitted,
      trailing: onToggle == null
          ? null
          : BistreIconButton(
              key: Key(toggleKey!),
              icon: revealed! ? BistreUiIcon.eyeOff : BistreUiIcon.eye,
              size: 16,
              dimension: 28,
              semanticsLabel: l10n.t(
                revealed
                    ? L10nKey.providerActionHideKey
                    : L10nKey.providerActionShowKey,
              ),
              onPressed: onToggle,
            ),
    ),
  ],
);

/// Starter provider chip row + local/custom server option for [ProviderQuickSetupCard].
Widget buildQuickSetupProviderChips(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required List<EngineProvider> starters,
  required EngineProvider? selected,
  required String customId,
  required ValueChanged<String> onSelected,
}) => Wrap(
  spacing: BistreSpacing.s8,
  runSpacing: BistreSpacing.s8,
  children: [
    for (final p in starters)
      InkChip(
        key: ValueKey('quick_setup_chip_${p.id}'),
        label: p.name,
        tooltip: l10n.t(L10nKey.providerSetupStarterHint, <String, Object?>{
          'provider': p.name,
        }),
        selected: selected?.id == p.id,
        leading: LabIcon(
          iconSlug: p.iconSlug,
          customIconPath: p.customIconPath,
          dialect: p.dialect,
          providerName: p.name,
          size: 15,
        ),
        onSelected: () => onSelected(p.id),
      ),
    InkChip(
      key: const ValueKey('quick_setup_chip_custom'),
      label: l10n.t(L10nKey.providerSetupLocalOption),
      tooltip: l10n.t(L10nKey.providerSetupLocalOptionHint),
      selected: selected == null,
      leading: BistreIcon(
        BistreUiIcon.server,
        size: 14,
        color: selected == null ? theme.accentBrass : theme.inkSecondary,
      ),
      onSelected: () => onSelected(customId),
    ),
  ],
);

/// Curated local-server preset chip row (`Ollama`, `LM Studio`, `vLLM`, `Custom`).
Widget buildQuickSetupPresetSelector(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required List<EngineProviderPreset> presets,
  required String? activeSlug,
  required ValueChanged<EngineProviderPreset> onSelected,
}) => Column(
  crossAxisAlignment: CrossAxisAlignment.stretch,
  children: [
    InkText(
      l10n.t(L10nKey.providerSetupServerPreset),
      role: InkTextRole.captionMeta,
      color: theme.inkMuted,
    ),
    const SizedBox(height: BistreSpacing.s8),
    Wrap(
      spacing: BistreSpacing.s8,
      runSpacing: BistreSpacing.s8,
      children: [
        for (final preset in presets)
          InkChip(
            key: ValueKey(
              'quick_setup_preset_${preset.iconSlug == 'server' ? 'custom' : preset.iconSlug}',
            ),
            label: preset.name,
            selected: activeSlug == preset.iconSlug,
            onSelected: () => onSelected(preset),
          ),
      ],
    ),
  ],
);

/// Spatially stable inline error slot for [ProviderQuickSetupCard].
Widget buildQuickSetupErrorBanner(BistreThemeData theme, String? message) =>
    ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 20),
      child: message == null
          ? const SizedBox.shrink()
          : Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsetsDirectional.only(top: 7),
                  child: BistreIcon(
                    BistreUiIcon.info,
                    size: 14,
                    color: theme.statusErr,
                  ),
                ),
                const SizedBox(width: BistreSpacing.s8),
                Expanded(child: QuillInlineError(message: message)),
              ],
            ),
    );

/// Quiet text-link action used in [ProviderQuickSetupCard]'s footer.
Widget buildQuickSetupFooterLink(
  BistreThemeData theme,
  Key linkKey,
  String label,
  VoidCallback? onTap,
) => TapTargetExpander(
  minSize: minTapTarget,
  child: BistreInteractive(
    key: linkKey,
    enabled: onTap != null,
    onTap: onTap,
    semanticsLabel: label,
    pressScale: 0.97,
    hoverScale: 1.01,
    builder: (_, hovered, focused) => DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BistreRadius.control,
        border: focused ? Border.all(color: theme.accentBrass, width: 2) : null,
      ),
      child: Padding(
        padding: const EdgeInsetsDirectional.all(BistreSpacing.s4),
        child: InkText(
          label,
          role: InkTextRole.labelStrong,
          color: hovered && onTap != null ? theme.inkPrimary : theme.inkMuted,
        ),
      ),
    ),
  ),
);
