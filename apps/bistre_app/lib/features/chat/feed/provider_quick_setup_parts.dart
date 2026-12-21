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
          : Semantics(
              liveRegion: true,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  BistreIcon(
                    BistreUiIcon.info,
                    size: 14,
                    color: theme.statusErr,
                  ),
                  const SizedBox(width: BistreSpacing.s8),
                  Expanded(
                    child: InkText(
                      message,
                      role: InkTextRole.captionMeta,
                      color: theme.statusErr,
                    ),
                  ),
                ],
              ),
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
