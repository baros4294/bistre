import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/font_manager.dart';
import '../shared/settings_helpers.dart' show buildSettingsHoverTile;
import '../shared/settings_rows.dart';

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

/// Live Theme Preview band displayed above the fold in Appearance Settings.
///
/// Uses a flat, borderless tonal surface bounded by crisp hairline rules (zero
/// nested rounded boxes) and arranges prose and code side-by-side on wide desktop.
class AppearancePreviewCard extends StatelessWidget {
  const AppearancePreviewCard({super.key});

  static const String _kPreviewCode =
      'let total = MoneyMicros(1_000_000); // exact integer USD';

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final compact = textScaleOf(context) >= 1.5;
    final prose = bistreColumn([
      bistreRow([
        bistreDot(theme.accentBrass, 7),
        InkText.caption(
          l10n.t(L10nKey.settingsAppearancePreviewTitle),
          color: theme.accentBrass,
          fontWeight: FontWeight.w600,
        ).flexible,
      ], spacing: 7),
      SizedBox(height: compact ? 4 : 8),
      InkText(l10n.t(L10nKey.settingsAppearancePreviewBody)),
    ], start: true);
    final codeStrip = ColoredBox(
      color: theme.codeCardSurface,
      child: ScrollEdgeFade.singleChild(
        axis: Axis.horizontal,
        fadeColor: theme.codeCardSurface,
        padding: BistreSpacing.sym(14, compact ? 8 : 11),
        child: InkText(
          _kPreviewCode,
          role: InkTextRole.codeBlock,
          color: theme.inkPrimary,
          softWrap: false,
        ),
      ),
    );
    return bistreColumn([
      const FolioDivider(),
      ColoredBox(
        color: theme.bgElevated,
        child:
            (compact
                    ? BistreSpacing.xy(12, 10)
                    : BistreSpacing.xy(BistreSpacing.s16, 16))
                .pad(
                  LayoutBuilder(
                    builder: (context, constraints) {
                      final wide = constraints.maxWidth >= 720.0;
                      if (wide) {
                        return IntrinsicHeight(
                          child: Row(
                            children: [
                              Expanded(flex: 5, child: prose),
                              BistreSpacing.xy(BistreSpacing.s16, 0).pad(
                                SizedBox(
                                  width: 1,
                                  child: ColoredBox(
                                    color: theme.borderHairline,
                                  ),
                                ),
                              ),
                              Expanded(flex: 6, child: codeStrip),
                            ],
                          ),
                        );
                      }
                      return bistreColumn([
                        prose,
                        SizedBox(height: compact ? 6 : 12),
                        codeStrip,
                      ], start: true);
                    },
                  ),
                ),
      ),
      const FolioDivider(),
    ]);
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
  final visible = fuzzyFilter<LocalFontEntry>(
    fonts,
    filter,
    (f) => [f.familyName],
  );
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

/// Resolves [preset] under the host theme's High Contrast and Reduced Effects flags.
BistreThemeData _resolvedPreviewTheme(
  BistreThemeData host,
  BistreThemePreset preset,
) => BistreThemeData.resolve(
  isDark: preset.theme.isDark,
  themeId: preset.id,
  highContrast: host.reducedEffects && host.borderHairline.a >= 0.65,
  reducedEffects: host.reducedEffects,
);

/// Compact architectural surface+hairline+accent swatch for searchable theme dropdown rows.
Widget appearanceThemeSwatch(BistreThemePreset preset) {
  return Builder(
    key: ValueKey<String>('appearance_theme_swatch_${preset.id}'),
    builder: (context) {
      final host = BistreTheme.of(context);
      final preview = _resolvedPreviewTheme(host, preset);
      final rule = host.reducedEffects
          ? preview.borderControl
          : preview.borderHairline;
      return SizedBox(
        width: 22,
        height: 15,
        child: DecoratedBox(
          position: DecorationPosition.foreground,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(3),
            border: Border.all(color: host.borderControl),
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(3),
            child: bistreRow(
              [
                SizedBox(
                  width: 7,
                  child: ColoredBox(
                    color: preview.bgSurface,
                    child: Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: BistreSpacing.only(s: 1.5).pad(
                        SizedBox(
                          width: 2,
                          height: 7,
                          child: ColoredBox(color: preview.accentBrass),
                        ),
                      ),
                    ),
                  ),
                ),
                SizedBox(width: 1, child: ColoredBox(color: rule)),
                ColoredBox(color: preview.bgCanvas).exp,
              ],
              max: true,
              crossAxisAlignment: CrossAxisAlignment.stretch,
            ),
          ),
        ),
      );
    },
  );
}

/// Architectural theme swatch for any persisted theme ID (`system`, `day`, `deep_sepia`, `night`, `pure_black`).
Widget appearanceThemeSwatchForId(String themeId) {
  if (themeId == 'system') {
    return Builder(
      key: const ValueKey<String>('appearance_theme_swatch_system'),
      builder: (context) {
        final host = BistreTheme.of(context);
        final day = _resolvedPreviewTheme(
          host,
          BistreThemePreset.tryById('day')!,
        );
        final night = _resolvedPreviewTheme(
          host,
          BistreThemePreset.tryById('night')!,
        );
        return SizedBox(
          width: 22,
          height: 15,
          child: DecoratedBox(
            position: DecorationPosition.foreground,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(3),
              border: Border.all(color: host.borderControl),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(3),
              child: bistreRow(
                [
                  ColoredBox(
                    color: day.bgCanvas,
                    child: Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: BistreSpacing.only(s: 2).pad(
                        SizedBox(
                          width: 2,
                          height: 7,
                          child: ColoredBox(color: day.accentBrass),
                        ),
                      ),
                    ),
                  ).exp,
                  SizedBox(
                    width: 1,
                    child: ColoredBox(color: host.borderControl),
                  ),
                  ColoredBox(
                    color: night.bgCanvas,
                    child: Align(
                      alignment: AlignmentDirectional.centerEnd,
                      child: BistreSpacing.only(e: 2).pad(
                        SizedBox(
                          width: 2,
                          height: 7,
                          child: ColoredBox(color: night.accentBrass),
                        ),
                      ),
                    ),
                  ).exp,
                ],
                max: true,
                crossAxisAlignment: CrossAxisAlignment.stretch,
              ),
            ),
          ),
        );
      },
    );
  }
  return appearanceThemeSwatch(
    BistreThemePreset.tryById(BistreThemePreset.migratePresetId(themeId))!,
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
