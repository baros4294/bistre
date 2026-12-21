import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart'
    show BistreSettingRow, BistreSlider;
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/font_manager.dart';
import '../shell/settings_helpers.dart' show SettingsHoverTile;
import '../shell/settings_rows.dart';

class AccentSwatchPill extends StatelessWidget {
  const AccentSwatchPill({
    super.key,
    required this.label,
    required this.swatch,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final Color swatch;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return TapTargetExpander(
      minSize: minTapTarget,
      child: SettingsHoverTile(
        label: label,
        selected: selected,
        borderRadius: BistreRadius.full,
        onTap: onTap,
        builder: (_, hovered) => DecoratedBox(
          decoration: BoxDecoration(
            color: selected
                ? theme.bgSurface
                : (hovered ? theme.hoverTint : theme.bgCanvas),
            borderRadius: BistreRadius.full,
            border: Border.all(
              color: selected ? swatch : theme.borderHairline,
              width: selected ? 1.5 : 1,
            ),
          ),
          child: Padding(
            padding: const EdgeInsetsDirectional.symmetric(
              horizontal: 10,
              vertical: 6,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox.square(
                  dimension: 12,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: swatch,
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
                const SizedBox(width: 7),
                Flexible(
                  child: InkText(
                    label,
                    role: InkTextRole.captionMeta,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    color: selected ? theme.inkPrimary : theme.inkSecondary,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Live Typography & Theme Preview Card displayed above the fold in Appearance Settings.
class AppearancePreviewCard extends StatelessWidget {
  const AppearancePreviewCard({super.key});

  static const String _kPreviewCode =
      'let total = MoneyMicros(1_000_000); // exact integer USD';

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return FolioSurface(
      tone: FolioTone.elevated,
      padding: const EdgeInsetsDirectional.all(20),
      borderRadius: 14,
      boxShadow: theme.cardShadow,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkText(
            l10n.t(L10nKey.settingsAppearancePreviewTitle),
            role: InkTextRole.captionMeta,
            color: theme.accentBrass,
          ),
          const SizedBox(height: 10),
          InkText(l10n.t(L10nKey.settingsAppearancePreviewBody)),
          const SizedBox(height: 12),
          DecoratedBox(
            decoration: BoxDecoration(
              color: theme.bgSurface,
              borderRadius: BistreRadius.control,
              border: Border.all(color: theme.borderHairline),
            ),
            child: Padding(
              padding: const EdgeInsetsDirectional.symmetric(
                horizontal: 12,
                vertical: 9,
              ),
              child: Directionality(
                textDirection: TextDirection.ltr,
                child: InkText(
                  _kPreviewCode,
                  role: InkTextRole.codeBlock,
                  color: theme.inkPrimary,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Searchable font picker list for bundled and installed system fonts.
class AppearanceFontPickerList extends StatelessWidget {
  const AppearanceFontPickerList({
    super.key,
    required this.fonts,
    required this.filterCtrl,
    required this.filterFocus,
    required this.filter,
    required this.selectedFamily,
    required this.onFilterChanged,
    required this.onReset,
    required this.onBrowse,
    required this.onPickFont,
  });

  final List<LocalFontEntry> fonts;
  final TextEditingController filterCtrl;
  final FocusNode filterFocus;
  final String filter;
  final String selectedFamily;
  final ValueChanged<String> onFilterChanged;
  final VoidCallback onReset;
  final VoidCallback onBrowse;
  final ValueChanged<LocalFontEntry> onPickFont;

  Widget _sectionLabel(String text, Color color, {double top = 2}) => Padding(
    padding: EdgeInsetsDirectional.fromSTEB(6, top, 6, 4),
    child: InkText(text, role: InkTextRole.captionMeta, color: color),
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final visible = filter.isEmpty
        ? fonts
        : fonts
              .where((f) => f.familyName.toLowerCase().contains(filter))
              .toList(growable: false);
    final count = 2 + (visible.isNotEmpty ? 1 + visible.length : 0);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SettingsInputActionBar(
          controller: filterCtrl,
          focusNode: filterFocus,
          placeholder: l10n.t(L10nKey.settingsAppearanceFontSearch),
          actionLabel: l10n.t(L10nKey.settingsAppearanceFontBrowse),
          onChanged: onFilterChanged,
          onSubmit: () {},
          onAction: onBrowse,
        ),
        const SizedBox(height: 8),
        SizedBox(
          height: math.min(
            204.0,
            math.max(72.0, count * 34.0 * textScaleOf(context)),
          ),
          child: ScrollEdgeFade(
            fadeColor: theme.bgElevated,
            child: ListView.builder(
              itemCount: count,
              itemBuilder: (_, i) {
                if (i == 0) {
                  return _sectionLabel(
                    l10n.t(L10nKey.settingsAppearanceFontsBundled),
                    theme.accentBrass,
                  );
                }
                if (i == 1) {
                  return TapTargetExpander(
                    minSize: minTapTarget,
                    child: SettingsOptionTile(
                      label: l10n.t(L10nKey.settingsAppearanceFontDefault),
                      selected: selectedFamily.isEmpty,
                      minHeight: 32,
                      onTap: onReset,
                    ),
                  );
                }
                if (i == 2) {
                  return _sectionLabel(
                    l10n.t(L10nKey.settingsAppearanceFontsSystem),
                    theme.inkMuted,
                    top: 8,
                  );
                }
                final f = visible[i - 3];
                return TapTargetExpander(
                  minSize: minTapTarget,
                  child: SettingsOptionTile(
                    label: f.familyName,
                    selected: selectedFamily == f.familyName,
                    minHeight: 32,
                    onTap: () => onPickFont(f),
                  ),
                );
              },
            ),
          ),
        ),
      ],
    );
  }
}

/// Visual gallery of the color theme presets.
class ThemePresetChoices extends StatelessWidget {
  const ThemePresetChoices({
    super.key,
    required this.activePresetId,
    required this.l10n,
    required this.onSelectPreset,
  });

  final String activePresetId;
  final BistreLocalizationController l10n;
  final ValueChanged<String> onSelectPreset;

  static String _presetLabel(BistreLocalizationController l10n, String id) =>
      switch (id) {
        'day' => l10n.t(L10nKey.settingsAppearancePresetWarmSepia),
        'blue_cream' => l10n.t(L10nKey.settingsAppearancePresetBlueCream),
        'night_blue' => l10n.t(L10nKey.settingsAppearancePresetNightBlue),
        'warm_ivory' => l10n.t(L10nKey.settingsAppearancePresetWarmIvory),
        'deep_sepia' => l10n.t(L10nKey.settingsAppearancePresetDeepSepia),
        'night' => l10n.t(L10nKey.settingsAppearancePresetWarmDark),
        'pure_black' => l10n.t(L10nKey.settingsAppearancePresetPureBlack),
        'clean_paper' => l10n.t(L10nKey.settingsAppearancePresetCleanPaper),
        'dark_slate' => l10n.t(L10nKey.settingsAppearancePresetDarkSlate),
        _ => l10n.t(L10nKey.settingsAppearancePresetWarmSepia),
      };

  @override
  Widget build(BuildContext context) {
    final scale = textScaleOf(context);
    final sampleAa = l10n.t(L10nKey.settingsAppearanceThemeSampleAa);
    return LayoutBuilder(
      builder: (context, constraints) {
        final desired = (132.0 * scale).clamp(132.0, 210.0);
        final cardWidth =
            constraints.hasBoundedWidth && constraints.maxWidth < desired
            ? constraints.maxWidth
            : desired;
        final theme = BistreTheme.of(context);
        return Wrap(
          spacing: BistreSpacing.s8,
          runSpacing: BistreSpacing.s8,
          children: [
            for (final preset in BistreThemePreset.presets)
              _themePreviewCard(
                theme,
                preset: preset,
                label: _presetLabel(l10n, preset.id),
                sampleAa: sampleAa,
                width: cardWidth,
                selected: activePresetId == preset.id,
                onTap: () => onSelectPreset(preset.id),
              ),
          ],
        );
      },
    );
  }
}

/// Miniature preview of the app in [preset]: sidebar strip, page, sample letters, and accent rule.
Widget _themePreviewCard(
  BistreThemeData theme, {
  required BistreThemePreset preset,
  required String label,
  required String sampleAa,
  required double width,
  required bool selected,
  required VoidCallback onTap,
}) {
  final preview = preset.theme;
  return PressFeedback(
    pressScale: 0.97,
    hoverScale: 1.01,
    child: Semantics(
      selected: selected,
      child: PressableArea(
        label: label,
        borderRadius: BistreRadius.card,
        onPressed: onTap,
        child: ExcludeSemantics(
          child: SizedBox(
            width: width,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: theme.bgElevated,
                borderRadius: BistreRadius.card,
                border: Border.all(
                  color: selected ? theme.accentWax : theme.borderHairline,
                  width: selected ? 1.5 : 1,
                ),
              ),
              child: Padding(
                padding: const EdgeInsetsDirectional.all(6),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    ClipRRect(
                      borderRadius: BistreRadius.chip,
                      child: ColoredBox(
                        color: preview.bgCanvas,
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(minHeight: 56),
                          child: IntrinsicHeight(
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                SizedBox(
                                  width: 24,
                                  child: ColoredBox(color: preview.bgSurface),
                                ),
                                Expanded(
                                  child: Padding(
                                    padding: const EdgeInsetsDirectional.all(8),
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      mainAxisAlignment:
                                          MainAxisAlignment.center,
                                      children: [
                                        InkText(
                                          sampleAa,
                                          role: InkTextRole.labelStrong,
                                          color: preview.inkPrimary,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                        const SizedBox(height: 5),
                                        SizedBox(
                                          width: 40,
                                          height: 4,
                                          child: DecoratedBox(
                                            decoration: BoxDecoration(
                                              color: preview.accentWax,
                                              borderRadius: BistreRadius.full,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 6),
                    Padding(
                      padding: const EdgeInsetsDirectional.symmetric(
                        horizontal: 2,
                      ),
                      child: InkText(
                        label,
                        role: InkTextRole.captionMeta,
                        color: selected ? theme.accentWax : theme.inkPrimary,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

/// A slider setting row showing its formatted value and optional Reset button.
Widget appearanceSliderSettingRow({
  required BistreThemeData theme,
  required BistreLocalizationController l10n,
  required String label,
  required String valueText,
  required double value,
  required double min,
  required double max,
  required double step,
  required VoidCallback? onReset,
  required ValueChanged<double> onChanged,
  String? anchorKey,
}) => BistreSettingRow(
  anchorKey: anchorKey,
  label: label,
  trailing: Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      InkText(
        valueText,
        role: InkTextRole.captionMeta,
        color: theme.inkSecondary,
      ),
      if (onReset != null) ...[
        const SizedBox(width: 8),
        EngravedButton(
          label: l10n.t(L10nKey.settingsAppearanceFontReset),
          compact: true,
          onPressed: onReset,
        ),
      ],
    ],
  ),
  bottom: BistreSlider(
    value: value,
    min: min,
    max: max,
    step: step,
    semanticsLabel: label,
    onChanged: onChanged,
  ),
);

/// Localized label for a built-in accent preset identifier.
String appearanceAccentLabel(BistreLocalizationController l10n, String id) =>
    switch (id) {
      'brass' => l10n.t(L10nKey.settingsAppearanceAccentBrass),
      'pine' => l10n.t(L10nKey.settingsAppearanceAccentPine),
      'cobalt' => l10n.t(L10nKey.settingsAppearanceAccentCobalt),
      'plum' => l10n.t(L10nKey.settingsAppearanceAccentPlum),
      _ => l10n.t(L10nKey.settingsAppearanceAccentWax),
    };
