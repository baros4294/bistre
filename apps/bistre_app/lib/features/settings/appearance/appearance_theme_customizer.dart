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
      minTriggerWidth: kSettingsTrailingDropdownWidth,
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

enum _TokenContrastMode { inkOnCanvas, surfaceUnderInk, none }

enum _ThemeToken {
  bgCanvas(
    'bgCanvas',
    L10nKey.settingsAppearanceTokenBgCanvas,
    _TokenContrastMode.surfaceUnderInk,
  ),
  bgSurface(
    'bgSurface',
    L10nKey.settingsAppearanceTokenBgSurface,
    _TokenContrastMode.surfaceUnderInk,
  ),
  bgElevated(
    'bgElevated',
    L10nKey.settingsAppearanceTokenBgElevated,
    _TokenContrastMode.surfaceUnderInk,
  ),
  inkPrimary(
    'inkPrimary',
    L10nKey.settingsAppearanceTokenInkPrimary,
    _TokenContrastMode.inkOnCanvas,
  ),
  inkSecondary(
    'inkSecondary',
    L10nKey.settingsAppearanceTokenInkSecondary,
    _TokenContrastMode.inkOnCanvas,
  ),
  inkMuted(
    'inkMuted',
    L10nKey.settingsAppearanceTokenInkMuted,
    _TokenContrastMode.inkOnCanvas,
  ),
  accentWax(
    'accentWax',
    L10nKey.settingsAppearanceTokenAccentWax,
    _TokenContrastMode.inkOnCanvas,
  ),
  accentBrass(
    'accentBrass',
    L10nKey.settingsAppearanceTokenAccentBrass,
    _TokenContrastMode.inkOnCanvas,
  ),
  borderHairline(
    'borderHairline',
    L10nKey.settingsAppearanceTokenBorderHairline,
    _TokenContrastMode.none,
  ),
  statusOk(
    'statusOk',
    L10nKey.settingsAppearanceTokenStatusOk,
    _TokenContrastMode.inkOnCanvas,
  ),
  statusWarn(
    'statusWarn',
    L10nKey.settingsAppearanceTokenStatusWarn,
    _TokenContrastMode.inkOnCanvas,
  ),
  statusErr(
    'statusErr',
    L10nKey.settingsAppearanceTokenStatusErr,
    _TokenContrastMode.inkOnCanvas,
  );

  const _ThemeToken(this.wireKey, this.labelKey, this.contrastMode);

  final String wireKey;
  final L10nKey labelKey;
  final _TokenContrastMode contrastMode;

  Color readFrom(BistreThemeData t) => switch (this) {
    _ThemeToken.bgCanvas => t.bgCanvas,
    _ThemeToken.bgSurface => t.bgSurface,
    _ThemeToken.bgElevated => t.bgElevated,
    _ThemeToken.inkPrimary => t.inkPrimary,
    _ThemeToken.inkSecondary => t.inkSecondary,
    _ThemeToken.inkMuted => t.inkMuted,
    _ThemeToken.accentWax => t.accentWax,
    _ThemeToken.accentBrass => t.accentBrass,
    _ThemeToken.borderHairline => t.borderHairline,
    _ThemeToken.statusOk => t.statusOk,
    _ThemeToken.statusWarn => t.statusWarn,
    _ThemeToken.statusErr => t.statusErr,
  };

  (Color fg, Color bg)? contrastPair(BistreThemeData t, Color liveColor) =>
      switch (contrastMode) {
        _TokenContrastMode.inkOnCanvas => (liveColor, t.bgCanvas),
        _TokenContrastMode.surfaceUnderInk => (t.inkPrimary, liveColor),
        _TokenContrastMode.none => null,
      };

  Color? pickerContrastAgainst(BistreThemeData t) => switch (contrastMode) {
    _TokenContrastMode.inkOnCanvas => t.bgCanvas,
    _TokenContrastMode.surfaceUnderInk => t.inkPrimary,
    _TokenContrastMode.none => null,
  };
}

const List<(L10nKey, List<_ThemeToken>)> _kSurfaceGroups = [
  (
    L10nKey.settingsAppearanceSurfaceGroupSurfaces,
    [_ThemeToken.bgCanvas, _ThemeToken.bgSurface, _ThemeToken.bgElevated],
  ),
  (
    L10nKey.settingsAppearanceSurfaceGroupText,
    [_ThemeToken.inkPrimary, _ThemeToken.inkSecondary, _ThemeToken.inkMuted],
  ),
  (
    L10nKey.settingsAppearanceSurfaceGroupAccents,
    [
      _ThemeToken.accentWax,
      _ThemeToken.accentBrass,
      _ThemeToken.borderHairline,
    ],
  ),
  (
    L10nKey.settingsAppearanceSurfaceGroupStatus,
    [_ThemeToken.statusOk, _ThemeToken.statusWarn, _ThemeToken.statusErr],
  ),
];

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

  Widget _groupSection(
    BistreLocalizationController l10n,
    BistreCustomThemeOverrides overrides,
    (L10nKey, List<_ThemeToken>) group,
  ) {
    final (titleKey, tokens) = group;
    return BistreSettingsSection(
      title: l10n.t(titleKey),
      children: [
        for (final token in tokens)
          _SurfaceTokenRow(
            token: token,
            overrides: overrides,
            reduceMotionOverride: controller.reduceMotionOverride,
            onPreview: controller.previewCustomThemeOverrides,
            onCommit: _updateOverrides,
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    final overrides = controller.uiPrefs.customTheme;
    return bistreColumn([
      const _PaletteSpecimenStrip(),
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
        start: _groupSection(l10n, overrides, _kSurfaceGroups[0]),
        end: _groupSection(l10n, overrides, _kSurfaceGroups[1]),
      ),
      SettingsTwoColumnBand(
        start: _groupSection(l10n, overrides, _kSurfaceGroups[2]),
        end: _groupSection(l10n, overrides, _kSurfaceGroups[3]),
      ),
    ], spacing: BistreSpacing.s16);
  }
}

class _PaletteSpecimenStrip extends StatelessWidget {
  const _PaletteSpecimenStrip();

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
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

    return RepaintBoundary(
      child: KeyedSubtree(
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
                    BistreColorContrastLedger(
                      ratio: inkRatio,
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
                  decoration: BoxDecoration(
                    border: Border.all(color: ruleColor),
                  ),
                  child: IntrinsicHeight(
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _SpecimenWell(
                          bg: theme.bgCanvas,
                          barPrimary: theme.inkPrimary,
                          barMuted: theme.inkMuted,
                        ).exp,
                        SizedBox(width: 1, child: ColoredBox(color: ruleColor)),
                        _SpecimenWell(
                          bg: theme.bgSurface,
                          barPrimary: theme.inkPrimary,
                          barMuted: theme.inkSecondary,
                          railColor: railColor,
                        ).exp,
                        SizedBox(width: 1, child: ColoredBox(color: ruleColor)),
                        _SpecimenWell(
                          bg: theme.bgElevated,
                          barPrimary: theme.accentWax,
                          barMuted: theme.inkMuted,
                        ).exp,
                      ],
                    ),
                  ),
                ),
              ], spacing: 8),
            ),
          ),
          const FolioDivider(),
        ]),
      ),
    );
  }
}

class _SpecimenWell extends StatelessWidget {
  const _SpecimenWell({
    required this.bg,
    required this.barPrimary,
    required this.barMuted,
    this.railColor,
  });

  final Color bg;
  final Color barPrimary;
  final Color barMuted;
  final Color? railColor;

  @override
  Widget build(BuildContext context) {
    final decoration = railColor == null
        ? const BoxDecoration()
        : BoxDecoration(
            border: BorderDirectional(
              start: BorderSide(color: railColor!, width: 2),
            ),
          );
    return ColoredBox(
      color: bg,
      child: DecoratedBox(
        decoration: decoration,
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
    );
  }
}

class _SurfaceTokenRow extends StatelessWidget {
  const _SurfaceTokenRow({
    required this.token,
    required this.overrides,
    required this.reduceMotionOverride,
    required this.onPreview,
    required this.onCommit,
  });

  final _ThemeToken token;
  final BistreCustomThemeOverrides overrides;
  final bool reduceMotionOverride;
  final ValueChanged<BistreCustomThemeOverrides> onPreview;
  final ValueChanged<BistreCustomThemeOverrides> onCommit;

  Color _railColor(BistreThemeData theme, bool active, bool isOverridden) {
    if (active) {
      return theme.reducedEffects ? theme.borderControl : theme.accentBrass;
    }
    if (isOverridden) {
      return theme.reducedEffects ? theme.borderControl : theme.accentWax;
    }
    return theme.borderHairline.withValues(alpha: 0);
  }

  Color? _rowFill(BistreThemeData theme, bool isOpen, bool hovered) {
    if (isOpen) {
      return theme.reducedEffects
          ? theme.hoverTint
          : theme.accentBrass.withValues(alpha: theme.isDark ? 0.14 : 0.08);
    }
    return hovered ? theme.hoverTint : null;
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final liveColor = token.readFrom(theme);
    final customHex = overrides.token(token.wireKey);
    final isOverridden = customHex != null && customHex.isNotEmpty;
    final hexLabel = isOverridden ? customHex : BistreHsv.colorToHex(liveColor);
    final pair = token.contrastPair(theme, liveColor);
    final contrastWidget = pair == null
        ? null
        : BistreColorContrastLedger(
            ratio: BistreAccentOption.contrastRatio(pair.$1, pair.$2),
            apcaLc: BistreAccentOption.apcaAbsLc(pair.$1, pair.$2),
            compact: true,
          );
    final touchRow = isTouchPlatform || isTouchViewport(context);
    final wellBorder = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;

    return BistreColorPickerButton(
      color: liveColor,
      semanticsLabel: l10n.t(token.labelKey),
      contrastAgainst: token.pickerContrastAgainst(theme),
      alignStart: false,
      reduceMotionOverride: reduceMotionOverride,
      onChanged: (hex) => onPreview(overrides.withToken(token.wireKey, hex)),
      onChangeEnd: (hex) => onCommit(overrides.withToken(token.wireKey, hex)),
      triggerBuilder: (context, isOpen, toggle) => BistreActionRow(
        builder: (_, hovered, hasFocusWithin) {
          final railColor = _railColor(
            theme,
            isOpen || hasFocusWithin,
            isOverridden,
          );
          final hexWidget = InkText.caption(
            hexLabel,
            color: isOverridden ? theme.accentWax : theme.inkMuted,
            textDirection: TextDirection.ltr,
            tabularFigures: true,
            singleLine: true,
          );
          return EaseDecoration(
            decoration: BoxDecoration(
              color: _rowFill(theme, isOpen, hovered),
              border: BorderDirectional(
                start: BorderSide(color: railColor, width: 2),
              ),
            ),
            child: Padding(
              padding: BistreSpacing.steb(
                14,
                touchRow ? 10 : 8,
                BistreSpacing.s4,
                touchRow ? 10 : 8,
              ),
              child: Row(
                spacing: 4,
                children: [
                  PressableArea(
                    key: ValueKey<String>('surface_token_${token.wireKey}'),
                    label: '${l10n.t(token.labelKey)}, $hexLabel',
                    expanded: isOpen,
                    onPressed: toggle,
                    child: _TokenRowBody(
                      label: l10n.t(token.labelKey),
                      liveColor: liveColor,
                      wellBorder: wellBorder,
                      hexWidget: hexWidget,
                      contrastWidget: contrastWidget,
                      touchRow: touchRow,
                    ),
                  ).exp,
                  if (isOverridden)
                    AdaptiveTapTarget(
                      child: BistreIconButton(
                        key: ValueKey<String>(
                          'surface_token_reset_${token.wireKey}',
                        ),
                        icon: BistreUiIcon.refresh,
                        size: 12,
                        dimension: 28,
                        semanticsLabel: l10n.t(
                          L10nKey.settingsAppearanceResetColor,
                          <String, Object?>{'name': l10n.t(token.labelKey)},
                        ),
                        onPressed: () =>
                            onCommit(overrides.withToken(token.wireKey, null)),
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
                              'surface_token_chevron_${token.wireKey}',
                            ),
                            open: isOpen,
                            vertical: true,
                            color: theme.inkMuted,
                            reduceMotionOverride: reduceMotionOverride,
                          ),
                        ),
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

class _TokenRowBody extends StatelessWidget {
  const _TokenRowBody({
    required this.label,
    required this.liveColor,
    required this.wellBorder,
    required this.hexWidget,
    required this.contrastWidget,
    required this.touchRow,
  });

  final String label;
  final Color liveColor;
  final Color wellBorder;
  final Widget hexWidget;
  final Widget? contrastWidget;
  final bool touchRow;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final compactMeta = MediaQuery.textScalerOf(context).scale(1.0) >= 1.5;
    return LayoutBuilder(
      builder: (ctx, c) {
        final stackMeta = compactMeta || c.maxWidth < 290;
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
                contrastWidget!,
                const SizedBox(width: 10),
              ],
              ConstrainedBox(
                constraints: const BoxConstraints(minWidth: 58),
                child: Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: hexWidget,
                ),
              ),
            ],
          ],
        ).constrain(minHeight: touchRow ? 48.0 : 32.0);
      },
    );
  }
}
