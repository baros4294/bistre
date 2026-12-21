import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/layout/formatters.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'usage_by_purpose_section.dart' show spendPurposeLabelKey;

enum SpendBreakdownRange { today, week, month, allTime }

enum SpendBreakdownGrouping { model, provider, purpose }

/// On-demand settled spend breakdown by Model, Provider, or Purpose across Today, 7 days,
/// 30 days, and All time inside Safety & Budget settings.
class SpendBreakdownSection extends StatefulWidget {
  const SpendBreakdownSection({super.key, required this.controller});

  final FolioController controller;

  @override
  State<SpendBreakdownSection> createState() => _SpendBreakdownSectionState();
}

class _SpendBreakdownSectionState extends State<SpendBreakdownSection> {
  SpendBreakdownRange _range = SpendBreakdownRange.month;
  SpendBreakdownGrouping _group = SpendBreakdownGrouping.model;
  EngineWalletSpendBreakdown? _breakdown;
  int _loadSeq = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_loadRange(_range));
  }

  DateTime? _sinceFor(SpendBreakdownRange range) {
    final nowUtc = widget.controller.now().toUtc();
    return switch (range) {
      SpendBreakdownRange.today => DateTime.utc(
        nowUtc.year,
        nowUtc.month,
        nowUtc.day,
      ),
      SpendBreakdownRange.week => nowUtc.subtract(const Duration(days: 7)),
      SpendBreakdownRange.month => nowUtc.subtract(const Duration(days: 30)),
      SpendBreakdownRange.allTime => null,
    };
  }

  Future<void> _loadRange(SpendBreakdownRange range) async {
    final seq = ++_loadSeq;
    EngineWalletSpendBreakdown data = EngineWalletSpendBreakdown.empty;
    try {
      data = await widget.controller.gateway.getWalletSpendBreakdown(
        _sinceFor(range),
      );
    } catch (e) {
      widget.controller.noteNonFatal('wallet_spend_breakdown', e);
    }
    if (!mounted || seq != _loadSeq) return;
    setState(() => _breakdown = data);
  }

  void _selectRange(SpendBreakdownRange next) {
    if (_range == next) return;
    setState(() => _range = next);
    unawaited(_loadRange(next));
  }

  static (L10nKey, String) _rangeMeta(SpendBreakdownRange r) => switch (r) {
    SpendBreakdownRange.today => (
      L10nKey.settingsBudgetBreakdownRangeToday,
      'spend_range_today',
    ),
    SpendBreakdownRange.week => (
      L10nKey.settingsBudgetBreakdownRange7d,
      'spend_range_7d',
    ),
    SpendBreakdownRange.month => (
      L10nKey.settingsBudgetBreakdownRange30d,
      'spend_range_30d',
    ),
    SpendBreakdownRange.allTime => (
      L10nKey.settingsBudgetBreakdownRangeAll,
      'spend_range_all',
    ),
  };

  static (L10nKey, String) _groupMeta(SpendBreakdownGrouping g) => switch (g) {
    SpendBreakdownGrouping.model => (
      L10nKey.settingsBudgetBreakdownGroupModel,
      'spend_group_model',
    ),
    SpendBreakdownGrouping.provider => (
      L10nKey.settingsBudgetBreakdownGroupProvider,
      'spend_group_provider',
    ),
    SpendBreakdownGrouping.purpose => (
      L10nKey.settingsBudgetBreakdownGroupPurpose,
      'spend_group_purpose',
    ),
  };

  String _providerName(String providerId) {
    for (final p in widget.controller.providers) {
      if (p.id == providerId && p.name.isNotEmpty) return p.name;
    }
    return providerId;
  }

  List<({String label, int requests, int tokens, int costMicros})> _activeRows(
    EngineWalletSpendBreakdown data,
    BistreLocalizationController l10n,
    bool rtl,
  ) {
    ({String label, int requests, int tokens, int costMicros}) row(
      String label,
      int requests,
      int tokens,
      int costMicros,
    ) => (
      label: label,
      requests: requests,
      tokens: tokens,
      costMicros: costMicros,
    );
    return switch (_group) {
      SpendBreakdownGrouping.model => [
        for (final r in data.byModel)
          row(
            rtl ? l10n.isolateLtr(r.key) : r.key,
            r.requests,
            r.totalTokens,
            r.costMicros,
          ),
      ],
      SpendBreakdownGrouping.provider => [
        for (final r in data.byProvider)
          row(_providerName(r.key), r.requests, r.totalTokens, r.costMicros),
      ],
      SpendBreakdownGrouping.purpose => [
        for (final u in data.byPurpose)
          row(
            l10n.t(spendPurposeLabelKey(u.purpose)),
            u.requests,
            u.totalTokens,
            u.costMicros,
          ),
      ],
    };
  }

  Widget _filterChip(
    BistreLocalizationController l10n,
    (L10nKey, String) meta,
    L10nKey hintKey,
    String hintParam,
    bool selected,
    VoidCallback onSelected,
  ) {
    final label = l10n.t(meta.$1);
    return InkChip(
      key: ValueKey<String>(meta.$2),
      label: label,
      tooltip: l10n.t(hintKey, {hintParam: label}),
      selected: selected,
      onSelected: onSelected,
    );
  }

  Widget _buildFilters(
    BistreLocalizationController l10n,
    String totalCostLabel,
  ) {
    Widget chips(List<Widget> children) =>
        Wrap(spacing: 6, runSpacing: 6, children: children);
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(16, 12, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            alignment: WrapAlignment.spaceBetween,
            children: [
              chips([
                for (final r in SpendBreakdownRange.values)
                  _filterChip(
                    l10n,
                    _rangeMeta(r),
                    L10nKey.settingsBudgetBreakdownRangeHint,
                    'range',
                    _range == r,
                    () => _selectRange(r),
                  ),
              ]),
              WaxSealBadge(
                key: const ValueKey<String>('spend_breakdown_total_badge'),
                label: totalCostLabel,
              ),
            ],
          ),
          const SizedBox(height: 8),
          chips([
            for (final g in SpendBreakdownGrouping.values)
              _filterChip(
                l10n,
                _groupMeta(g),
                L10nKey.settingsBudgetBreakdownGroupHint,
                'group',
                _group == g,
                () => setState(() => _group = g),
              ),
          ]),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final rtl = l10n.textDirection == TextDirection.rtl;
    final data = _breakdown ?? EngineWalletSpendBreakdown.empty;
    final rows = _activeRows(data, l10n, rtl);
    final totalCostLabel = formatMicrosUsd(
      data.totalCostMicros,
      showSubCent: true,
      isolateLtr: rtl,
    );

    return BistreSettingsSection(
      title: l10n.t(L10nKey.settingsBudgetBreakdownHeading),
      children: [
        _buildFilters(l10n, totalCostLabel),
        if (rows.isEmpty)
          BistreLiveStatus.text(
            l10n.t(L10nKey.settingsBudgetBreakdownEmpty),
            color: theme.inkSecondary,
            padding: const EdgeInsetsDirectional.fromSTEB(16, 4, 16, 14),
            debounce: BistreLiveStatus.defaultDebounce,
          )
        else
          for (final row in rows)
            BistreSettingRow(
              label: row.label,
              description: l10n.t(
                L10nKey.settingsBudgetBreakdownRowMeta,
                <String, Object?>{
                  'requests': row.requests,
                  'tokens': l10n.compactCount(row.tokens),
                },
              ),
              trailing: InkText(
                formatMicrosUsd(
                  row.costMicros,
                  showSubCent: true,
                  isolateLtr: rtl,
                ),
                role: InkTextRole.bodyCompact,
                color: theme.inkPrimary,
              ),
            ),
      ],
    );
  }
}

/// Today's Wallet Shield spend readout card with limit progress bar.
class BudgetTodaySpendCard extends StatelessWidget {
  const BudgetTodaySpendCard({
    super.key,
    required this.spendBadgeLabel,
    required this.isUnlimited,
    required this.ratio,
    required this.reduceMotionOverride,
  });

  final String spendBadgeLabel;
  final bool isUnlimited;
  final double ratio;
  final bool reduceMotionOverride;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return FolioSurface(
      tone: FolioTone.elevated,
      padding: const EdgeInsetsDirectional.all(20),
      borderRadius: 14,
      boxShadow: theme.cardShadow,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            alignment: WrapAlignment.spaceBetween,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  BistreIcon(
                    BistreUiIcon.shield,
                    size: 16,
                    color: theme.accentBrass,
                  ),
                  const SizedBox(width: 8),
                  Flexible(
                    child: InkText(
                      l10n.t(L10nKey.settingsBudgetTodaySpend),
                      role: InkTextRole.titleMedium,
                    ),
                  ),
                ],
              ),
              WaxSealBadge(
                label: spendBadgeLabel,
                status: isUnlimited
                    ? WaxSealStatus.ok
                    : (ratio >= 0.9 ? WaxSealStatus.error : WaxSealStatus.ok),
              ),
            ],
          ),
          if (!isUnlimited) ...[
            const SizedBox(height: 12),
            FolioProgressBar(
              progress: ratio,
              height: 6,
              color: ratio >= 0.9 ? theme.statusErr : theme.accentBrass,
              reduceMotionOverride: reduceMotionOverride,
            ),
          ],
        ],
      ),
    );
  }
}
