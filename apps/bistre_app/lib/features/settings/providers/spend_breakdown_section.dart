import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/layout/formatters.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/file_transfer_host.dart';
import '../../shell/controller/folio_controller.dart';
import 'daily_spend_strip.dart';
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

  Future<void> _exportLedger(String format) async {
    final l10n = BistreLocalizations.of(context);
    final isCsv = format == 'csv';
    final outcome = await BistreFileTransferHost.saveFileWith(
      title: l10n.t(L10nKey.settingsBudgetExportDialogTitle),
      defaultName: 'bistre-wallet-ledger.$format',
      filterLabel: l10n.t(
        isCsv
            ? L10nKey.settingsBudgetExportFilterCsv
            : L10nKey.settingsBudgetExportFilterJson,
      ),
      filterSpec: '*.$format',
      writeToPath: (destPath) async {
        try {
          final payload = await widget.controller.gateway.exportWalletLedger(
            _sinceFor(_range),
            format,
          );
          await File(destPath).writeAsString(payload, flush: true);
          return true;
        } catch (e) {
          widget.controller.noteNonFatal('export_wallet_ledger', e);
          return false;
        }
      },
    );
    if (!mounted) return;
    if (outcome == SaveFileResult.saved) {
      widget.controller.showToast(L10nKey.toastExported);
    } else if (outcome == SaveFileResult.writeFailed ||
        outcome == SaveFileResult.commitFailed) {
      widget.controller.showToast(
        L10nKey.diagStorageIoError,
        tone: ToastTone.error,
      );
    }
  }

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
    if (_group == SpendBreakdownGrouping.purpose) {
      return [
        for (final u in data.byPurpose)
          (
            label: l10n.t(spendPurposeLabel(u.purpose)),
            requests: u.requests,
            tokens: u.totalTokens,
            costMicros: u.costMicros,
          ),
      ];
    }
    final isModel = _group == SpendBreakdownGrouping.model;
    final src = isModel ? data.byModel : data.byProvider;
    return [
      for (final r in src)
        (
          label: isModel
              ? (rtl ? l10n.isolateLtr(r.key) : r.key)
              : _providerName(r.key),
          requests: r.requests,
          tokens: r.totalTokens,
          costMicros: r.costMicros,
        ),
    ];
  }

  Widget _filterChip(
    BistreLocalizationController l10n, {
    required String keyName,
    required L10nKey labelKey,
    required L10nKey hintKey,
    required String hintParam,
    required bool selected,
    required VoidCallback onSelected,
  }) {
    final label = l10n.t(labelKey);
    return InkChip(
      key: ValueKey<String>(keyName),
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
    Widget chipRow(List<Widget> children, {bool spread = false}) => Wrap(
      spacing: 6,
      runSpacing: 6,
      crossAxisAlignment: spread
          ? WrapCrossAlignment.center
          : WrapCrossAlignment.start,
      alignment: spread ? WrapAlignment.spaceBetween : WrapAlignment.start,
      children: children,
    );
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(16, 12, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          chipRow(spread: true, [
            chipRow([
              for (final r in SpendBreakdownRange.values)
                _filterChip(
                  l10n,
                  keyName: r.keyName,
                  labelKey: r.label,
                  hintKey: L10nKey.settingsBudgetBreakdownRangeHint,
                  hintParam: 'range',
                  selected: _range == r,
                  onSelected: () => _selectRange(r),
                ),
            ]),
            WaxSealBadge(
              key: const ValueKey<String>('spend_breakdown_total_badge'),
              label: totalCostLabel,
            ),
          ]),
          const SizedBox(height: 8),
          chipRow(spread: true, [
            chipRow([
              for (final g in SpendBreakdownGrouping.values)
                _filterChip(
                  l10n,
                  keyName: g.keyName,
                  labelKey: g.label,
                  hintKey: L10nKey.settingsBudgetBreakdownGroupHint,
                  hintParam: 'group',
                  selected: _group == g,
                  onSelected: () => setState(() => _group = g),
                ),
            ]),
            chipRow([
              for (final (fmt, label) in const [
                ('csv', L10nKey.settingsBudgetExportCsv),
                ('json', L10nKey.settingsBudgetExportJson),
              ])
                EngravedButton(
                  key: ValueKey<String>('spend_export_$fmt'),
                  label: l10n.t(label),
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
    final totalCostLabel = formatMicrosUsd(
      data.totalCostMicros,
      showSubCent: true,
      isolateLtr: rtl,
    );

    return BistreSettingsSection(
      title: l10n.t(L10nKey.settingsBudgetBreakdownHeading),
      children: [
        _buildFilters(l10n, totalCostLabel),
        if (data.byDay.isNotEmpty) DailySpendStrip(days: data.byDay),
        if (rows.isEmpty)
          Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(16, 4, 16, 14),
            child: InkText(
              l10n.t(L10nKey.settingsBudgetBreakdownEmpty),
              role: InkTextRole.captionMeta,
              color: theme.inkSecondary,
            ),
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
