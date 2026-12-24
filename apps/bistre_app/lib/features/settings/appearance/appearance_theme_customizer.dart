import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_color_picker.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../shell/settings_rows.dart';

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
    final prefs = controller.uiPrefs;
    unawaited(
      controller.saveUiPrefs(prefs.copyWith(customTheme: next), quiet: true),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final overrides = controller.uiPrefs.customTheme;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: BistreSpacing.s16,
      children: [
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
                      key: const ValueKey<String>(
                        'appearance_reset_all_colors',
                      ),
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
        for (final (titleKey, tokens) in _kSurfaceGroups)
          BistreSettingsSection(
            title: l10n.t(titleKey),
            children: [
              for (final token in tokens)
                BistreSpacing.xy(
                  BistreSpacing.s16,
                  8,
                ).pad(_buildTokenRow(theme, l10n, overrides, token)),
            ],
          ),
      ],
    );
  }

  Widget _buildTokenRow(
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

    return BistreColorPickerButton(
      color: liveColor,
      semanticsLabel: l10n.t(labelKey),
      contrastAgainst: checkContrast ? theme.bgCanvas : null,
      alignStart: false,
      reduceMotionOverride: controller.reduceMotionOverride,
      onChanged: (hex) => _updateOverrides(overrides.withToken(tokenKey, hex)),
      triggerBuilder: (context, isOpen, toggle) => BistreActionRow(
        builder: (_, hovered, hasFocusWithin) => bistrePanel(
          isOpen || hovered ? theme.hoverTint : theme.bgElevated,
          radius: BistreRadius.control,
          border: isOpen || hasFocusWithin
              ? theme.accentBrass
              : theme.borderHairline,
          padding: BistreSpacing.steb(10, 8, 6, 8),
          child: Row(
            spacing: 4,
            children: [
              PressableArea(
                key: ValueKey<String>('surface_token_$tokenKey'),
                label: '${l10n.t(labelKey)}, $hexLabel',
                expanded: isOpen,
                onPressed: toggle,
                child: Row(
                  children: [
                    SizedBox.square(
                      dimension: 22,
                      child: bistrePanel(
                        liveColor,
                        radius: BistreRadius.chip,
                        border: theme.borderHairline,
                      ),
                    ),
                    const SizedBox(width: 10),
                    InkText.compact(
                      l10n.t(labelKey),
                      color: theme.inkPrimary,
                    ).exp,
                    InkText.caption(
                      hexLabel,
                      color: isOverridden ? theme.accentWax : theme.inkMuted,
                      textDirection: TextDirection.ltr,
                    ),
                    const SizedBox(width: 6),
                    (isOpen ? BistreUiIcon.chevronUp : BistreUiIcon.chevronDown)
                        .glyph(12, theme.inkMuted),
                  ],
                ),
              ).exp,
              if (isOverridden)
                BistreIconButton(
                  icon: BistreUiIcon.refresh,
                  size: 12,
                  dimension: 28,
                  semanticsLabel: l10n.t(
                    L10nKey.settingsAppearanceResetColor,
                    <String, Object?>{'name': l10n.t(labelKey)},
                  ),
                  onPressed: () =>
                      _updateOverrides(overrides.withToken(tokenKey, null)),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
