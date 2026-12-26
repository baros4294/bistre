import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/overlays/hover_hint.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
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
}) => bistreWrap([
  for (final p in starters)
    _ProviderSelectorChip(
      key: ValueKey('quick_setup_chip_${p.id}'),
      label: p.name,
      tooltip: l10n.t(L10nKey.providerSetupStarterHint, {'provider': p.name}),
      selected: selected?.id == p.id,
      leading: providerLabIcon(p, size: 15),
      onSelected: () => onSelected(p.id),
    ),
  _ProviderSelectorChip(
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
], spacing: BistreSpacing.s8);

/// Curated local-server preset chip row (`Ollama`, `LM Studio`, `vLLM`, `Custom`).
Widget buildQuickSetupPresetSelector(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required List<EngineProviderPreset> presets,
  required String? activeSlug,
  required ValueChanged<EngineProviderPreset> onSelected,
}) => bistreColumn([
  InkText.caption(
    l10n.t(L10nKey.providerSetupServerPreset),
    color: theme.inkMuted,
  ),
  bistreWrap([
    for (final preset in presets)
      _ProviderSelectorChip(
        key: ValueKey(
          'quick_setup_preset_${preset.iconSlug == 'server' ? 'custom' : preset.iconSlug}',
        ),
        label: preset.name,
        selected: activeSlug == preset.iconSlug,
        onSelected: () => onSelected(preset),
      ),
  ], spacing: BistreSpacing.s8),
], spacing: BistreSpacing.s8);

class _ProviderSelectorChip extends StatelessWidget {
  const _ProviderSelectorChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onSelected,
    this.tooltip,
    this.leading,
  });

  final String label;
  final bool selected;
  final VoidCallback onSelected;
  final String? tooltip;
  final Widget? leading;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final soft = !theme.reducedEffects;
    final restingSurface = soft
        ? BistreHsv.blendOver(
            theme.bgSurface.withValues(alpha: theme.isDark ? 0.62 : 0.56),
            theme.bgElevated,
          )
        : theme.bgSurface;
    final selectedSurface = soft
        ? BistreHsv.blendOver(
            theme.accentBrass.withValues(alpha: theme.isDark ? 0.16 : 0.08),
            theme.bgElevated,
          )
        : theme.bgElevated;
    final subtleLift = soft
        ? <BoxShadow>[
            BoxShadow(
              color: theme.inkPrimary.withValues(
                alpha: theme.isDark ? 0.18 : 0.045,
              ),
              blurRadius: 3,
              offset: const Offset(0, 1),
            ),
          ]
        : null;

    return TapTargetExpander(
      minSize: math.max(minTapTarget, 44.0),
      child: HoverHint(
        message: tooltip ?? label,
        child: BistreInteractive(
          onTap: onSelected,
          selected: selected,
          inMutuallyExclusiveGroup: true,
          semanticsLabel: label,
          pressScale: 0.96,
          hoverScale: 1.012,
          builder: (_, hovered, focused) {
            final bg = selected
                ? selectedSurface
                : (hovered
                      ? BistreHsv.blendOver(theme.hoverTint, restingSurface)
                      : restingSurface);
            final border = focused
                ? theme.accentBrass
                : selected
                ? theme.accentBrass
                : (hovered || !soft
                      ? theme.borderControl
                      : theme.borderHairline);
            final shadows = !soft
                ? null
                : selected
                ? (focused
                      ? dualFocusRingShadows(
                          theme,
                          baseShadows: theme.cardShadow,
                        )
                      : theme.cardShadow)
                : subtleLift;
            return EaseDecoration(
              decoration: bistreBox(
                color: bg,
                borderColor: border,
                borderWidth: focused ? 2 : (selected ? 1.5 : 1),
                radius: BistreRadius.control,
                boxShadow: shadows,
              ),
              child: BistreSpacing.xy(BistreSpacing.s12, 7).pad(
                Center(
                  widthFactor: 1,
                  heightFactor: 1,
                  child: bistreRow([
                    if (leading case final lead?) lead,
                    InkText.caption(
                      label,
                      color: selected ? theme.inkPrimary : theme.inkSecondary,
                      fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    ).flexible,
                  ], spacing: 6),
                ),
              ),
            ).constrain(minHeight: 36, minWidth: 36);
          },
        ),
      ),
    );
  }
}

/// Spatially stable inline error slot for [ProviderQuickSetupCard].
Widget buildQuickSetupErrorBanner(BistreThemeData theme, String? message) =>
    (message == null
            ? const SizedBox.shrink()
            : bistreRow(
                [
                  BistreSpacing.only(t: 7)
                      .pad(BistreUiIcon.info.glyph(14, theme.statusErr)),
                  QuillInlineError(message: message).exp,
                ],
                spacing: BistreSpacing.s8,
                max: true,
                crossAxisAlignment: CrossAxisAlignment.start,
              ))
        .constrain(minHeight: 20);

/// Refined secondary action pill used in [ProviderQuickSetupCard]'s footer.
Widget buildQuickSetupFooterLink(
  BistreThemeData theme,
  Key linkKey,
  String label,
  VoidCallback? onTap, {
  bool showChevron = false,
}) => TapTargetExpander(
  minSize: math.max(minTapTarget, 44.0),
  child: BistreInteractive(
    key: linkKey,
    enabled: onTap != null,
    onTap: onTap,
    semanticsLabel: label,
    pressScale: 0.97,
    hoverScale: 1.01,
    builder: (_, hovered, focused) {
      final soft = !theme.reducedEffects;
      final active = onTap != null;
      final baseFill = soft
          ? theme.bgElevated.withValues(alpha: theme.isDark ? 0.72 : 0.85)
          : theme.bgElevated;
      final fill = hovered && active
          ? BistreHsv.blendOver(theme.hoverTint, theme.bgElevated)
          : baseFill;
      final border = focused
          ? theme.accentBrass
          : (hovered && active) || !soft
          ? theme.borderControl
          : theme.borderHairline;
      final fg = active
          ? (hovered ? theme.inkPrimary : theme.inkSecondary)
          : theme.inkMuted;
      return EaseDecoration(
        decoration: bistreBox(
          color: fill,
          radius: BistreRadius.control,
          borderColor: border,
          borderWidth: focused ? 2 : 1,
          boxShadow: soft && hovered && active ? theme.cardShadow : null,
        ),
        child: BistreSpacing.xy(BistreSpacing.s12, 7).pad(
          bistreRow([
            InkText.label(label, color: fg).flexible,
            if (showChevron)
              BistreIcon(
                BistreUiIcon.chevronEnd,
                size: 13,
                color: active ? theme.inkMuted : fg,
              ),
          ], spacing: 6),
        ),
      ).constrain(minHeight: 36);
    },
  ),
);
