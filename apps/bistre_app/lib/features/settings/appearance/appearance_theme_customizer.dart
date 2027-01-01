import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_color_picker.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/sliding_rubric_rail.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart' show textScaleOf;
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/markdown/syntax_specimen.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_ledger_widgets.dart' show SettingsLtrMetricText;
import '../shared/settings_rows.dart';

part 'appearance_theme_token_row.dart';

/// Code block syntax theme row displayed inside Custom surface colors.
Widget buildSyntaxThemeRow(BuildContext context, FolioController ctrl) {
  final theme = BistreTheme.of(context);
  final l10n = BistreLocalizations.of(context);
  final p = ctrl.uiPrefs;
  final activeSyntaxId = theme.isDark
      ? p.codeSyntaxThemeDark
      : p.codeSyntaxThemeLight;
  return settingsDropdownRow<String>(
    anchorKey: 'appearance.prefs.syntax_theme',
    dropdownKey: const ValueKey('prefs_syntax_theme_dropdown'),
    label: l10n.t(L10nKey.settingsPrefsSyntaxTheme),
    searchable: true,
    reduceMotionOverride: ctrl.reduceMotionOverride,
    selected: activeSyntaxId,
    onSelected: (id) => unawaited(
      ctrl.applySettingMutation(
        EngineSettingMutation.textValue(
          theme.isDark ? 'code_syntax_theme_dark' : 'code_syntax_theme_light',
          id,
        ),
        quiet: true,
      ),
    ),
    options: settingsDropdownOptions(l10n, const [
      ('', L10nKey.settingsPrefsSyntaxThemeAuto),
      ('sepia_warm', L10nKey.settingsPrefsSyntaxThemeSepiaWarm),
      ('github_light', L10nKey.settingsPrefsSyntaxThemeGithubLight),
      ('espresso_amber', L10nKey.settingsPrefsSyntaxThemeEspressoAmber),
      ('slate_dark', L10nKey.settingsPrefsSyntaxThemeSlateDark),
    ]),
    bottom: BistreSyntaxSpecimen(
      key: const ValueKey<String>('prefs_syntax_specimen'),
      syntaxThemeIdOverride: activeSyntaxId,
    ),
  );
}

const List<(L10nKey, List<(String, L10nKey)>)> _kSurfaceGroups = [
  (
    L10nKey.settingsAppearanceSurfaceGroupSurfaces,
    [
      ('bgCanvas', L10nKey.settingsAppearanceTokenBgCanvas),
      ('bgSurface', L10nKey.settingsAppearanceTokenBgSurface),
      ('bgElevated', L10nKey.settingsAppearanceTokenBgElevated),
    ],
  ),
  (
    L10nKey.settingsAppearanceSurfaceGroupText,
    [
      ('inkPrimary', L10nKey.settingsAppearanceTokenInkPrimary),
      ('inkSecondary', L10nKey.settingsAppearanceTokenInkSecondary),
      ('inkMuted', L10nKey.settingsAppearanceTokenInkMuted),
    ],
  ),
  (
    L10nKey.settingsAppearanceSurfaceGroupAccents,
    [
      ('accentWax', L10nKey.settingsAppearanceTokenAccentWax),
      ('accentBrass', L10nKey.settingsAppearanceTokenAccentBrass),
      ('borderHairline', L10nKey.settingsAppearanceTokenBorderHairline),
    ],
  ),
  (
    L10nKey.settingsAppearanceSurfaceGroupStatus,
    [
      ('statusOk', L10nKey.settingsAppearanceTokenStatusOk),
      ('statusWarn', L10nKey.settingsAppearanceTokenStatusWarn),
      ('statusErr', L10nKey.settingsAppearanceTokenStatusErr),
    ],
  ),
];

Widget _compactContrastLedger(Color fg, Color bg) => BistreColorContrastLedger(
  ratio: BistreAccentOption.contrastRatio(fg, bg),
  apcaLc: BistreAccentOption.apcaAbsLc(fg, bg),
  isDarkSurface: bg.computeLuminance() < 0.18,
  compact: true,
);

/// Dedicated per-surface custom theme editor subpage inside Settings > Appearance.
class AppearanceThemeCustomizer extends StatelessWidget {
  const AppearanceThemeCustomizer({super.key, required this.controller});

  final FolioController controller;

  void _updateOverrides(BistreCustomThemeOverrides next) => unawaited(
    controller.applySettingMutation(
      EngineSettingMutation.textValue(
        'custom_theme_json',
        jsonEncode(next.toWireMap()),
      ),
      quiet: true,
    ),
  );

  Widget _specimenWell(
    Color bg,
    String title,
    Color primary,
    Color secondary, {
    Color? accentFill,
    Color? onAccent,
  }) => ColoredBox(
    color: bg,
    child: BistreSpacing.xy(10, 9).pad(
      bistreColumn(
        [
          InkText.caption(
            title,
            color: secondary,
            fontWeight: FontWeight.w500,
            singleLine: true,
          ),
          bistreRow([
            bistreColumn(
              [
                SizedBox(
                  width: 38,
                  height: 3,
                  child: ColoredBox(color: primary),
                ),
                SizedBox(
                  width: 24,
                  height: 2,
                  child: ColoredBox(color: secondary),
                ),
              ],
              spacing: 4,
              start: true,
            ).exp,
            if (accentFill != null && onAccent != null)
              bistrePanel(
                accentFill,
                radius: const BorderRadius.all(
                  Radius.circular(BistreRadius.r4),
                ),
                padding: BistreSpacing.xy(7, 3),
                child: SizedBox(
                  width: 14,
                  height: 2.5,
                  child: ColoredBox(color: onAccent),
                ),
              ),
          ], spacing: 6),
        ],
        spacing: 6,
        start: true,
      ),
    ),
  ).exp;

  Widget _buildSpecimenStrip(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final rule = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final wellHeight = 36.0 + 18.0 * textScaleOf(context);
    final vSep = SizedBox(
      width: 1,
      height: wellHeight,
      child: ColoredBox(color: rule),
    );
    return KeyedSubtree(
      key: const ValueKey<String>('color_studio_live_specimen'),
      child: bistreColumn([
        const FolioDivider(),
        ColoredBox(
          color: theme.bgElevated,
          child: BistreSpacing.xy(BistreSpacing.s16, 12).pad(
            bistreColumn([
              bistreWrap(
                [
                  InkText.caption(
                    l10n.t(L10nKey.settingsAppearancePreviewTitle),
                    color: theme.accentBrass,
                    fontWeight: FontWeight.w600,
                    singleLine: true,
                  ),
                  bistreRow(
                    [
                      theme.accentWax,
                      theme.accentBrass,
                      theme.statusOk,
                      theme.statusWarn,
                      theme.statusErr,
                    ].map((c) => bistreDot(c, 8)).toList(growable: false),
                    spacing: 6,
                  ),
                  _compactContrastLedger(theme.inkPrimary, theme.bgCanvas),
                ],
                spacing: 10,
                runSpacing: 6,
                alignment: WrapAlignment.spaceBetween,
                center: true,
              ),
              ClipRRect(
                borderRadius: BistreRadius.control,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    borderRadius: BistreRadius.control,
                    border: Border.all(color: rule),
                  ),
                  child: SizedBox(
                    height: wellHeight,
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _specimenWell(
                          theme.bgCanvas,
                          l10n.t(L10nKey.settingsAppearanceTokenBgCanvas),
                          theme.inkPrimary,
                          theme.inkMuted,
                        ),
                        vSep,
                        _specimenWell(
                          theme.bgSurface,
                          l10n.t(L10nKey.settingsAppearanceTokenBgSurface),
                          theme.inkPrimary,
                          theme.inkSecondary,
                        ),
                        vSep,
                        _specimenWell(
                          theme.bgElevated,
                          l10n.t(L10nKey.settingsAppearanceTokenBgElevated),
                          theme.inkPrimary,
                          theme.inkMuted,
                          accentFill: theme.accentWax,
                          onAccent: theme.onAccentWax,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ], spacing: 10),
          ),
        ),
        const FolioDivider(),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final overrides = controller.uiPrefs.customTheme;
    return bistreColumn([
      _buildSpecimenStrip(context, theme, l10n),
      BistreSettingsSection(
        children: [
          settingsToggleRow(
            label: l10n.t(L10nKey.settingsAppearanceAutoContrast),
            value: overrides.autoContrast,
            reduceMotionOverride: controller.reduceMotionOverride,
            onChanged: (v) =>
                _updateOverrides(overrides.copyWithAutoContrast(v)),
          ),
          if (!overrides.isEmpty)
            BistreSettingRow(
              label: l10n.t(L10nKey.settingsAppearanceResetAllColors),
              trailing: EngravedButton(
                key: const ValueKey<String>('appearance_reset_all_colors'),
                label: l10n.t(L10nKey.settingsAppearanceResetAllColors),
                compact: true,
                onPressed: () => _updateOverrides(
                  BistreCustomThemeOverrides(
                    autoContrast: overrides.autoContrast,
                  ),
                ),
              ),
            ),
        ],
      ),
      for (final (titleKey, tokens) in _kSurfaceGroups)
        BistreSettingsSection(
          title: l10n.t(titleKey),
          children: [
            for (final token in tokens)
              _AppearanceThemeTokenRow(
                theme: theme,
                l10n: l10n,
                token: token,
                overrides: overrides,
                reduceMotionOverride: controller.reduceMotionOverride,
                onPreview:
                    controller.settingsController.previewCustomThemeOverrides,
                onCommit: _updateOverrides,
              ),
          ],
        ),
    ], spacing: BistreSpacing.s16);
  }
}
