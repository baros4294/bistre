part of 'shortcuts_settings_view.dart';

/// Immutable shortcut ledger row descriptor.
typedef ShortcutLedgerItem = ({
  String id,
  ShortcutSection section,
  String label,
  String combo,
  bool isCustom,
  bool fixed,
});

/// Measures the horizontal strip width of a formatted shortcut keycap chord.
double measureShortcutKeycapStripWidth(
  String combo,
  TextStyle style,
  TextDirection dir,
  TextScaler scaler,
) {
  if (combo.isEmpty) return 0;
  final keys = formatShortcutCombo(combo).split('+');
  return (keys.length - 1) * 4.0 +
      keys.fold(
        0.0,
        (s, k) =>
            s +
            18 +
            measureSingleLineWidth(
              k,
              style,
              textDirection: dir,
              textScaler: scaler,
            ),
      );
}

/// Hairline shortcut ledger row with LTR keycap chord, inline rebinding,
/// critical-only conflict warning, and per-row reset without trailing gaps.
class ShortcutLedgerRow extends StatelessWidget {
  const ShortcutLedgerRow({
    super.key,
    required this.item,
    required this.l10n,
    required this.query,
    required this.recording,
    required this.stacked,
    required this.reduceMotionOverride,
    this.refusal,
    this.onTap,
    this.onCancel,
    this.onReset,
  });

  final ShortcutLedgerItem item;
  final BistreLocalizationController l10n;
  final String query;
  final String? refusal;
  final bool recording, stacked, reduceMotionOverride;
  final VoidCallback? onTap, onCancel, onReset;

  Widget _trailing(
    BistreThemeData theme,
    bool highlighted,
    bool phone,
    bool hasRefusal,
  ) {
    final dim = phone ? 44.0 : 26.0;
    if (recording) {
      final prompt = Semantics(
        liveRegion: !hasRefusal,
        child: SettingsStatusIndicator(
          label: l10n.t(L10nKey.shortcutsRecordHint),
          tone: SettingsStatusTone.warn,
        ),
      );
      return onCancel == null
          ? prompt
          : bistreRow([
              prompt.flexible,
              BistreIconButton(
                key: ValueKey<String>('shortcut_cancel_${item.id}'),
                icon: BistreUiIcon.close,
                dimension: dim,
                color: theme.inkSecondary,
                semanticsLabel: l10n.t(L10nKey.shortcutEscape),
                onPressed: onCancel,
              ),
            ], spacing: 6);
    }
    final keycaps = BistreKeycapGroup(
      combo: item.combo,
      highlighted: highlighted || item.isCustom,
      query: query,
      compact: !item.fixed && phone,
      wrap: stacked,
      reduceMotionOverride: reduceMotionOverride,
    );
    return !item.isCustom || onReset == null
        ? keycaps
        : bistreRow([
            keycaps,
            BistreIconButton(
              key: ValueKey<String>('shortcut_reset_${item.id}'),
              icon: BistreUiIcon.refresh,
              dimension: dim,
              color: theme.inkSecondary,
              semanticsLabel: l10n.t(L10nKey.shortcutsResetDefaults),
              onPressed: onReset,
            ),
          ], spacing: 6);
  }

  Widget _body(
    BuildContext context,
    BistreThemeData theme, {
    required bool hovered,
    required bool focused,
    required bool phone,
  }) {
    final active = recording || hovered || focused;
    final hasRefusal = recording && (refusal?.isNotEmpty ?? false);
    final label = buildFuzzyHighlightedLabel(
      context: context,
      theme: theme,
      text: item.label,
      query: query,
      isSelected: active,
      singleLine: !stacked,
    );
    final leading = item.fixed
        ? bistreColumn([
            label,
            InkText.caption(
              l10n.t(L10nKey.shortcutsEscapeFixed),
              color: theme.inkMuted,
            ),
          ], start: true)
        : ExcludeSemantics(child: label);
    final trailing = _trailing(theme, hovered || focused, phone, hasRefusal);
    final pair = stacked
        ? bistreColumn([leading, trailing], spacing: 6, start: true)
        : bistreRow(
            [leading.exp, if (recording) trailing.flexible else trailing],
            spacing: 12,
            max: true,
          );
    final errInk = hasRefusal
        ? BistreAccentOption.readableInk(
            theme.statusErr,
            [theme.bgElevated, theme.bgSurface],
            theme.inkPrimary,
            minRatio: theme.reducedEffects ? 7.0 : 4.5,
          )
        : theme.statusWarn;
    final accent = hasRefusal
        ? errInk
        : (theme.reducedEffects ? theme.borderControl : theme.statusWarn);
    final fill = recording
        ? (theme.reducedEffects
              ? theme.bgSurface
              : BistreHsv.blendOver(
                  accent.withValues(alpha: theme.isDark ? 0.14 : 0.08),
                  theme.bgElevated,
                ))
        : (item.fixed
              ? theme.bgSurface
              : (active ? theme.hoverTint : theme.bgElevated));
    final content = !hasRefusal
        ? pair
        : bistreColumn(
            [
              pair,
              Semantics(
                liveRegion: true,
                child: bistreRow(
                  [
                    BistreUiIcon.shield.glyph(13, errInk),
                    InkText.caption(
                      refusal!,
                      key: ValueKey<String>('shortcut_refusal_${item.id}'),
                      color: errInk,
                      fontWeight: FontWeight.w500,
                    ).exp,
                  ],
                  spacing: 6,
                  max: true,
                ),
              ),
            ],
            spacing: 6,
            start: true,
          );
    return EaseDecoration(
      decoration: BoxDecoration(
        color: fill,
        border: recording ? Border.all(color: accent, width: 1.5) : null,
      ),
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: !item.fixed && phone ? 48 : 0),
        child: BistreSpacing.xy(
          BistreSpacing.s16,
          13,
        ).pad(content).align(AlignmentDirectional.centerStart),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final phone = isPhoneWidth(context);
    if (item.fixed || onTap == null) {
      return _body(
        context,
        theme,
        hovered: false,
        focused: false,
        phone: phone,
      );
    }
    return BistreInteractive(
      semanticsLabel: item.label,
      semanticsValue: recording
          ? (refusal ?? l10n.t(L10nKey.shortcutsRecordHint))
          : item.combo,
      excludeSemantics: !recording && !item.isCustom,
      insetFocusRing: true,
      focusBorderRadius: 0,
      onTap: onTap,
      builder: (ctx, hovered, focused) =>
          _body(ctx, theme, hovered: hovered, focused: focused, phone: phone),
    );
  }
}
