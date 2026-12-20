import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_color_picker.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';

typedef _TokenSpec = (
  String key,
  L10nKey labelKey,
  Color Function(BistreThemeData) readColor,
  bool checkContrast,
);

typedef _TokenGroup = (L10nKey titleKey, List<_TokenSpec> tokens);

final List<_TokenGroup> _kSurfaceGroups = <_TokenGroup>[
  (
    L10nKey.settingsAppearanceSurfaceGroupSurfaces,
    <_TokenSpec>[
      (
        'bgCanvas',
        L10nKey.settingsAppearanceTokenBgCanvas,
        (t) => t.bgCanvas,
        false,
      ),
      (
        'bgSurface',
        L10nKey.settingsAppearanceTokenBgSurface,
        (t) => t.bgSurface,
        false,
      ),
      (
        'bgElevated',
        L10nKey.settingsAppearanceTokenBgElevated,
        (t) => t.bgElevated,
        false,
      ),
    ],
  ),
  (
    L10nKey.settingsAppearanceSurfaceGroupText,
    <_TokenSpec>[
      (
        'inkPrimary',
        L10nKey.settingsAppearanceTokenInkPrimary,
        (t) => t.inkPrimary,
        true,
      ),
      (
        'inkSecondary',
        L10nKey.settingsAppearanceTokenInkSecondary,
        (t) => t.inkSecondary,
        true,
      ),
      (
        'inkMuted',
        L10nKey.settingsAppearanceTokenInkMuted,
        (t) => t.inkMuted,
        true,
      ),
    ],
  ),
  (
    L10nKey.settingsAppearanceSurfaceGroupAccents,
    <_TokenSpec>[
      (
        'accentWax',
        L10nKey.settingsAppearanceTokenAccentWax,
        (t) => t.accentWax,
        true,
      ),
      (
        'accentBrass',
        L10nKey.settingsAppearanceTokenAccentBrass,
        (t) => t.accentBrass,
        true,
      ),
      (
        'borderHairline',
        L10nKey.settingsAppearanceTokenBorderHairline,
        (t) => t.borderHairline,
        false,
      ),
    ],
  ),
  (
    L10nKey.settingsAppearanceSurfaceGroupStatus,
    <_TokenSpec>[
      (
        'statusOk',
        L10nKey.settingsAppearanceTokenStatusOk,
        (t) => t.statusOk,
        true,
      ),
      (
        'statusWarn',
        L10nKey.settingsAppearanceTokenStatusWarn,
        (t) => t.statusWarn,
        true,
      ),
      (
        'statusErr',
        L10nKey.settingsAppearanceTokenStatusErr,
        (t) => t.statusErr,
        true,
      ),
    ],
  ),
];

/// Collapsible per-surface custom theme editor inside Settings > Appearance.
class AppearanceThemeCustomizer extends StatefulWidget {
  const AppearanceThemeCustomizer({super.key, required this.controller});

  final FolioController controller;

  @override
  State<AppearanceThemeCustomizer> createState() =>
      _AppearanceThemeCustomizerState();
}

class _AppearanceThemeCustomizerState extends State<AppearanceThemeCustomizer> {
  bool _open = false;

  void _updateOverrides(BistreCustomThemeOverrides next) {
    final prefs = widget.controller.uiPrefs;
    unawaited(
      widget.controller.saveUiPrefs(
        prefs.copyWith(customTheme: next),
        quiet: true,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final overrides = ctrl.uiPrefs.customTheme;

    return BistreSettingRow(
      label: l10n.t(L10nKey.settingsAppearanceCustomizeSurfaces),
      trailing: EngravedButton(
        key: const ValueKey<String>('appearance_customize_surfaces_toggle'),
        label: l10n.t(L10nKey.settingsAppearancePickColor),
        compact: true,
        expanded: _open,
        trailing: BistreIcon(
          _open ? BistreUiIcon.chevronUp : BistreUiIcon.chevronDown,
          size: 12,
          color: theme.inkSecondary,
        ),
        onPressed: () => setState(() => _open = !_open),
      ),
      bottomSpacing: 0,
      bottom: DisclosureReveal(
        open: _open,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        child: Padding(
          padding: const EdgeInsetsDirectional.only(top: BistreSpacing.s12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: InkText(
                      l10n.t(L10nKey.settingsAppearanceAutoContrast),
                      role: InkTextRole.bodyCompact,
                      color: theme.inkPrimary,
                    ),
                  ),
                  BistreSwitch(
                    value: overrides.autoContrast,
                    semanticsLabel: l10n.t(
                      L10nKey.settingsAppearanceAutoContrast,
                    ),
                    reduceMotionOverride: ctrl.reduceMotionOverride,
                    onChanged: (v) =>
                        _updateOverrides(overrides.copyWithAutoContrast(v)),
                  ),
                ],
              ),
              if (!overrides.isEmpty) ...[
                const SizedBox(height: BistreSpacing.s8),
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: EngravedButton(
                    key: const ValueKey<String>('appearance_reset_all_colors'),
                    label: l10n.t(L10nKey.settingsAppearanceResetAllColors),
                    compact: true,
                    onPressed: () {
                      _updateOverrides(
                        BistreCustomThemeOverrides(
                          autoContrast: overrides.autoContrast,
                        ),
                      );
                    },
                  ),
                ),
              ],
              const SizedBox(height: BistreSpacing.s12),
              for (final (titleKey, tokens) in _kSurfaceGroups) ...[
                Padding(
                  padding: const EdgeInsetsDirectional.only(
                    top: BistreSpacing.s8,
                    bottom: BistreSpacing.s4,
                  ),
                  child: InkText(
                    l10n.t(titleKey),
                    role: InkTextRole.captionMeta,
                    color: theme.inkMuted,
                  ),
                ),
                for (final token in tokens)
                  _buildTokenRow(
                    theme: theme,
                    l10n: l10n,
                    overrides: overrides,
                    token: token,
                  ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTokenRow({
    required BistreThemeData theme,
    required BistreLocalizationController l10n,
    required BistreCustomThemeOverrides overrides,
    required _TokenSpec token,
  }) {
    final (tokenKey, labelKey, readColor, checkContrast) = token;
    final liveColor = readColor(theme);
    final customHex = overrides.token(tokenKey);
    final isOverridden = customHex != null && customHex.isNotEmpty;
    final hexLabel = isOverridden ? customHex : BistreHsv.colorToHex(liveColor);
    final ctrl = widget.controller;

    return Padding(
      padding: const EdgeInsetsDirectional.only(bottom: 6),
      child: BistreColorPickerButton(
        color: liveColor,
        semanticsLabel: l10n.t(labelKey),
        contrastAgainst: checkContrast ? theme.bgCanvas : null,
        alignStart: false,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        onChanged: (hex) =>
            _updateOverrides(overrides.withToken(tokenKey, hex)),
        triggerBuilder: (context, isOpen, toggle) => BistreActionRow(
          builder: (_, hovered, hasFocusWithin) => DecoratedBox(
            decoration: BoxDecoration(
              color: isOpen || hovered ? theme.hoverTint : theme.bgElevated,
              borderRadius: BistreRadius.control,
              border: Border.all(
                color: isOpen || hasFocusWithin
                    ? theme.accentBrass
                    : theme.borderHairline,
              ),
            ),
            child: Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(10, 8, 6, 8),
              child: Row(
                children: [
                  Expanded(
                    child: PressableArea(
                      key: ValueKey<String>('surface_token_$tokenKey'),
                      label: l10n.t(labelKey),
                      expanded: isOpen,
                      onPressed: toggle,
                      child: Row(
                        children: [
                          SizedBox.square(
                            dimension: 22,
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                color: liveColor,
                                borderRadius: BistreRadius.chip,
                                border: Border.all(color: theme.borderHairline),
                              ),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: InkText(
                              l10n.t(labelKey),
                              role: InkTextRole.bodyCompact,
                              color: theme.inkPrimary,
                            ),
                          ),
                          Directionality(
                            textDirection: TextDirection.ltr,
                            child: InkText(
                              hexLabel,
                              role: InkTextRole.captionMeta,
                              color: isOverridden
                                  ? theme.accentWax
                                  : theme.inkMuted,
                            ),
                          ),
                          const SizedBox(width: 6),
                          BistreIcon(
                            isOpen
                                ? BistreUiIcon.chevronUp
                                : BistreUiIcon.chevronDown,
                            size: 12,
                            color: theme.inkMuted,
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (isOverridden) ...[
                    const SizedBox(width: 4),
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
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
