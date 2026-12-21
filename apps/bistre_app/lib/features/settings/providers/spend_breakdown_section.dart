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

  static L10nKey _rangeLabel(SpendBreakdownRange r) => switch (r) {
    SpendBreakdownRange.today => L10nKey.settingsBudgetBreakdownRangeToday,
    SpendBreakdownRange.week => L10nKey.settingsBudgetBreakdownRange7d,
    SpendBreakdownRange.month => L10nKey.settingsBudgetBreakdownRange30d,
    SpendBreakdownRange.allTime => L10nKey.settingsBudgetBreakdownRangeAll,
  };

  static String _rangeKeyName(SpendBreakdownRange r) => switch (r) {
    SpendBreakdownRange.today => 'spend_range_today',
    SpendBreakdownRange.week => 'spend_range_7d',
    SpendBreakdownRange.month => 'spend_range_30d',
    SpendBreakdownRange.allTime => 'spend_range_all',
  };

  static L10nKey _groupLabel(SpendBreakdownGrouping g) => switch (g) {
    SpendBreakdownGrouping.model => L10nKey.settingsBudgetBreakdownGroupModel,
    SpendBreakdownGrouping.provider =>
      L10nKey.settingsBudgetBreakdownGroupProvider,
    SpendBreakdownGrouping.purpose =>
      L10nKey.settingsBudgetBreakdownGroupPurpose,
  };

  static String _groupKeyName(SpendBreakdownGrouping g) => switch (g) {
    SpendBreakdownGrouping.model => 'spend_group_model',
    SpendBreakdownGrouping.provider => 'spend_group_provider',
    SpendBreakdownGrouping.purpose => 'spend_group_purpose',
  };

  static L10nKey _purposeLabel(EngineSpendPurpose p) => switch (p) {
    EngineSpendPurpose.chat => L10nKey.settingsDefaultModelsUsageChat,
    EngineSpendPurpose.helper => L10nKey.settingsDefaultModelsUsageHelper,
    EngineSpendPurpose.title => L10nKey.settingsDefaultModelsUsageTitle,
    EngineSpendPurpose.summary => L10nKey.settingsDefaultModelsUsageSummary,
    EngineSpendPurpose.translation =>
      L10nKey.settingsDefaultModelsUsageTranslation,
    EngineSpendPurpose.voice => L10nKey.settingsDefaultModelsUsageVoice,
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
  ) => switch (_group) {
    SpendBreakdownGrouping.model =>
      data.byModel
          .map(
            (r) => (
              label: rtl ? l10n.isolateLtr(r.key) : r.key,
              requests: r.requests,
              tokens: r.totalTokens,
              costMicros: r.costMicros,
            ),
          )
          .toList(growable: false),
    SpendBreakdownGrouping.provider =>
      data.byProvider
          .map(
            (r) => (
              label: _providerName(r.key),
              requests: r.requests,
              tokens: r.totalTokens,
              costMicros: r.costMicros,
            ),
          )
          .toList(growable: false),
    SpendBreakdownGrouping.purpose =>
      data.byPurpose
          .map(
            (u) => (
              label: l10n.t(_purposeLabel(u.purpose)),
              requests: u.requests,
              tokens: u.totalTokens,
              costMicros: u.costMicros,
            ),
          )
          .toList(growable: false),
  };

  Widget _buildFilters(
    BistreLocalizationController l10n,
    String totalCostLabel,
  ) => Padding(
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
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final r in SpendBreakdownRange.values)
                  InkChip(
                    key: ValueKey<String>(_rangeKeyName(r)),
                    label: l10n.t(_rangeLabel(r)),
                    selected: _range == r,
                    onSelected: () => _selectRange(r),
                  ),
              ],
            ),
            WaxSealBadge(
              key: const ValueKey<String>('spend_breakdown_total_badge'),
              label: totalCostLabel,
            ),
          ],
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          alignment: WrapAlignment.spaceBetween,
          children: [
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final g in SpendBreakdownGrouping.values)
                  InkChip(
                    key: ValueKey<String>(_groupKeyName(g)),
                    label: l10n.t(_groupLabel(g)),
                    selected: _group == g,
                    onSelected: () => setState(() => _group = g),
                  ),
              ],
            ),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                EngravedButton(
                  key: const ValueKey<String>('spend_export_csv'),
                  label: l10n.t(L10nKey.settingsBudgetExportCsv),
                  compact: true,
                  onPressed: () => unawaited(_exportLedger('csv')),
                ),
                EngravedButton(
                  key: const ValueKey<String>('spend_export_json'),
                  label: l10n.t(L10nKey.settingsBudgetExportJson),
                  compact: true,
                  onPressed: () => unawaited(_exportLedger('json')),
                ),
              ],
            ),
          ],
        ),
      ],
    ),
  );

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
