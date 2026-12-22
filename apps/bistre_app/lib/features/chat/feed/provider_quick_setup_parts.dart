import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../settings/shell/settings_helpers.dart' show providerLabIcon;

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
        tooltip: l10n.t(L10nKey.providerSetupStarterHint, {'provider': p.name}),
        selected: selected?.id == p.id,
        leading: providerLabIcon(p, size: 15),
        onSelected: () => onSelected(p.id),
      ),
    InkChip(
      key: const ValueKey('quick_setup_chip_custom'),
      label: l10n.t(L10nKey.providerSetupLocalOption),
      tooltip: l10n.t(L10nKey.providerSetupLocalOptionHint),
      selected: selected == null,
      leading: BistreUiIcon.server.glyph(
        14,
        selected == null ? theme.accentBrass : theme.inkSecondary,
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
  spacing: BistreSpacing.s8,
  children: [
    InkText.caption(
      l10n.t(L10nKey.providerSetupServerPreset),
      color: theme.inkMuted,
    ),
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
    (message == null
            ? const SizedBox.shrink()
            : Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: BistreSpacing.s8,
                children: [
                  BistreSpacing.only(t: 7)
                      .pad(BistreUiIcon.info.glyph(14, theme.statusErr)),
                  QuillInlineError(message: message).exp,
                ],
              ))
        .constrain(minHeight: 20);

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
    builder: (_, hovered, focused) => bistrePanel(
      null,
      border: focused ? theme.accentBrass : null,
      borderWidth: 2,
      child: const EdgeInsetsDirectional.all(BistreSpacing.s4).pad(
        InkText.label(
          label,
          color: hovered && onTap != null ? theme.inkPrimary : theme.inkMuted,
        ),
      ),
    ),
  ),
);
