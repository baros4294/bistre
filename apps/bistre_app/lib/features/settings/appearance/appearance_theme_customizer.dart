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
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/markdown/syntax_specimen.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_ledger_widgets.dart' show SettingsLtrMetricText;
import '../shared/settings_rows.dart';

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

Color _readThemeToken(BistreThemeData t, String key) => switch (key) {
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
  'statusErr' => t.statusErr,
  _ => t.inkPrimary,
};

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
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final rule = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final vSep = SizedBox(width: 1, child: ColoredBox(color: rule));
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
                  child: IntrinsicHeight(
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
      _buildSpecimenStrip(theme, l10n),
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
              _buildTokenRow(context, theme, l10n, token, overrides),
          ],
        ),
    ], spacing: BistreSpacing.s16);
  }

  Widget _buildTokenBody(
    BuildContext context,
    BistreThemeData theme, {
    required String label,
    required Color liveColor,
    required Widget hexWidget,
    required Widget? contrastWidget,
    required bool touchRow,
  }) {
    final compactMeta = MediaQuery.textScalerOf(context).scale(1.0) >= 1.5;
    return LayoutBuilder(
      builder: (_, c) {
        final stackMeta = compactMeta || c.maxWidth < 290;
        return Row(
          children: [
            SizedBox.square(
              dimension: 22,
              child: bistrePanel(
                liveColor,
                radius: BistreRadius.chip,
                border: theme.borderControl,
              ),
            ),
            const SizedBox(width: 10),
            if (stackMeta)
              bistreColumn(
                [
                  InkText.compact(label, color: theme.inkPrimary),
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
                label,
                color: theme.inkPrimary,
                singleLine: true,
              ).exp,
              if (contrastWidget != null) ...[
                contrastWidget,
                const SizedBox(width: 10),
              ],
              Align(
                alignment: AlignmentDirectional.centerEnd,
                child: hexWidget,
              ).constrain(minWidth: 58),
            ],
          ],
        ).constrain(minHeight: touchRow ? 48.0 : 32.0);
      },
    );
  }

  Widget _buildTokenRow(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    (String, L10nKey) token,
    BistreCustomThemeOverrides overrides,
  ) {
    final (wireKey, labelKey) = token;
    final label = l10n.t(labelKey);
    final liveColor = _readThemeToken(theme, wireKey);
    final customHex = overrides.token(wireKey);
    final isOverridden = customHex != null && customHex.isNotEmpty;
    final hexLabel = isOverridden ? customHex : BistreHsv.colorToHex(liveColor);
    final isSurface = wireKey.startsWith('bg');
    final contrastTarget = wireKey == 'borderHairline'
        ? null
        : (isSurface ? theme.inkPrimary : theme.bgCanvas);
    final contrastWidget = contrastTarget == null
        ? null
        : _compactContrastLedger(
            isSurface ? contrastTarget : liveColor,
            isSurface ? liveColor : contrastTarget,
          );
    final touchRow = isTouchPlatform || isTouchViewport(context);
    final vPad = touchRow ? 10.0 : 8.0;
    final ruleColor = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final hexWidget = SettingsLtrMetricText(
      hexLabel,
      color: isOverridden ? theme.accentWax : theme.inkMuted,
    );

    return BistreColorPickerButton(
      color: liveColor,
      semanticsLabel: label,
      contrastAgainst: contrastTarget,
      alignStart: false,
      reduceMotionOverride: controller.reduceMotionOverride,
      onChanged: (hex) => controller.previewCustomThemeOverrides(
        overrides.withToken(wireKey, hex),
      ),
      onChangeEnd: (hex) => _updateOverrides(overrides.withToken(wireKey, hex)),
      triggerBuilder: (context, isOpen, toggle) => BistreActionRow(
        builder: (_, hovered, hasFocusWithin) => EaseDecoration(
          decoration: bistreBox(
            color: isOpen
                ? (theme.reducedEffects
                      ? theme.hoverTint
                      : theme.accentBrass.withValues(
                          alpha: theme.isDark ? 0.14 : 0.08,
                        ))
                : (hovered ? theme.hoverTint : null),
            radius: BistreRadius.chip,
            borderColor: (isOpen || hasFocusWithin || isOverridden)
                ? ruleColor
                : null,
          ),
          child: BistreSpacing.steb(14, vPad, BistreSpacing.s4, vPad).pad(
            Row(
              spacing: 4,
              children: [
                PressableArea(
                  key: ValueKey<String>('surface_token_$wireKey'),
                  label: '$label, $hexLabel',
                  expanded: isOpen,
                  onPressed: toggle,
                  child: _buildTokenBody(
                    context,
                    theme,
                    label: label,
                    liveColor: liveColor,
                    hexWidget: hexWidget,
                    contrastWidget: contrastWidget,
                    touchRow: touchRow,
                  ),
                ).exp,
                if (isOverridden)
                  AdaptiveTapTarget(
                    child: BistreIconButton(
                      key: ValueKey<String>('surface_token_reset_$wireKey'),
                      icon: BistreUiIcon.refresh,
                      size: 12,
                      dimension: 28,
                      semanticsLabel: l10n.t(
                        L10nKey.settingsAppearanceResetColor,
                        <String, Object?>{'name': label},
                      ),
                      onPressed: () =>
                          _updateOverrides(overrides.withToken(wireKey, null)),
                    ),
                  ),
                ExcludeSemantics(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: toggle,
                    child: SizedBox(
                      width: 20,
                      height: touchRow ? 48.0 : 32.0,
                      child: Center(
                        child: VSyncDisclosureChevron(
                          key: ValueKey<String>(
                            'surface_token_chevron_$wireKey',
                          ),
                          open: isOpen,
                          vertical: true,
                          color: theme.inkMuted,
                          reduceMotionOverride: controller.reduceMotionOverride,
                        ),
                      ),
                    ),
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
