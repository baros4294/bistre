import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/layout/formatters.dart';
import '../../../design/overlays/hover_hint.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

/// Compact daily settled spend bar strip rendered inside Wallet Shield settings.
class DailySpendStrip extends StatelessWidget {
  const DailySpendStrip({super.key, required this.days});

  final List<EngineDailySpendRow> days;

  @override
  Widget build(BuildContext context) {
    if (days.isEmpty) return const SizedBox.shrink();
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final rtl = l10n.textDirection == TextDirection.rtl;
    var maxCost = 0;
    for (final day in days) {
      if (day.costMicros > maxCost) maxCost = day.costMicros;
    }
    final firstDay = days.first.dayUtc;
    final lastDay = days.last.dayUtc;
    final rangeCaption = firstDay == lastDay
        ? (rtl ? l10n.isolateLtr(firstDay) : firstDay)
        : l10n.joinMeta([
            rtl ? l10n.isolateLtr(firstDay) : firstDay,
            rtl ? l10n.isolateLtr(lastDay) : lastDay,
          ]);

    return Padding(
      key: const ValueKey<String>('spend_daily_strip'),
      padding: const EdgeInsetsDirectional.fromSTEB(16, 0, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 4,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              InkText(
                l10n.t(L10nKey.settingsBudgetBreakdownDailyHeading),
                role: InkTextRole.captionMeta,
                color: theme.inkSecondary,
              ),
              InkText(
                rangeCaption,
                role: InkTextRole.captionMeta,
                color: theme.inkMuted,
              ),
            ],
          ),
          const SizedBox(height: 8),
          SizedBox(
            height: 44,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                for (var i = 0; i < days.length; i++) ...[
                  if (i > 0) const SizedBox(width: 4),
                  Expanded(
                    child: _buildBar(theme, l10n, days[i], maxCost, rtl),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBar(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineDailySpendRow row,
    int maxCost,
    bool rtl,
  ) {
    final ratio = maxCost <= 0
        ? 0.0
        : (row.costMicros / maxCost).clamp(0.0, 1.0);
    final costText = formatMicrosUsd(
      row.costMicros,
      showSubCent: true,
      isolateLtr: rtl,
    );
    final hint = l10n.t(
      L10nKey.settingsBudgetBreakdownDailyBarSemantics,
      <String, Object?>{
        'day': rtl ? l10n.isolateLtr(row.dayUtc) : row.dayUtc,
        'cost': costText,
        'requests': row.requests,
      },
    );
    return Semantics(
      label: hint,
      child: HoverHint(
        message: hint,
        child: Align(
          alignment: Alignment.bottomCenter,
          child: Container(
            height: 4.0 + ratio * 36.0,
            decoration: BoxDecoration(
              color: row.costMicros > 0
                  ? theme.accentBrass
                  : theme.borderHairline,
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(3),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
