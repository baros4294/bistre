import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

/// Labeled single-line text input with optional reveal toggle for [ProviderQuickSetupCard].
class QuickSetupField extends StatelessWidget {
  const QuickSetupField({
    super.key,
    required this.inputKey,
    required this.controller,
    required this.focusNode,
    required this.label,
    required this.placeholder,
    required this.onChanged,
    required this.onSubmitted,
    this.revealed,
    this.toggleKey,
    this.onToggle,
  });

  final String inputKey;
  final TextEditingController controller;
  final FocusNode focusNode;
  final String label;
  final String placeholder;
  final ValueChanged<String> onChanged;
  final VoidCallback onSubmitted;
  final bool? revealed;
  final String? toggleKey;
  final VoidCallback? onToggle;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return Column(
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
                    revealed!
                        ? L10nKey.providerActionHideKey
                        : L10nKey.providerActionShowKey,
                  ),
                  onPressed: onToggle,
                ),
        ),
      ],
    );
  }
}

/// Curated local-server preset chip row (`Ollama`, `LM Studio`, `vLLM`, `Custom`).
class QuickSetupPresetSelector extends StatelessWidget {
  const QuickSetupPresetSelector({
    super.key,
    required this.presets,
    required this.activeSlug,
    required this.onSelected,
  });

  final List<EngineProviderPreset> presets;
  final String? activeSlug;
  final ValueChanged<EngineProviderPreset> onSelected;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return Column(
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
  }
}

/// Spatially stable inline error slot for [ProviderQuickSetupCard].
class QuickSetupErrorBanner extends StatelessWidget {
  const QuickSetupErrorBanner({super.key, required this.message});

  final String? message;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return ConstrainedBox(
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
                      message!,
                      role: InkTextRole.captionMeta,
                      color: theme.statusErr,
                    ),
                  ),
                ],
              ),
            ),
    );
  }
}

/// Quiet text-link action used in [ProviderQuickSetupCard]'s footer.
class QuickSetupFooterLink extends StatelessWidget {
  const QuickSetupFooterLink({
    super.key,
    required this.linkKey,
    required this.label,
    required this.onTap,
  });

  final Key linkKey;
  final String label;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return TapTargetExpander(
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
            border: focused
                ? Border.all(color: theme.accentBrass, width: 2)
                : null,
          ),
          child: Padding(
            padding: const EdgeInsetsDirectional.all(BistreSpacing.s4),
            child: InkText(
              label,
              role: InkTextRole.labelStrong,
              color: hovered && onTap != null
                  ? theme.inkPrimary
                  : theme.inkMuted,
            ),
          ),
        ),
      ),
    );
  }
}
