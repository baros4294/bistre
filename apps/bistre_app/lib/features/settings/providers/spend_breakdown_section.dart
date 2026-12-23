import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/layout/formatters.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/overlays/hover_hint.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/folio_async_panel.dart';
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

  const SpendBreakdownRange(this.labelKey, this.keyName);
  final L10nKey labelKey;
  final String keyName;
}

enum SpendBreakdownGrouping {
  model(L10nKey.settingsBudgetBreakdownGroupModel, 'spend_group_model'),
  provider(
    L10nKey.settingsBudgetBreakdownGroupProvider,
    'spend_group_provider',
  ),
  purpose(L10nKey.settingsBudgetBreakdownGroupPurpose, 'spend_group_purpose');

  const SpendBreakdownGrouping(this.labelKey, this.keyName);
  final L10nKey labelKey;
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

typedef _SpendState = AsyncPanelState<EngineWalletSpendBreakdown>;

class _SpendBreakdownSectionState extends State<SpendBreakdownSection> {
  late BistreThemeData _t;
  late BistreLocalizationController _l;
  late bool _rtl;
  SpendBreakdownRange _range = SpendBreakdownRange.month;
  SpendBreakdownGrouping _group = SpendBreakdownGrouping.model;
  _SpendState _state = const _SpendState.loading();
  int _loadSeq = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_loadRange(_range, fromInit: true));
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

  static bool _isEmptyBreakdown(EngineWalletSpendBreakdown data) =>
      data.byModel.isEmpty &&
      data.byProvider.isEmpty &&
      data.byPurpose.isEmpty &&
      data.byDay.isEmpty &&
      data.totalCostMicros == 0;

  Future<void> _loadRange(
    SpendBreakdownRange range, {
    bool fromInit = false,
  }) async {
    final seq = ++_loadSeq, prior = _state.dataOrNull;
    final next = prior != null
        ? _SpendState.refreshing(prior)
        : const _SpendState.loading();
    void set(_SpendState s, {bool raw = false}) =>
        raw || !mounted ? _state = s : setState(() => _state = s);
    set(next, raw: fromInit);
    try {
      final d = await widget.controller.gateway.getWalletSpendBreakdown(
        _sinceFor(range),
      );
      if (!mounted || seq != _loadSeq) return;
      set(
        _isEmptyBreakdown(d) ? const _SpendState.empty() : _SpendState.ready(d),
      );
    } catch (e) {
      widget.controller.noteNonFatal('wallet_spend_breakdown', e);
      if (!mounted || seq != _loadSeq) return;
      set(_SpendState.error(e));
    }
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

  List<(String, int, int, int)> _activeRows(EngineWalletSpendBreakdown data) =>
      switch (_group) {
        SpendBreakdownGrouping.purpose => [
          for (final u in data.byPurpose)
            (
              _l.t(spendPurposeLabel(u.purpose)),
              u.requests,
              u.totalTokens,
              u.costMicros,
            ),
        ],
        final g => [
          for (final r
              in g == SpendBreakdownGrouping.model
                  ? data.byModel
                  : data.byProvider)
            (
              g == SpendBreakdownGrouping.model
                  ? (_rtl ? _l.isolateLtr(r.key) : r.key)
                  : _providerName(r.key),
              r.requests,
              r.totalTokens,
              r.costMicros,
            ),
        ],
      };

  Widget _buildFilters(String totalLabel, WaxSealStatus badgeStatus) {
    Widget wrap(List<Widget> children, {bool spread = false}) => Wrap(
      spacing: 6,
      runSpacing: 6,
      crossAxisAlignment: spread
          ? WrapCrossAlignment.center
          : WrapCrossAlignment.start,
      alignment: spread ? WrapAlignment.spaceBetween : WrapAlignment.start,
      children: children,
    );
    InkChip chip(String k, L10nKey l, bool s, VoidCallback f, bool r) {
      final text = _l.t(l);
      return InkChip(
        key: ValueKey<String>(k),
        label: text,
        tooltip: _l.t(
          r
              ? L10nKey.settingsBudgetBreakdownRangeHint
              : L10nKey.settingsBudgetBreakdownGroupHint,
          {r ? 'range' : 'group': text},
        ),
        selected: s,
        onSelected: f,
      );
    }

    return BistreSpacing.xy(16, 12).pad(
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8,
        children: [
          wrap(spread: true, [
            wrap([
              for (final r in SpendBreakdownRange.values)
                chip(
                  r.keyName,
                  r.labelKey,
                  _range == r,
                  () => _selectRange(r),
                  true,
                ),
            ]),
            WaxSealBadge(
              key: const ValueKey('spend_breakdown_total_badge'),
              label: totalLabel,
              status: badgeStatus,
            ),
          ]),
          wrap(spread: true, [
            wrap([
              for (final g in SpendBreakdownGrouping.values)
                chip(
                  g.keyName,
                  g.labelKey,
                  _group == g,
                  () => setState(() => _group = g),
                  false,
                ),
            ]),
            wrap([
              for (final (fmt, lbl) in const [
                ('csv', L10nKey.settingsBudgetExportCsv),
                ('json', L10nKey.settingsBudgetExportJson),
              ])
                EngravedButton(
                  key: ValueKey<String>('spend_export_$fmt'),
                  label: _l.t(lbl),
                  compact: true,
                  onPressed: () => unawaited(_exportLedger(fmt)),
                ),
            ]),
          ]),
        ],
      ),
    );
  }

  Widget _buildEmptyNote() => BistreSpacing.steb(16, 12, 16, 14).pad(
    InkText.caption(
      _l.t(L10nKey.settingsBudgetBreakdownEmpty),
      color: _t.inkSecondary,
    ),
  );

  Widget _buildRows(EngineWalletSpendBreakdown data) {
    final rows = _activeRows(data);
    if (rows.isEmpty && data.byDay.isEmpty) return _buildEmptyNote();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (data.byDay.isNotEmpty) _buildDailyStrip(data.byDay),
        if (data.byDay.isNotEmpty && rows.isNotEmpty) const FolioDivider(),
        if (rows.isEmpty)
          _buildEmptyNote()
        else
          for (var i = 0; i < rows.length; i++) ...[
            if (i > 0) const FolioDivider(),
            BistreSettingRow(
              label: rows[i].$1,
              description: _l.t(L10nKey.settingsBudgetBreakdownRowMeta, {
                'requests': rows[i].$2,
                'tokens': _l.compactCount(rows[i].$3),
              }),
              trailing: InkText.compact(
                formatLocalizedUsd(_l, rows[i].$4),
                color: _t.inkPrimary,
              ),
            ),
          ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    _t = BistreTheme.of(context);
    _l = BistreLocalizations.of(context);
    _rtl = _l.textDirection == TextDirection.rtl;
    final (totalCostLabel, badgeStatus) = switch (_state) {
      AsyncPanelLoading() || AsyncPanelError() => ('--', WaxSealStatus.neutral),
      AsyncPanelEmpty() => (formatLocalizedUsd(_l, 0), WaxSealStatus.ok),
      AsyncPanelReady(:final data) || AsyncPanelRefreshing(:final data) => (
        formatLocalizedUsd(_l, data.totalCostMicros),
        WaxSealStatus.ok,
      ),
    };

    return BistreSettingsSection(
      title: _l.t(L10nKey.settingsBudgetBreakdownHeading),
      children: [
        _buildFilters(totalCostLabel, badgeStatus),
        FolioAsyncPanel<EngineWalletSpendBreakdown>(
          state: _state,
          reduceMotionOverride: widget.controller.reduceMotionOverride,
          emptyAnnouncement: _l.t(L10nKey.settingsBudgetBreakdownEmpty),
          onRetry: () => unawaited(_loadRange(_range)),
          emptyBuilder: (_) => _buildEmptyNote(),
          builder: (_, data) => _buildRows(data),
        ),
      ],
    );
  }

  Widget _buildDailyStrip(List<EngineDailySpendRow> days) {
    final maxCost = days.fold(0, (m, d) => d.costMicros > m ? d.costMicros : m);
    String iso(String s) => _rtl ? _l.isolateLtr(s) : s;
    final first = days.first.dayUtc, last = days.last.dayUtc;
    Widget bar(EngineDailySpendRow r) {
      final h = _l.t(L10nKey.settingsBudgetBreakdownDailyBarSemantics, {
        'day': iso(r.dayUtc),
        'cost': formatLocalizedUsd(_l, r.costMicros),
        'requests': r.requests,
      });
      final frac = maxCost <= 0
          ? 0.0
          : (r.costMicros / maxCost).clamp(0.0, 1.0);
      return Semantics(
        label: h,
        child: HoverHint(
          message: h,
          child: Align(
            alignment: Alignment.bottomCenter,
            child: Container(
              height: 4.0 + frac * 36.0,
              decoration: BoxDecoration(
                color: r.costMicros > 0 ? _t.accentBrass : _t.borderControl,
                borderRadius: const BorderRadius.vertical(
                  top: Radius.circular(3),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return BistreSpacing.steb(16, 0, 16, 12).pad(
      Column(
        key: const ValueKey<String>('spend_daily_strip'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 4,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              InkText.caption(
                _l.t(L10nKey.settingsBudgetBreakdownDailyHeading),
                color: _t.inkSecondary,
              ),
              InkText.caption(
                first == last
                    ? iso(first)
                    : _l.joinMeta([iso(first), iso(last)]),
                color: _t.inkMuted,
              ),
            ],
          ),
          SizedBox(
            height: 44,
            child: Row(
              spacing: 4,
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [for (final r in days) bar(r).exp],
            ),
          ),
        ],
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
  final bool isUnlimited, reduceMotionOverride;
  final double ratio;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final warn = ratio >= 0.9;
    return FolioSurface(
      tone: FolioTone.elevated,
      padding: const EdgeInsetsDirectional.all(20),
      borderRadius: 14,
      boxShadow: theme.cardShadow,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 12,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            alignment: WrapAlignment.spaceBetween,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 8,
                children: [
                  const BistreIcon.accent(BistreUiIcon.shield),
                  SettingsPageHeader(
                    title: l10n.t(L10nKey.settingsBudgetTodaySpend),
                    role: InkTextRole.titleMedium,
                  ).flexible,
                ],
              ),
              WaxSealBadge(
                label: spendBadgeLabel,
                status: isUnlimited || !warn
                    ? WaxSealStatus.ok
                    : WaxSealStatus.error,
              ),
            ],
          ),
          if (!isUnlimited)
            FolioProgressBar(
              progress: ratio,
              height: 6,
              color: warn ? theme.statusErr : theme.accentBrass,
              reduceMotionOverride: reduceMotionOverride,
            ),
        ],
      ),
    );
  }
}
