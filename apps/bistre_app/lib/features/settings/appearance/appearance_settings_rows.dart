import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/font_manager.dart';
import '../shell/settings_helpers.dart' show buildSettingsHoverTile;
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
      child: buildSettingsHoverTile(
        label: label,
        selected: selected,
        borderRadius: BistreRadius.full,
        onTap: onTap,
        builder: (_, hovered) => BistreSelectionFrame(
          selected: selected,
          borderRadius: BistreRadius.full,
          backgroundColor: selected
              ? (theme.reducedEffects
                    ? theme.bgSurface
                    : BistreHsv.blendOver(
                        swatch.withValues(alpha: theme.isDark ? 0.16 : 0.10),
                        theme.bgElevated,
                      ))
              : (hovered ? theme.hoverTint : theme.bgCanvas),
          selectedBorderColor: swatch,
          checkColor: theme.inkPrimary,
          padding: BistreSpacing.steb(10, 6, 10, 6),
          child: bistreRow([
            bistreDot(swatch, 12),
            InkText.caption(
              label,
              singleLine: true,
              color: selected ? theme.inkPrimary : theme.inkSecondary,
            ).flexible,
          ], spacing: 7),
        ),
      ),
    );
  }
}

/// Live Theme Preview Card displayed above the fold in Appearance Settings.
class AppearancePreviewCard extends StatelessWidget {
  const AppearancePreviewCard({super.key});

  static const String _kPreviewCode =
      'let total = MoneyMicros(1_000_000); // exact integer USD';

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final compact = textScaleOf(context) >= 1.5;
    return FolioSurface(
      tone: FolioTone.elevated,
      padding: compact
          ? BistreSpacing.xy(12, 10)
          : const EdgeInsetsDirectional.all(20),
      borderRadius: BistreRadius.r14,
      boxShadow: theme.cardShadow,
      child: bistreColumn([
        bistreRow([
          bistreDot(theme.accentBrass, 7),
          InkText.caption(
            l10n.t(L10nKey.settingsAppearancePreviewTitle),
            color: theme.accentBrass,
            fontWeight: FontWeight.w600,
          ),
        ], spacing: 7),
        SizedBox(height: compact ? 4 : 10),
        InkText(l10n.t(L10nKey.settingsAppearancePreviewBody)),
        SizedBox(height: compact ? 6 : 12),
        bistrePanel(
          theme.codeCardSurface,
          radius: BistreRadius.control,
          border: theme.borderHairline,
          padding: BistreSpacing.sym(12, compact ? 7 : 9),
          child: InkText(
            _kPreviewCode,
            role: InkTextRole.codeBlock,
            color: theme.inkPrimary,
          ),
        ),
      ], start: true),
    );
  }
}

/// Searchable font picker list for bundled and installed system fonts.
Widget buildAppearanceFontPickerList(
  BuildContext context, {
  required List<LocalFontEntry> fonts,
  required TextEditingController filterCtrl,
  required FocusNode filterFocus,
  required String filter,
  required String selectedFamily,
  required ValueChanged<String> onFilterChanged,
  required VoidCallback onReset,
  required VoidCallback onBrowse,
  required ValueChanged<LocalFontEntry> onPickFont,
}) {
  final theme = BistreTheme.of(context), l10n = BistreLocalizations.of(context);
  Widget sectionLabel(String text, Color color, {double top = 2}) =>
      BistreSpacing.steb(6, top, 6, 4).pad(InkText.caption(text, color: color));
  final visible = filter.isEmpty
      ? fonts
      : fonts
            .where((f) => f.familyName.toLowerCase().contains(filter))
            .toList(growable: false);
  final count = 2 + (visible.isNotEmpty ? 1 + visible.length : 0);
  return bistreColumn([
    SettingsInputActionBar(
      controller: filterCtrl,
      focusNode: filterFocus,
      placeholder: l10n.t(L10nKey.settingsAppearanceFontSearch),
      actionLabel: l10n.t(L10nKey.settingsAppearanceFontBrowse),
      onChanged: onFilterChanged,
      onSubmit: () {},
      onAction: onBrowse,
    ),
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
            Widget tile(String label, bool sel, VoidCallback onTap) =>
                TapTargetExpander(
                  minSize: minTapTarget,
                  child: buildSettingsOptionTile(
                    context,
                    label: label,
                    selected: sel,
                    minHeight: 32,
                    onTap: onTap,
                  ),
                );
            return switch (i) {
              0 => sectionLabel(
                l10n.t(L10nKey.settingsAppearanceFontsBundled),
                theme.accentBrass,
              ),
              1 => tile(
                l10n.t(L10nKey.settingsAppearanceFontDefault),
                selectedFamily.isEmpty,
                onReset,
              ),
              2 => sectionLabel(
                l10n.t(L10nKey.settingsAppearanceFontsSystem),
                theme.inkMuted,
                top: 8,
              ),
              _ => tile(
                visible[i - 3].familyName,
                selectedFamily == visible[i - 3].familyName,
                () => onPickFont(visible[i - 3]),
              ),
            };
          },
        ),
      ),
    ),
  ], spacing: 8);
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
      l10n.t(switch (id) {
        'deep_sepia' => L10nKey.settingsAppearancePresetDeepSepia,
        'night' => L10nKey.settingsAppearancePresetWarmDark,
        'pure_black' => L10nKey.settingsAppearancePresetPureBlack,
        _ => L10nKey.settingsAppearancePresetWarmSepia,
      });

  @override
  Widget build(BuildContext context) {
    final minCard = (128.0 * textScaleOf(context)).clamp(128.0, 200.0),
        sampleAa = l10n.t(L10nKey.settingsAppearanceThemeSampleAa),
        theme = BistreTheme.of(context);
    const gap = BistreSpacing.s8;
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxW = constraints.maxWidth;
        final cols = !maxW.isFinite || maxW >= minCard * 4 + gap * 3
            ? 4
            : maxW >= minCard * 2 + gap
            ? 2
            : 1;
        final cardW = maxW.isFinite
            ? ((maxW - gap * (cols - 1)) / cols).floorToDouble()
            : minCard;
        return bistreWrap([
          for (final preset in BistreThemePreset.presets)
            _themePreviewCard(
              theme,
              preset,
              _presetLabel(l10n, preset.id),
              sampleAa,
              cardW,
              activePresetId == preset.id,
              () => onSelectPreset(preset.id),
            ),
        ], spacing: gap);
      },
    );
  }
}

/// Miniature preview of the app in [preset]: sidebar strip, page, sample letters, and accent rule.
Widget _themePreviewCard(
  BistreThemeData theme,
  BistreThemePreset preset,
  String label,
  String sampleAa,
  double width,
  bool selected,
  VoidCallback onTap,
) {
  final preview = preset.theme;
  final cardBg = selected && !theme.reducedEffects
      ? BistreHsv.blendOver(
          theme.accentBrass.withValues(alpha: theme.isDark ? 0.14 : 0.08),
          theme.bgElevated,
        )
      : theme.bgElevated;
  return PressFeedback(
    pressScale: 0.97,
    hoverScale: 1.01,
    child: PressableArea(
      label: label,
      selected: selected,
      borderRadius: BistreRadius.card,
      onPressed: onTap,
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BistreRadius.card,
          boxShadow: selected ? theme.cardShadow : null,
        ),
        child: SizedBox(
          width: width,
          child: BistreSelectionFrame(
            selected: selected,
            placement: BistreSelectionCheckPlacement.cornerBadge,
            borderRadius: BistreRadius.card,
            backgroundColor: cardBg,
            selectedBorderColor: theme.accentBrass,
            checkColor: theme.onAccentWax,
            badgeInset: 10,
            checkSize: 10,
            padding: const EdgeInsetsDirectional.all(6),
            child: bistreColumn([
              DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: BistreRadius.chip,
                  border: Border.all(
                    color: preview.borderHairline,
                    width: 0.75,
                  ),
                ),
                child: ClipRRect(
                  borderRadius: BistreRadius.chip,
                  child: ColoredBox(
                    color: preview.bgCanvas,
                    child: IntrinsicHeight(
                      child: bistreRow(
                        [
                          SizedBox(
                            width: 24,
                            child: ColoredBox(
                              color: preview.bgSurface,
                              child: BistreSpacing.xy(5, 8).pad(
                                bistreColumn([
                                  SizedBox(
                                    height: 3,
                                    child: bistrePanel(
                                      preview.accentBrass.withValues(
                                        alpha: 0.75,
                                      ),
                                      radius: BistreRadius.full,
                                    ),
                                  ),
                                  SizedBox(
                                    height: 2.5,
                                    child: bistrePanel(
                                      preview.inkMuted.withValues(alpha: 0.35),
                                      radius: BistreRadius.full,
                                    ),
                                  ),
                                  SizedBox(
                                    height: 2.5,
                                    child: bistrePanel(
                                      preview.inkMuted.withValues(alpha: 0.25),
                                      radius: BistreRadius.full,
                                    ),
                                  ),
                                ], spacing: 4),
                              ),
                            ),
                          ),
                          (const EdgeInsetsDirectional.all(8).pad(
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisAlignment: MainAxisAlignment.center,
                              spacing: 4,
                              children: [
                                InkText.label(
                                  sampleAa,
                                  color: preview.inkPrimary,
                                  singleLine: true,
                                ),
                                SizedBox(
                                  width: 44,
                                  height: 3,
                                  child: bistrePanel(
                                    preview.inkSecondary.withValues(
                                      alpha: 0.32,
                                    ),
                                    radius: BistreRadius.full,
                                  ),
                                ),
                                SizedBox(
                                  width: 32,
                                  height: 4,
                                  child: bistrePanel(
                                    preview.accentWax,
                                    radius: BistreRadius.full,
                                  ),
                                ),
                              ],
                            ),
                          )).exp,
                        ],
                        max: true,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                      ),
                    ).constrain(minHeight: 58),
                  ),
                ),
              ),
              BistreSpacing.sym(2).pad(
                InkText.caption(
                  label,
                  color: selected ? theme.accentBrass : theme.inkPrimary,
                  fontWeight: selected ? FontWeight.w600 : null,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ], spacing: 6),
          ),
        ),
      ),
    ),
  );
}

/// Localized label for a built-in accent preset identifier.
String appearanceAccentLabel(BistreLocalizationController l10n, String id) =>
    l10n.t(switch (id) {
      'brass' => L10nKey.settingsAppearanceAccentBrass,
      'pine' => L10nKey.settingsAppearanceAccentPine,
      'cobalt' => L10nKey.settingsAppearanceAccentCobalt,
      'plum' => L10nKey.settingsAppearanceAccentPlum,
      _ => L10nKey.settingsAppearanceAccentWax,
    });
