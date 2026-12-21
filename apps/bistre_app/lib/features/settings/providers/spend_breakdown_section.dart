import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/layout/formatters.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/overlays/hover_hint.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'usage_by_purpose_section.dart';

enum SpendBreakdownRange {
  today(L10nKey.settingsBudgetBreakdownRangeToday, 'spend_range_today'),
  week(L10nKey.settingsBudgetBreakdownRange7d, 'spend_range_7d'),
  month(L10nKey.settingsBudgetBreakdownRange30d, 'spend_range_30d'),
  allTime(L10nKey.settingsBudgetBreakdownRangeAll, 'spend_range_all');

  const SpendBreakdownRange(this.label, this.keyName);
  final L10nKey label;
  final String keyName;
}

enum SpendBreakdownGrouping {
  model(L10nKey.settingsBudgetBreakdownGroupModel, 'spend_group_model'),
  provider(
    L10nKey.settingsBudgetBreakdownGroupProvider,
    'spend_group_provider',
  ),
  purpose(L10nKey.settingsBudgetBreakdownGroupPurpose, 'spend_group_purpose');

  const SpendBreakdownGrouping(this.label, this.keyName);
  final L10nKey label;
  final String keyName;
}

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
    final now = widget.controller.now().toUtc();
    return switch (range) {
      SpendBreakdownRange.today => DateTime.utc(now.year, now.month, now.day),
      SpendBreakdownRange.week => now.subtract(const Duration(days: 7)),
      SpendBreakdownRange.month => now.subtract(const Duration(days: 30)),
      SpendBreakdownRange.allTime => null,
    };
  }

  Future<void> _loadRange(SpendBreakdownRange range) async {
    final seq = ++_loadSeq;
    final data = await widget.controller.runNonFatal(
      'wallet_spend_breakdown',
      () => widget.controller.gateway.getWalletSpendBreakdown(_sinceFor(range)),
      EngineWalletSpendBreakdown.empty,
    );
    if (!mounted || seq != _loadSeq) return;
    setState(() => _breakdown = data);
  }

  void _selectRange(SpendBreakdownRange next) {
    if (_range == next) return;
    setState(() => _range = next);
    unawaited(_loadRange(next));
  }

  Future<void> _exportLedger(String format) async {
    final l10n = BistreLocalizations.of(context);
    await widget.controller.saveFileWithOutcome(
      title: l10n.t(L10nKey.settingsBudgetExportDialogTitle),
      defaultName: 'bistre-wallet-ledger.$format',
      filterLabel: l10n.t(
        format == 'csv'
            ? L10nKey.settingsBudgetExportFilterCsv
            : L10nKey.settingsBudgetExportFilterJson,
      ),
      filterSpec: '*.$format',
      op: 'export_wallet_ledger',
      write: (destPath) async {
        final payload = await widget.controller.gateway.exportWalletLedger(
          _sinceFor(_range),
          format,
        );
        await File(destPath).writeAsString(payload, flush: true);
      },
      okKey: L10nKey.toastExported,
    );
  }

  String _providerName(String id) =>
      widget.controller.providers
          .where((p) => p.id == id && p.name.isNotEmpty)
          .firstOrNull
          ?.name ??
      id;

  List<({String label, int requests, int tokens, int costMicros})> _activeRows(
    EngineWalletSpendBreakdown data,
    BistreLocalizationController l10n,
    bool rtl,
  ) => switch (_group) {
    SpendBreakdownGrouping.purpose => [
      for (final u in data.byPurpose)
        (
          label: l10n.t(spendPurposeLabel(u.purpose)),
          requests: u.requests,
          tokens: u.totalTokens,
          costMicros: u.costMicros,
        ),
    ],
    final g => [
      for (final r
          in g == SpendBreakdownGrouping.model ? data.byModel : data.byProvider)
        (
          label: g == SpendBreakdownGrouping.model
              ? (rtl ? l10n.isolateLtr(r.key) : r.key)
              : _providerName(r.key),
          requests: r.requests,
          tokens: r.totalTokens,
          costMicros: r.costMicros,
        ),
    ],
  };

  Widget _buildFilters(BistreLocalizationController l10n, String totalLabel) {
    Widget wrap(List<Widget> children, {bool spread = false}) => Wrap(
      spacing: 6,
      runSpacing: 6,
      crossAxisAlignment: spread
          ? WrapCrossAlignment.center
          : WrapCrossAlignment.start,
      alignment: spread ? WrapAlignment.spaceBetween : WrapAlignment.start,
      children: children,
    );
    InkChip chip(
      String key,
      L10nKey lbl,
      L10nKey hint,
      String param,
      bool sel,
      VoidCallback onTap,
    ) {
      final text = l10n.t(lbl);
      return InkChip(
        key: ValueKey<String>(key),
        label: text,
        tooltip: l10n.t(hint, {param: text}),
        selected: sel,
        onSelected: onTap,
      );
    }

    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(16, 12, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          wrap(spread: true, [
            wrap([
              for (final r in SpendBreakdownRange.values)
                chip(
                  r.keyName,
                  r.label,
                  L10nKey.settingsBudgetBreakdownRangeHint,
                  'range',
                  _range == r,
                  () => _selectRange(r),
                ),
            ]),
            WaxSealBadge(
              key: const ValueKey<String>('spend_breakdown_total_badge'),
              label: totalLabel,
            ),
          ]),
          const SizedBox(height: 8),
          wrap(spread: true, [
            wrap([
              for (final g in SpendBreakdownGrouping.values)
                chip(
                  g.keyName,
                  g.label,
                  L10nKey.settingsBudgetBreakdownGroupHint,
                  'group',
                  _group == g,
                  () => setState(() => _group = g),
                ),
            ]),
            wrap([
              for (final (fmt, lbl) in const [
                ('csv', L10nKey.settingsBudgetExportCsv),
                ('json', L10nKey.settingsBudgetExportJson),
              ])
                EngravedButton(
                  key: ValueKey<String>('spend_export_$fmt'),
                  label: l10n.t(lbl),
                  compact: true,
                  onPressed: () => unawaited(_exportLedger(fmt)),
                ),
            ]),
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
    String usd(int micros) =>
        formatMicrosUsd(micros, showSubCent: true, isolateLtr: rtl);

    return BistreSettingsSection(
      title: l10n.t(L10nKey.settingsBudgetBreakdownHeading),
      children: [
        _buildFilters(l10n, usd(data.totalCostMicros)),
        if (data.byDay.isNotEmpty) _DailySpendStrip(days: data.byDay),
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
                usd(row.costMicros),
                role: InkTextRole.bodyCompact,
                color: theme.inkPrimary,
              ),
            ),
      ],
    );
  }
}

/// Compact daily settled spend bar strip rendered inside Wallet Shield settings.
class _DailySpendStrip extends StatelessWidget {
  const _DailySpendStrip({required this.days});

  final List<EngineDailySpendRow> days;

  @override
  Widget build(BuildContext context) {
    if (days.isEmpty) return const SizedBox.shrink();
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final rtl = l10n.textDirection == TextDirection.rtl;
    final maxCost = days.fold<int>(
      0,
      (m, d) => d.costMicros > m ? d.costMicros : m,
    );
    String iso(String s) => rtl ? l10n.isolateLtr(s) : s;
    final first = days.first.dayUtc, last = days.last.dayUtc;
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
                first == last
                    ? iso(first)
                    : l10n.joinMeta([iso(first), iso(last)]),
                role: InkTextRole.captionMeta,
                color: theme.inkMuted,
              ),
            ],
          ),
          const SizedBox(height: 8),
          SizedBox(
            height: 44,
            child: Row(
              spacing: 4,
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                for (final r in days)
                  Expanded(child: _bar(theme, l10n, r, maxCost, rtl)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _bar(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineDailySpendRow r,
    int maxCost,
    bool rtl,
  ) {
    final h = l10n.t(L10nKey.settingsBudgetBreakdownDailyBarSemantics, {
      'day': rtl ? l10n.isolateLtr(r.dayUtc) : r.dayUtc,
      'cost': formatMicrosUsd(r.costMicros, showSubCent: true, isolateLtr: rtl),
      'requests': r.requests,
    });
    final frac = maxCost <= 0 ? 0.0 : (r.costMicros / maxCost).clamp(0.0, 1.0);
    return Semantics(
      label: h,
      child: HoverHint(
        message: h,
        child: Align(
          alignment: Alignment.bottomCenter,
          child: Container(
            height: 4.0 + frac * 36.0,
            decoration: BoxDecoration(
              color: r.costMicros > 0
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
                  const BistreIcon.accent(BistreUiIcon.shield),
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
