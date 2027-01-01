import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/layout/formatters.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_ledger_widgets.dart' show SettingsLtrMetricText;

/// Editorial 30-day settled wallet spend breakdown and CSV/JSON ledger export
/// rendered inside Settings > Safety.
class WalletSpendBreakdownSection extends StatefulWidget {
  const WalletSpendBreakdownSection({super.key, required this.controller});

  final FolioController controller;

  @override
  State<WalletSpendBreakdownSection> createState() =>
      _WalletSpendBreakdownSectionState();
}

class _WalletSpendBreakdownSectionState
    extends State<WalletSpendBreakdownSection> {
  static const int _kWindowMs = 30 * 24 * 60 * 60 * 1000,
      _kMaxBuckets = 6,
      _kMaxDailyBuckets = 7;

  WalletSpendBreakdown? _breakdown;
  bool _loading = false, _exporting = false;
  int _loadEpoch = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_loadBreakdown());
  }

  @override
  void didUpdateWidget(covariant WalletSpendBreakdownSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      unawaited(_loadBreakdown());
    }
  }

  int _sinceMs() => widget.controller.now().millisecondsSinceEpoch - _kWindowMs;

  Future<void> _loadBreakdown() async {
    final epoch = ++_loadEpoch;
    if (mounted) setState(() => _loading = true);
    final next = await widget.controller.otaStorageController
        .walletSpendBreakdown(sinceUnixMs: _sinceMs());
    if (!mounted || _loadEpoch != epoch) return;
    setState(() {
      _breakdown = next;
      _loading = false;
    });
  }

  Future<void> _export(String format, String label) async {
    if (_exporting) return;
    setState(() => _exporting = true);
    try {
      final raw = await widget.controller.otaStorageController
          .exportWalletLedger(sinceUnixMs: _sinceMs(), format: format);
      if (!mounted || raw == null) return;
      await Clipboard.setData(ClipboardData(text: raw));
      if (!mounted) return;
      widget.controller.showToast(
        L10nKey.settingsSafetyExportCopied,
        args: {'format': label},
      );
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  String _meta(BistreLocalizationController l, int reqs, int inp, int out) =>
      l.joinMeta([
        '×$reqs',
        l.t(L10nKey.chatTokensMeta, {
          'input': l.compactCount(inp),
          'output': l.compactCount(out),
        }),
      ]);

  String _purposeLabel(BistreLocalizationController l, String key) =>
      switch (key) {
        'chat' => l.t(L10nKey.settingsSafetySpendPurposeChat),
        'helper' => l.t(L10nKey.settingsSafetySpendPurposeHelper),
        'title' => l.t(L10nKey.settingsSafetySpendPurposeTitle),
        'summary' => l.t(L10nKey.settingsSafetySpendPurposeSummary),
        'translation' => l.t(L10nKey.settingsSafetySpendPurposeTranslation),
        'voice' => l.t(L10nKey.settingsSafetySpendPurposeVoice),
        _ => key,
      };

  Widget _rowsGroup<T>(
    BistreThemeData t,
    BistreLocalizationController l,
    Key key,
    L10nKey headingKey,
    Iterable<T> items, {
    required String Function(T) labelOf,
    required String Function(T) metaOf,
    required int Function(T) costOf,
    required bool ltr,
  }) => KeyedSubtree(
    key: key,
    child: bistreColumn([
      BistreSpacing.steb(BistreSpacing.s4, 10, BistreSpacing.s4, 4).pad(
        InkText(
          l.t(headingKey),
          role: InkTextRole.sectionEyebrow,
          color: t.inkMuted,
          isHeader: true,
        ),
      ),
      for (final (i, item) in items.indexed) ...[
        if (i > 0) const FolioDivider(),
        BistreSpacing.xy(BistreSpacing.s4, 9).pad(
          LabelControlLayout(
            gap: BistreSpacing.s12,
            label: bistreColumn(
              [
                InkText.compact(
                  labelOf(item),
                  color: t.inkPrimary,
                  singleLine: true,
                  textDirection: ltr ? TextDirection.ltr : null,
                ),
                SettingsLtrMetricText(metaOf(item), color: t.inkMuted),
              ],
              spacing: 2,
              start: true,
            ),
            control: SettingsLtrMetricText(
              formatLocalizedUsd(l, costOf(item)),
              color: t.inkPrimary,
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
      ],
    ]),
  );

  Widget _group(
    BistreThemeData t,
    BistreLocalizationController l,
    Key key,
    L10nKey headingKey,
    List<WalletUsageBucket> buckets,
    String Function(WalletUsageBucket) labelOf, {
    required bool ltr,
  }) => _rowsGroup<WalletUsageBucket>(
    t,
    l,
    key,
    headingKey,
    buckets.take(_kMaxBuckets),
    labelOf: labelOf,
    metaOf: (b) => _meta(l, b.requests, b.inputTokens, b.outputTokens),
    costOf: (b) => b.costMicros,
    ltr: ltr,
  );

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context), l = BistreLocalizations.of(context);
    final data = _breakdown;
    Widget action(
      String id,
      L10nKey lbl,
      BistreUiIcon icon,
      VoidCallback? tap,
    ) => EngravedButton(
      key: Key(id),
      label: l.t(lbl),
      compact: true,
      icon: icon,
      onPressed: tap,
    );
    return BistreSettingsSection(
      key: const Key('safety_spend_breakdown_section'),
      anchorKey: 'trust.spend_breakdown',
      title: l.t(L10nKey.settingsSafetySpendBreakdownHeading),
      children: [
        if (data == null || data.isEmpty)
          FolioEmptyState.compact(
            key: const Key('safety_spend_empty'),
            icon: BistreUiIcon.shield,
            title: l.t(L10nKey.settingsSafetySpendEmpty),
          )
        else ...[
          BistreSpacing.xy(BistreSpacing.s4, BistreSpacing.s12).pad(
            LabelControlLayout(
              key: const Key('safety_spend_summary_row'),
              gap: BistreSpacing.s12,
              label: SettingsLtrMetricText(
                _meta(
                  l,
                  data.totalRequests,
                  data.totalInputTokens,
                  data.totalOutputTokens,
                ),
                color: t.inkSecondary,
              ),
              control: SettingsLtrMetricText(
                formatLocalizedUsd(l, data.totalCostMicros),
                key: const Key('safety_spend_total_cost'),
                role: InkTextRole.labelStrong,
                color: t.inkPrimary,
              ),
            ),
          ),
          if (data.byModel.isNotEmpty)
            _group(
              t,
              l,
              const Key('safety_spend_by_model'),
              L10nKey.settingsSafetySpendByModel,
              data.byModel,
              (b) => b.key,
              ltr: true,
            ),
          if (data.byProvider.isNotEmpty)
            _group(
              t,
              l,
              const Key('safety_spend_by_provider'),
              L10nKey.settingsSafetySpendByProvider,
              data.byProvider,
              (b) =>
                  widget.controller.providers
                      .where((p) => p.id == b.key)
                      .firstOrNull
                      ?.name ??
                  b.key,
              ltr: false,
            ),
          if (data.byPurpose.isNotEmpty)
            _group(
              t,
              l,
              const Key('safety_spend_by_purpose'),
              L10nKey.settingsSafetySpendByPurpose,
              data.byPurpose,
              (b) => _purposeLabel(l, b.key),
              ltr: false,
            ),
          if (data.byDay.isNotEmpty)
            _rowsGroup<WalletDailyUsage>(
              t,
              l,
              const Key('safety_spend_by_day'),
              L10nKey.settingsSafetySpendByDay,
              data.byDay.reversed.take(_kMaxDailyBuckets),
              labelOf: (d) => d.dayUtc,
              metaOf: (d) =>
                  _meta(l, d.requests, d.inputTokens, d.outputTokens),
              costOf: (d) => d.costMicros,
              ltr: true,
            ),
        ],
        BistreSpacing.xy(BistreSpacing.s4, BistreSpacing.s12).pad(
          BistreActionBar(
            secondary: [
              action(
                'safety_export_csv_btn',
                L10nKey.settingsSafetyExportCsv,
                BistreUiIcon.copy,
                _exporting ? null : () => unawaited(_export('csv', 'CSV')),
              ),
              action(
                'safety_export_json_btn',
                L10nKey.settingsSafetyExportJson,
                BistreUiIcon.copy,
                _exporting ? null : () => unawaited(_export('json', 'JSON')),
              ),
              action(
                'safety_spend_refresh_btn',
                L10nKey.settingsStorageRefreshFiles,
                BistreUiIcon.refresh,
                _loading ? null : () => unawaited(_loadBreakdown()),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
