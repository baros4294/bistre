import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../settings/shell/settings_helpers.dart' show providerLabIcon;

/// Searchable vertical provider dropdown + local/custom server option for [ProviderQuickSetupCard].
Widget buildQuickSetupProviderSelector(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required List<EngineProvider> starters,
  required EngineProvider? selected,
  required String customId,
  required ValueChanged<String> onSelected,
  bool reduceMotionOverride = false,
}) => bistreColumn([
  InkText.label(
    l10n.t(L10nKey.settingsAssistantsDefaultProvider),
    color: theme.inkPrimary,
  ),
  BistreDropdown<String>(
    key: const ValueKey('quick_setup_provider_dropdown'),
    semanticsLabel: l10n.t(L10nKey.settingsAssistantsDefaultProvider),
    selected: selected?.id ?? customId,
    expand: true,
    alignStart: true,
    formField: true,
    searchable: true,
    reduceMotionOverride: reduceMotionOverride,
    onSelected: onSelected,
    options: [
      for (final p in starters)
        BistreDropdownOption<String>(
          value: p.id,
          label: p.name,
          leading: providerLabIcon(p, size: 15),
          searchTerms: <String>[p.id, p.dialect],
        ),
      BistreDropdownOption<String>(
        value: customId,
        label: l10n.t(L10nKey.providerSetupLocalOption),
        leading: BistreUiIcon.server.glyph(14, theme.inkSecondary),
        searchTerms: const <String>['local', 'custom', 'server', 'ollama'],
      ),
    ],
  ),
], spacing: BistreSpacing.s8);

/// Searchable vertical local-server preset dropdown (`Ollama`, `LM Studio`, `vLLM`, `Custom`).
Widget buildQuickSetupPresetSelector(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required List<EngineProviderPreset> presets,
  required String? activeSlug,
  required ValueChanged<EngineProviderPreset> onSelected,
}) {
  final bySlug = {for (final p in presets) p.iconSlug: p};
  final selectedSlug = activeSlug != null && bySlug.containsKey(activeSlug)
      ? activeSlug
      : presets.first.iconSlug;
  return bistreColumn([
    InkText.label(
      l10n.t(L10nKey.providerSetupServerPreset),
      color: theme.inkPrimary,
    ),
    BistreDropdown<String>(
      key: const ValueKey('quick_setup_preset_dropdown'),
      semanticsLabel: l10n.t(L10nKey.providerSetupServerPreset),
      selected: selectedSlug,
      expand: true,
      alignStart: true,
      formField: true,
      searchable: true,
      onSelected: (slug) {
        final preset = bySlug[slug];
        if (preset != null) onSelected(preset);
      },
      options: [
        for (final preset in presets)
          BistreDropdownOption<String>(
            value: preset.iconSlug,
            label: preset.name,
            searchTerms: <String>[preset.iconSlug, preset.defaultBaseUrl],
          ),
      ],
    ),
  ], spacing: BistreSpacing.s8);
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
