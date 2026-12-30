part of 'appearance_theme_customizer.dart';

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

/// Interactive per-surface color token row with live popover picker,
/// compact APCA/WCAG contrast ledger, and per-token reset action.
class _AppearanceThemeTokenRow extends StatelessWidget {
  const _AppearanceThemeTokenRow({
    required this.theme,
    required this.l10n,
    required this.token,
    required this.overrides,
    required this.reduceMotionOverride,
    required this.onPreview,
    required this.onCommit,
  });

  final BistreThemeData theme;
  final BistreLocalizationController l10n;
  final (String, L10nKey) token;
  final BistreCustomThemeOverrides overrides;
  final bool reduceMotionOverride;
  final ValueChanged<BistreCustomThemeOverrides> onPreview;
  final ValueChanged<BistreCustomThemeOverrides> onCommit;

  @override
  Widget build(BuildContext context) {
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
    final hexWidget = SettingsLtrMetricText(
      hexLabel,
      color: isOverridden ? theme.accentWax : theme.inkMuted,
    );

    return BistreColorPickerButton(
      color: liveColor,
      semanticsLabel: label,
      contrastAgainst: contrastTarget,
      alignStart: false,
      reduceMotionOverride: reduceMotionOverride,
      onChanged: (hex) => onPreview(overrides.withToken(wireKey, hex)),
      onChangeEnd: (hex) => onCommit(overrides.withToken(wireKey, hex)),
      triggerBuilder: (ctx, isOpen, toggle) => _buildTrigger(
        ctx,
        wireKey: wireKey,
        label: label,
        liveColor: liveColor,
        hexLabel: hexLabel,
        hexWidget: hexWidget,
        contrastWidget: contrastWidget,
        isOverridden: isOverridden,
        touchRow: touchRow,
        isOpen: isOpen,
        toggle: toggle,
      ),
    );
  }

  Widget _buildTrigger(
    BuildContext context, {
    required String wireKey,
    required String label,
    required Color liveColor,
    required String hexLabel,
    required Widget hexWidget,
    required Widget? contrastWidget,
    required bool isOverridden,
    required bool touchRow,
    required bool isOpen,
    required VoidCallback toggle,
  }) {
    final vPad = touchRow ? 10.0 : 8.0;
    final ruleColor = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    return BistreActionRow(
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
                        onCommit(overrides.withToken(wireKey, null)),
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
                        key: ValueKey<String>('surface_token_chevron_$wireKey'),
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
      ),
    );
  }

  Color _swatchBorder(Color liveColor) {
    if (theme.reducedEffects) return theme.borderControl;
    final onElevated =
        BistreAccentOption.contrastRatio(
          theme.borderControl,
          theme.bgElevated,
        ) >=
        3.0;
    final onSwatch =
        BistreAccentOption.contrastRatio(theme.borderControl, liveColor) >= 3.0;
    return onElevated && onSwatch ? theme.borderControl : theme.inkSecondary;
  }

  Widget _buildTokenBody(
    BuildContext context, {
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
                border: _swatchBorder(liveColor),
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
}
