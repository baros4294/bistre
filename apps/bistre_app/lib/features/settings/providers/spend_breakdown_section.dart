import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/layout/formatters.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/folio_async_panel.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';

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
  AsyncPanelState<EngineWalletSpendBreakdown> _state =
      const AsyncPanelState<EngineWalletSpendBreakdown>.loading();
  int _loadSeq = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_loadRange(_range, fromInit: true));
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

  static bool _isEmptyBreakdown(EngineWalletSpendBreakdown data) =>
      data.byModel.isEmpty &&
      data.byProvider.isEmpty &&
      data.byPurpose.isEmpty &&
      data.totalCostMicros == 0;

  Future<void> _loadRange(
    SpendBreakdownRange range, {
    bool fromInit = false,
  }) async {
    final seq = ++_loadSeq;
    final prior = _state.dataOrNull;
    final pendingState = prior != null
        ? AsyncPanelState<EngineWalletSpendBreakdown>.refreshing(prior)
        : const AsyncPanelState<EngineWalletSpendBreakdown>.loading();
    if (!fromInit && mounted) {
      setState(() => _state = pendingState);
    } else {
      _state = pendingState;
    }
    try {
      final data = await widget.controller.gateway.getWalletSpendBreakdown(
        _sinceFor(range),
      );
      if (!mounted || seq != _loadSeq) return;
      setState(() {
        _state = _isEmptyBreakdown(data)
            ? const AsyncPanelState<EngineWalletSpendBreakdown>.empty()
            : AsyncPanelState<EngineWalletSpendBreakdown>.ready(data);
      });
    } catch (e) {
      widget.controller.noteNonFatal('wallet_spend_breakdown', e);
      if (!mounted || seq != _loadSeq) return;
      setState(
        () => _state = AsyncPanelState<EngineWalletSpendBreakdown>.error(e),
      );
    }
  }

  void _selectRange(SpendBreakdownRange next) {
    if (_range == next) return;
    setState(() => _range = next);
    unawaited(_loadRange(next));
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
    SpendBreakdownGrouping.model => [
      for (final r in data.byModel)
        (
          label: rtl ? l10n.isolateLtr(r.key) : r.key,
          requests: r.requests,
          tokens: r.totalTokens,
          costMicros: r.costMicros,
        ),
    ],
    SpendBreakdownGrouping.provider => [
      for (final r in data.byProvider)
        (
          label: _providerName(r.key),
          requests: r.requests,
          tokens: r.totalTokens,
          costMicros: r.costMicros,
        ),
    ],
    SpendBreakdownGrouping.purpose => [
      for (final u in data.byPurpose)
        (
          label: l10n.t(_purposeLabel(u.purpose)),
          requests: u.requests,
          tokens: u.totalTokens,
          costMicros: u.costMicros,
        ),
    ],
  };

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
    WaxSealStatus badgeStatus,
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
                  _filterChip(
                    l10n,
                    keyName: _rangeKeyName(r),
                    labelKey: _rangeLabel(r),
                    hintKey: L10nKey.settingsBudgetBreakdownRangeHint,
                    hintParam: 'range',
                    selected: _range == r,
                    onSelected: () => _selectRange(r),
                  ),
              ],
            ),
            WaxSealBadge(
              key: const ValueKey<String>('spend_breakdown_total_badge'),
              label: totalCostLabel,
              status: badgeStatus,
            ),
          ],
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final g in SpendBreakdownGrouping.values)
              _filterChip(
                l10n,
                keyName: _groupKeyName(g),
                labelKey: _groupLabel(g),
                hintKey: L10nKey.settingsBudgetBreakdownGroupHint,
                hintParam: 'group',
                selected: _group == g,
                onSelected: () => setState(() => _group = g),
              ),
          ],
        ),
      ],
    ),
  );

  Widget _buildEmptyNote(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) => Padding(
    padding: const EdgeInsetsDirectional.fromSTEB(16, 12, 16, 14),
    child: InkText(
      l10n.t(L10nKey.settingsBudgetBreakdownEmpty),
      role: InkTextRole.captionMeta,
      color: theme.inkSecondary,
    ),
  );

  Widget _buildRows(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    bool rtl,
    EngineWalletSpendBreakdown data,
  ) {
    final rows = _activeRows(data, l10n, rtl);
    if (rows.isEmpty) return _buildEmptyNote(theme, l10n);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < rows.length; i++) ...[
          if (i > 0) const FolioDivider(),
          BistreSettingRow(
            label: rows[i].label,
            description: l10n.t(
              L10nKey.settingsBudgetBreakdownRowMeta,
              <String, Object?>{
                'requests': rows[i].requests,
                'tokens': l10n.compactCount(rows[i].tokens),
              },
            ),
            trailing: InkText(
              formatMicrosUsd(
                rows[i].costMicros,
                showSubCent: true,
                isolateLtr: rtl,
              ),
              role: InkTextRole.bodyCompact,
              color: theme.inkPrimary,
            ),
          ),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final rtl = l10n.textDirection == TextDirection.rtl;
    final (totalCostLabel, badgeStatus) = switch (_state) {
      AsyncPanelLoading<EngineWalletSpendBreakdown>() ||
      AsyncPanelError<EngineWalletSpendBreakdown>() => (
        '--',
        WaxSealStatus.neutral,
      ),
      AsyncPanelEmpty<EngineWalletSpendBreakdown>() => (
        formatMicrosUsd(0, showSubCent: true, isolateLtr: rtl),
        WaxSealStatus.ok,
      ),
      AsyncPanelReady<EngineWalletSpendBreakdown>(:final data) ||
      AsyncPanelRefreshing<EngineWalletSpendBreakdown>(:final data) => (
        formatMicrosUsd(
          data.totalCostMicros,
          showSubCent: true,
          isolateLtr: rtl,
        ),
        WaxSealStatus.ok,
      ),
    };

    return BistreSettingsSection(
      title: l10n.t(L10nKey.settingsBudgetBreakdownHeading),
      children: [
        _buildFilters(l10n, totalCostLabel, badgeStatus),
        FolioAsyncPanel<EngineWalletSpendBreakdown>(
          state: _state,
          reduceMotionOverride: widget.controller.reduceMotionOverride,
          emptyAnnouncement: l10n.t(L10nKey.settingsBudgetBreakdownEmpty),
          onRetry: () => unawaited(_loadRange(_range)),
          emptyBuilder: (_) => _buildEmptyNote(theme, l10n),
          builder: (_, data) => _buildRows(theme, l10n, rtl, data),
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
