part of 'shortcuts_settings_view.dart';

/// Immutable shortcut ledger row descriptor.
typedef ShortcutLedgerItem = ({
  String id,
  ShortcutSection section,
  String label,
  String combo,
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
  var total = (keys.length - 1) * 4.0;
  for (final k in keys) {
    total +=
        18 +
        measureSingleLineWidth(
          k,
          style,
          textDirection: dir,
          textScaler: scaler,
        );
  }
  return total;
}

/// Hairline shortcut ledger row with LTR keycap chord and inline rebinding.
class ShortcutLedgerRow extends StatelessWidget {
  const ShortcutLedgerRow({
    super.key,
    required this.item,
    required this.query,
    required this.recording,
    required this.recordHint,
    required this.stacked,
    required this.reduceMotionOverride,
    this.fixedSubtitle,
    this.onTap,
  });

  final ShortcutLedgerItem item;
  final String query, recordHint;
  final String? fixedSubtitle;
  final bool recording, stacked, reduceMotionOverride;
  final VoidCallback? onTap;

  Widget _rowBody(
    BuildContext context,
    BistreThemeData theme, {
    required bool active,
    required bool highlighted,
    required bool phone,
  }) {
    final label = buildFuzzyHighlightedLabel(
      context: context,
      theme: theme,
      text: item.label,
      query: query,
      isSelected: active,
      singleLine: !stacked,
    );
    final leading = fixedSubtitle != null
        ? bistreColumn([
            label,
            InkText.caption(fixedSubtitle!, color: theme.inkMuted),
          ], start: true)
        : ExcludeSemantics(child: label);
    final trailing = recording
        ? Semantics(
            liveRegion: true,
            child: bistrePanel(
              theme.bgSurface,
              radius: BistreRadius.chip,
              border: theme.reducedEffects
                  ? theme.statusWarn
                  : theme.statusWarn.withValues(
                      alpha: theme.isDark ? 0.45 : 0.35,
                    ),
              padding: const EdgeInsetsDirectional.symmetric(
                horizontal: 8,
                vertical: 3,
              ),
              child: SettingsStatusIndicator(
                label: recordHint,
                tone: SettingsStatusTone.warn,
              ),
            ),
          )
        : BistreKeycapGroup(
            combo: item.combo,
            highlighted: highlighted,
            query: query,
            compact: !item.fixed && phone,
            wrap: stacked,
            reduceMotionOverride: reduceMotionOverride,
          );
    final pair = stacked
        ? bistreColumn([leading, trailing], spacing: 6, start: true)
        : bistreRow(
            [leading.exp, if (recording) trailing.flexible else trailing],
            spacing: 12,
            max: true,
          );
    return ColoredBox(
      color: active ? theme.hoverTint : theme.bgElevated,
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: !item.fixed && phone ? 48 : 0),
        child: Align(
          alignment: AlignmentDirectional.centerStart,
          child: BistreSpacing.xy(BistreSpacing.s16, 13).pad(pair),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final phone = isPhoneWidth(context);
    if (item.fixed || onTap == null) {
      return _rowBody(
        context,
        theme,
        active: false,
        highlighted: false,
        phone: phone,
      );
    }
    final railColor = theme.reducedEffects
        ? theme.borderControl
        : theme.accentBrass;
    return BistreInteractive(
      semanticsLabel: item.label,
      semanticsValue: recording ? recordHint : item.combo,
      excludeSemantics: !recording,
      insetFocusRing: true,
      focusBorderRadius: 0,
      onTap: onTap,
      builder: (ctx, hovered, focused) {
        final active = recording || hovered || focused;
        return Stack(
          children: [
            _rowBody(
              ctx,
              theme,
              active: active,
              highlighted: hovered || focused,
              phone: phone,
            ),
            if (active)
              PositionedDirectional(
                start: 0,
                top: 0,
                bottom: 0,
                width: 2,
                child: ColoredBox(
                  color: recording || focused
                      ? railColor
                      : railColor.withValues(alpha: 0.72),
                ),
              ),
          ],
        );
      },
    );
  }
}
