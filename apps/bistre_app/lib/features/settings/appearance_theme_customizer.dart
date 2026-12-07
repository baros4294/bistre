import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../design/bistre_color_picker.dart';
import '../../design/bistre_controls.dart';
import '../../design/bistre_icons.dart';
import '../../design/bistre_theme.dart';
import '../../design/disclosure_reveal.dart';
import '../../design/ink_primitives.dart';
import '../../design/press_feedback.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../shell/folio_controller.dart';

typedef _TokenSpec = ({
  String key,
  L10nKey labelKey,
  Color Function(BistreThemeData) readColor,
  bool checkContrast,
});

typedef _TokenGroup = ({L10nKey titleKey, List<_TokenSpec> tokens});

final List<_TokenGroup> _kSurfaceGroups = <_TokenGroup>[
  (
    titleKey: L10nKey.settingsAppearanceSurfaceGroupSurfaces,
    tokens: <_TokenSpec>[
      (
        key: 'bgCanvas',
        labelKey: L10nKey.settingsAppearanceTokenBgCanvas,
        readColor: (t) => t.bgCanvas,
        checkContrast: false,
      ),
      (
        key: 'bgSurface',
        labelKey: L10nKey.settingsAppearanceTokenBgSurface,
        readColor: (t) => t.bgSurface,
        checkContrast: false,
      ),
      (
        key: 'bgElevated',
        labelKey: L10nKey.settingsAppearanceTokenBgElevated,
        readColor: (t) => t.bgElevated,
        checkContrast: false,
      ),
    ],
  ),
  (
    titleKey: L10nKey.settingsAppearanceSurfaceGroupText,
    tokens: <_TokenSpec>[
      (
        key: 'inkPrimary',
        labelKey: L10nKey.settingsAppearanceTokenInkPrimary,
        readColor: (t) => t.inkPrimary,
        checkContrast: true,
      ),
      (
        key: 'inkSecondary',
        labelKey: L10nKey.settingsAppearanceTokenInkSecondary,
        readColor: (t) => t.inkSecondary,
        checkContrast: true,
      ),
      (
        key: 'inkMuted',
        labelKey: L10nKey.settingsAppearanceTokenInkMuted,
        readColor: (t) => t.inkMuted,
        checkContrast: true,
      ),
    ],
  ),
  (
    titleKey: L10nKey.settingsAppearanceSurfaceGroupAccents,
    tokens: <_TokenSpec>[
      (
        key: 'accentWax',
        labelKey: L10nKey.settingsAppearanceTokenAccentWax,
        readColor: (t) => t.accentWax,
        checkContrast: true,
      ),
      (
        key: 'accentBrass',
        labelKey: L10nKey.settingsAppearanceTokenAccentBrass,
        readColor: (t) => t.accentBrass,
        checkContrast: true,
      ),
      (
        key: 'borderHairline',
        labelKey: L10nKey.settingsAppearanceTokenBorderHairline,
        readColor: (t) => t.borderHairline,
        checkContrast: false,
      ),
    ],
  ),
  (
    titleKey: L10nKey.settingsAppearanceSurfaceGroupStatus,
    tokens: <_TokenSpec>[
      (
        key: 'statusOk',
        labelKey: L10nKey.settingsAppearanceTokenStatusOk,
        readColor: (t) => t.statusOk,
        checkContrast: true,
      ),
      (
        key: 'statusWarn',
        labelKey: L10nKey.settingsAppearanceTokenStatusWarn,
        readColor: (t) => t.statusWarn,
        checkContrast: true,
      ),
      (
        key: 'statusErr',
        labelKey: L10nKey.settingsAppearanceTokenStatusErr,
        readColor: (t) => t.statusErr,
        checkContrast: true,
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
  String? _editingTokenKey;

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
        trailing: BistreIcon(
          _open ? BistreUiIcon.chevronUp : BistreUiIcon.chevronDown,
          size: 12,
          color: theme.inkSecondary,
        ),
        onPressed: () => setState(() => _open = !_open),
      ),
      bottom: DisclosureReveal(
        open: _open,
        child: Padding(
          padding: const EdgeInsetsDirectional.only(top: BistreSpacing.s8),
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
                      setState(() => _editingTokenKey = null);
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
              for (final group in _kSurfaceGroups) ...[
                Padding(
                  padding: const EdgeInsetsDirectional.only(
                    top: BistreSpacing.s8,
                    bottom: BistreSpacing.s4,
                  ),
                  child: InkText(
                    l10n.t(group.titleKey),
                    role: InkTextRole.captionMeta,
                    color: theme.inkMuted,
                  ),
                ),
                for (final token in group.tokens)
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
    final liveColor = token.readColor(theme);
    final customHex = overrides.token(token.key);
    final isOverridden = customHex != null && customHex.isNotEmpty;
    final hexLabel = isOverridden ? customHex : BistreHsv.colorToHex(liveColor);
    final isEditing = _editingTokenKey == token.key;

    return Padding(
      padding: const EdgeInsetsDirectional.only(bottom: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          PressableArea(
            key: ValueKey<String>('surface_token_${token.key}'),
            label: l10n.t(token.labelKey),
            onPressed: () =>
                setState(() => _editingTokenKey = isEditing ? null : token.key),
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: isEditing ? theme.hoverTint : theme.bgElevated,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: isEditing ? theme.accentBrass : theme.borderHairline,
                ),
              ),
              child: Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(10, 8, 6, 8),
                child: Row(
                  children: [
                    SizedBox.square(
                      dimension: 22,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: liveColor,
                          borderRadius: BorderRadius.circular(5),
                          border: Border.all(color: theme.borderHairline),
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: InkText(
                        l10n.t(token.labelKey),
                        role: InkTextRole.bodyCompact,
                        color: theme.inkPrimary,
                      ),
                    ),
                    Directionality(
                      textDirection: TextDirection.ltr,
                      child: InkText(
                        hexLabel,
                        role: InkTextRole.captionMeta,
                        color: isOverridden ? theme.accentWax : theme.inkMuted,
                      ),
                    ),
                    if (isOverridden) ...[
                      const SizedBox(width: 4),
                      BistreIconButton(
                        icon: BistreUiIcon.refresh,
                        size: 12,
                        dimension: 28,
                        semanticsLabel: l10n.t(
                          L10nKey.settingsAppearanceResetAllColors,
                        ),
                        onPressed: () => _updateOverrides(
                          overrides.withToken(token.key, null),
                        ),
                      ),
                    ] else
                      const SizedBox(width: 6),
                    BistreIcon(
                      isEditing
                          ? BistreUiIcon.chevronUp
                          : BistreUiIcon.chevronDown,
                      size: 12,
                      color: theme.inkMuted,
                    ),
                  ],
                ),
              ),
            ),
          ),
          if (isEditing) ...[
            const SizedBox(height: 6),
            BistreColorPicker(
              color: liveColor,
              contrastAgainst: token.checkContrast ? theme.bgCanvas : null,
              onChanged: (hex) =>
                  _updateOverrides(overrides.withToken(token.key, hex)),
            ),
          ],
        ],
      ),
    );
  }
}
