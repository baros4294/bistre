import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';

import '../../../design/controls/bistre_color_picker.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/sliding_rubric_rail.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/markdown/syntax_specimen.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_editorial_surface.dart';
import '../shared/settings_rows.dart';

/// Code block syntax theme row displayed inside Custom surface colors.
Widget buildSyntaxThemeRow(BuildContext context, FolioController ctrl) {
  final theme = BistreTheme.of(context);
  final l10n = BistreLocalizations.of(context);
  final p = ctrl.uiPrefs;
  final activeSyntaxId = theme.isDark
      ? p.codeSyntaxThemeDark
      : p.codeSyntaxThemeLight;
  return BistreSettingRow(
    anchorKey: 'appearance.prefs.syntax_theme',
    label: l10n.t(L10nKey.settingsPrefsSyntaxTheme),
    trailing: BistreDropdown<String>(
      key: const ValueKey('prefs_syntax_theme_dropdown'),
      semanticsLabel: l10n.t(L10nKey.settingsPrefsSyntaxTheme),
      searchable: true,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      selected: activeSyntaxId,
      preferAbove: true,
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
    ),
    bottom: BistreSyntaxSpecimen(
      key: const ValueKey<String>('prefs_syntax_specimen'),
      syntaxThemeIdOverride: activeSyntaxId,
    ),
  );
}

typedef _TokenSpec = (String key, L10nKey labelKey, bool checkContrast);

const List<(L10nKey, List<_TokenSpec>)> _kSurfaceGroups = [
  (
    L10nKey.settingsAppearanceSurfaceGroupSurfaces,
    [
      ('bgCanvas', L10nKey.settingsAppearanceTokenBgCanvas, false),
      ('bgSurface', L10nKey.settingsAppearanceTokenBgSurface, false),
      ('bgElevated', L10nKey.settingsAppearanceTokenBgElevated, false),
    ],
  ),
  (
    L10nKey.settingsAppearanceSurfaceGroupText,
    [
      ('inkPrimary', L10nKey.settingsAppearanceTokenInkPrimary, true),
      ('inkSecondary', L10nKey.settingsAppearanceTokenInkSecondary, true),
      ('inkMuted', L10nKey.settingsAppearanceTokenInkMuted, true),
    ],
  ),
  (
    L10nKey.settingsAppearanceSurfaceGroupAccents,
    [
      ('accentWax', L10nKey.settingsAppearanceTokenAccentWax, true),
      ('accentBrass', L10nKey.settingsAppearanceTokenAccentBrass, true),
      ('borderHairline', L10nKey.settingsAppearanceTokenBorderHairline, false),
    ],
  ),
  (
    L10nKey.settingsAppearanceSurfaceGroupStatus,
    [
      ('statusOk', L10nKey.settingsAppearanceTokenStatusOk, true),
      ('statusWarn', L10nKey.settingsAppearanceTokenStatusWarn, true),
      ('statusErr', L10nKey.settingsAppearanceTokenStatusErr, true),
    ],
  ),
];

Color _readTokenColor(BistreThemeData t, String key) => switch (key) {
  'bgCanvas' => t.bgCanvas,
  'bgSurface' => t.bgSurface,
  'bgElevated' => t.bgElevated,
  'inkPrimary' => t.inkPrimary,
  'inkSecondary' => t.inkSecondary,
  'inkMuted' => t.inkMuted,
  'accentWax' => t.accentWax,
  'accentBrass' => t.accentBrass,
  'borderHairline' => t.borderHairline,
  'statusOk' => t.statusOk,
  'statusWarn' => t.statusWarn,
  _ => t.statusErr,
};

/// Dedicated per-surface custom theme editor subpage inside Settings > Appearance.
class AppearanceThemeCustomizer extends StatelessWidget {
  const AppearanceThemeCustomizer({super.key, required this.controller});

  final FolioController controller;

  void _updateOverrides(BistreCustomThemeOverrides next) {
    unawaited(
      controller.applySettingMutation(
        EngineSettingMutation.textValue(
          'custom_theme_json',
          jsonEncode(next.toWireMap()),
        ),
        quiet: true,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final overrides = controller.uiPrefs.customTheme;

    Widget groupSection((L10nKey, List<_TokenSpec>) group) {
      final (titleKey, tokens) = group;
      return BistreSettingsSection(
        title: l10n.t(titleKey),
        children: [
          for (final token in tokens)
            _buildTokenRow(context, theme, l10n, overrides, token),
        ],
      );
    }

    return bistreColumn([
      _buildPaletteSpecimen(context, theme, l10n),
      BistreSettingsSection(
        children: [
          settingsToggleRow(
            label: l10n.t(L10nKey.settingsAppearanceAutoContrast),
            value: overrides.autoContrast,
            reduceMotionOverride: controller.reduceMotionOverride,
            onChanged: (v) =>
                _updateOverrides(overrides.copyWithAutoContrast(v)),
            bottom: overrides.isEmpty
                ? null
                : EngravedButton(
                    key: const ValueKey<String>('appearance_reset_all_colors'),
                    label: l10n.t(L10nKey.settingsAppearanceResetAllColors),
                    compact: true,
                    onPressed: () => _updateOverrides(
                      BistreCustomThemeOverrides(
                        autoContrast: overrides.autoContrast,
                      ),
                    ),
                  ).align(AlignmentDirectional.centerStart),
          ),
        ],
      ),
      SettingsTwoColumnBand(
        start: groupSection(_kSurfaceGroups[0]),
        end: groupSection(_kSurfaceGroups[1]),
      ),
      SettingsTwoColumnBand(
        start: groupSection(_kSurfaceGroups[2]),
        end: groupSection(_kSurfaceGroups[3]),
      ),
    ], spacing: BistreSpacing.s16);
  }

  Widget _buildPaletteSpecimen(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final ruleColor = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final railColor = theme.reducedEffects
        ? theme.borderControl
        : theme.accentBrass;
    final inkRatio = BistreAccentOption.contrastRatio(
      theme.inkPrimary,
      theme.bgCanvas,
    );
    final inkApca = BistreAccentOption.apcaAbsLc(
      theme.inkPrimary,
      theme.bgCanvas,
    );
    Widget well(
      Color bg,
      Color barPrimary,
      Color barMuted, {
      bool rail = false,
    }) => ColoredBox(
      color: bg,
      child: DecoratedBox(
        decoration: rail
            ? BoxDecoration(
                border: BorderDirectional(
                  start: BorderSide(color: railColor, width: 2),
                ),
              )
            : const BoxDecoration(),
        child: Padding(
          padding: BistreSpacing.xy(10, 10),
          child: bistreColumn(
            [
              SizedBox(
                width: 34,
                height: 3,
                child: ColoredBox(color: barPrimary),
              ),
              SizedBox(
                width: 22,
                height: 2,
                child: ColoredBox(color: barMuted),
              ),
            ],
            spacing: 5,
            start: true,
          ),
        ),
      ),
    ).exp;

    return KeyedSubtree(
      key: const ValueKey<String>('color_studio_live_specimen'),
      child: bistreColumn([
        const FolioDivider(),
        ColoredBox(
          color: theme.bgElevated,
          child: BistreSpacing.xy(BistreSpacing.s16, 10).pad(
            bistreColumn([
              bistreWrap(
                [
                  InkText.caption(
                    l10n.t(L10nKey.settingsAppearancePreviewTitle),
                    color: theme.accentBrass,
                    fontWeight: FontWeight.w600,
                    singleLine: true,
                  ),
                  bistreRow([
                    bistreDot(theme.accentWax, 7),
                    bistreDot(theme.accentBrass, 7),
                    bistreDot(theme.statusOk, 7),
                    bistreDot(theme.statusWarn, 7),
                    bistreDot(theme.statusErr, 7),
                  ], spacing: 5),
                  buildColorContrastLedger(
                    theme,
                    inkRatio,
                    apcaLc: inkApca,
                    compact: true,
                  ),
                ],
                spacing: 10,
                runSpacing: 6,
                alignment: WrapAlignment.spaceBetween,
                center: true,
              ),
              DecoratedBox(
                decoration: BoxDecoration(border: Border.all(color: ruleColor)),
                child: IntrinsicHeight(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      well(theme.bgCanvas, theme.inkPrimary, theme.inkMuted),
                      SizedBox(width: 1, child: ColoredBox(color: ruleColor)),
                      well(
                        theme.bgSurface,
                        theme.inkPrimary,
                        theme.inkSecondary,
                        rail: true,
                      ),
                      SizedBox(width: 1, child: ColoredBox(color: ruleColor)),
                      well(theme.bgElevated, theme.accentWax, theme.inkMuted),
                    ],
                  ),
                ),
              ),
            ], spacing: 8),
          ),
        ),
        const FolioDivider(),
      ]),
    );
  }

  Widget _buildTokenRow(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    BistreCustomThemeOverrides overrides,
    _TokenSpec token,
  ) {
    final (tokenKey, labelKey, checkContrast) = token;
    final liveColor = _readTokenColor(theme, tokenKey);
    final customHex = overrides.token(tokenKey);
    final isOverridden = customHex != null && customHex.isNotEmpty;
    final hexLabel = isOverridden ? customHex : BistreHsv.colorToHex(liveColor);
    final isSurfaceToken =
        tokenKey == 'bgCanvas' ||
        tokenKey == 'bgSurface' ||
        tokenKey == 'bgElevated';
    final double? rowRatio = checkContrast
        ? BistreAccentOption.contrastRatio(liveColor, theme.bgCanvas)
        : isSurfaceToken
        ? BistreAccentOption.contrastRatio(theme.inkPrimary, liveColor)
        : null;
    final double? rowApca = checkContrast
        ? BistreAccentOption.apcaAbsLc(liveColor, theme.bgCanvas)
        : isSurfaceToken
        ? BistreAccentOption.apcaAbsLc(theme.inkPrimary, liveColor)
        : null;
    final touchRow = isTouchPlatform || isTouchViewport(context);
    final wellBorder = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;

    return BistreColorPickerButton(
      color: liveColor,
      semanticsLabel: l10n.t(labelKey),
      contrastAgainst: checkContrast
          ? theme.bgCanvas
          : isSurfaceToken
          ? theme.inkPrimary
          : null,
      alignStart: false,
      reduceMotionOverride: controller.reduceMotionOverride,
      onChanged: (hex) => controller.previewCustomThemeOverrides(
        overrides.withToken(tokenKey, hex),
      ),
      onChangeEnd: (hex) =>
          _updateOverrides(overrides.withToken(tokenKey, hex)),
      triggerBuilder: (context, isOpen, toggle) => BistreActionRow(
        builder: (_, hovered, hasFocusWithin) {
          final active = isOpen || hasFocusWithin;
          final railColor = active
              ? (theme.reducedEffects ? theme.borderControl : theme.accentBrass)
              : isOverridden
              ? (theme.reducedEffects ? theme.borderControl : theme.accentWax)
              : theme.borderHairline.withValues(alpha: 0);
          final fill = isOpen
              ? (theme.reducedEffects
                    ? theme.hoverTint
                    : theme.accentBrass.withValues(
                        alpha: theme.isDark ? 0.14 : 0.08,
                      ))
              : hovered
              ? theme.hoverTint
              : null;
          final compactMeta =
              MediaQuery.textScalerOf(context).scale(1.0) >= 1.5;
          final hexWidget = InkText.caption(
            hexLabel,
            color: isOverridden ? theme.accentWax : theme.inkMuted,
            textDirection: TextDirection.ltr,
            tabularFigures: true,
            singleLine: true,
          );
          final contrastWidget = rowRatio == null
              ? null
              : buildColorContrastLedger(
                  theme,
                  rowRatio,
                  apcaLc: rowApca,
                  compact: true,
                );
          return EaseDecoration(
            decoration: BoxDecoration(
              color: fill,
              border: BorderDirectional(
                start: BorderSide(color: railColor, width: 2),
              ),
            ),
            child: Padding(
              padding: BistreSpacing.steb(
                14,
                touchRow ? 10 : 8,
                10,
                touchRow ? 10 : 8,
              ),
              child: Row(
                spacing: 4,
                children: [
                  PressableArea(
                    key: ValueKey<String>('surface_token_$tokenKey'),
                    label: '${l10n.t(labelKey)}, $hexLabel',
                    expanded: isOpen,
                    onPressed: toggle,
                    child: LayoutBuilder(
                      builder: (ctx, c) {
                        final stackMeta = compactMeta || c.maxWidth < 310;
                        return Row(
                          children: [
                            SizedBox.square(
                              dimension: 22,
                              child: bistrePanel(
                                liveColor,
                                radius: BistreRadius.chip,
                                border: wellBorder,
                              ),
                            ),
                            const SizedBox(width: 10),
                            if (stackMeta)
                              bistreColumn(
                                [
                                  InkText.compact(
                                    l10n.t(labelKey),
                                    color: theme.inkPrimary,
                                  ),
                                  bistreWrap(
                                    [hexWidget, ?contrastWidget],
                                    spacing: 8,
                                    runSpacing: 2,
                                    center: true,
                                  ),
                                ],
                                spacing: 2,
                                start: true,
                              ).exp
                            else ...[
                              InkText.compact(
                                l10n.t(labelKey),
                                color: theme.inkPrimary,
                                singleLine: true,
                              ).exp,
                              if (contrastWidget != null) ...[
                                contrastWidget,
                                const SizedBox(width: 10),
                              ],
                              hexWidget,
                            ],
                            const SizedBox(width: 6),
                            VSyncDisclosureChevron(
                              open: isOpen,
                              vertical: true,
                              color: theme.inkMuted,
                              reduceMotionOverride:
                                  controller.reduceMotionOverride,
                            ),
                          ],
                        ).constrain(minHeight: touchRow ? 48.0 : 32.0);
                      },
                    ),
                  ).exp,
                  if (isOverridden)
                    AdaptiveTapTarget(
                      child: BistreIconButton(
                        icon: BistreUiIcon.refresh,
                        size: 12,
                        dimension: 28,
                        semanticsLabel: l10n.t(
                          L10nKey.settingsAppearanceResetColor,
                          <String, Object?>{'name': l10n.t(labelKey)},
                        ),
                        onPressed: () => _updateOverrides(
                          overrides.withToken(tokenKey, null),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}
