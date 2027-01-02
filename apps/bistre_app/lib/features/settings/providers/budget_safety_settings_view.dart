import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/layout/formatters.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/folio_activity_indicators.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/schema_settings_sheet.dart';
import '../shared/settings_helpers.dart';
import '../shared/settings_layout_surface.dart';
import '../shared/settings_ledger_widgets.dart';
import '../shared/settings_rows.dart';
import 'wallet_spend_breakdown_section.dart';

/// Safety Studio:
/// - Explicit Unlimited spending toggle (`walletDailyCeilingMicros == null`)
/// - Validated USD daily spending limit + quick chips
/// - Live today's Wallet Shield spend readout & progress bar
/// - Privacy toggles (Private requests + Mask window title & notifications)
/// - Tool access preset
class BudgetSafetySettingsView extends StatefulWidget {
  const BudgetSafetySettingsView({super.key, required this.controller});

  final FolioController controller;

  @override
  State<BudgetSafetySettingsView> createState() =>
      _BudgetSafetySettingsViewState();
}

class _BudgetSafetySettingsViewState extends State<BudgetSafetySettingsView> {
  final ScrollController _scrollCtrl = ScrollController();
  final TextEditingController _customAmountCtrl = TextEditingController();
  final FocusNode _customAmountFocus = FocusNode();
  bool _customAmountInvalid = false;
  bool _customSelected = false;

  static const List<(int, String)> _quickCaps = <(int, String)>[
    (1000000, r'$1.00'),
    (5000000, r'$5.00'),
    (25000000, r'$25.00'),
    (100000000, r'$100.00'),
  ];

  @override
  void initState() {
    super.initState();
    _syncAmountInput();
  }

  @override
  void dispose() {
    disposeNotifiers([_scrollCtrl, _customAmountCtrl, _customAmountFocus]);
    super.dispose();
  }

  void _syncAmountInput() {
    final cap = widget.controller.settings.walletDailyCeilingMicros;
    if (cap != null) {
      _customAmountCtrl.text = formatMicrosUsd(cap, includeSymbol: false);
    } else if (_customAmountCtrl.text.isEmpty) {
      _customAmountCtrl.text = '10.00';
    }
  }

  void _applyCap(int micros) {
    final isPreset = _quickCaps.any((p) => p.$1 == micros);
    setState(() {
      _customAmountInvalid = false;
      _customSelected = !isPreset;
    });
    if (!isImeComposing(_customAmountCtrl.value)) {
      _customAmountCtrl.text = formatMicrosUsd(micros, includeSymbol: false);
    }
    unawaited(
      widget.controller.applySettingMutation(
        EngineSettingMutation.intValue('wallet_daily_ceiling_micros', micros),
      ),
    );
  }

  bool _commitCustomAmount({required bool fromDeactivate, bool force = false}) {
    if (!force && widget.controller.settings.isWalletUnlimited) return true;
    final parsed = FolioController.parseUsdToMicros(_customAmountCtrl.text);
    if (parsed == null || parsed <= 0) {
      if (!fromDeactivate && mounted) {
        setState(() => _customAmountInvalid = true);
      }
      return false;
    }
    if (!force &&
        parsed == widget.controller.settings.walletDailyCeilingMicros) {
      if (!fromDeactivate && _customAmountInvalid && mounted) {
        setState(() => _customAmountInvalid = false);
      }
      return true;
    }
    if (fromDeactivate) {
      unawaited(
        widget.controller.applySettingMutation(
          EngineSettingMutation.intValue('wallet_daily_ceiling_micros', parsed),
        ),
      );
      return true;
    }
    _applyCap(parsed);
    return true;
  }

  void _applyCustomAmount() =>
      _commitCustomAmount(fromDeactivate: false, force: true);

  Widget _buildDailyLimitInput(
    BuildContext context,
    BistreLocalizationController l10n,
    VoidCallback markDirty,
  ) => bistreWrap(
    [
      SizedBox(
        width: math.min(
          math.max(120.0, MediaQuery.sizeOf(context).width - 64.0),
          textScaledWidth(context, 156),
        ),
        child: QuillInput(
          controller: _customAmountCtrl,
          focusNode: _customAmountFocus,
          placeholder: l10n.t(L10nKey.placeholderAmountUsd),
          semanticsLabel: l10n.t(L10nKey.settingsBudgetCustomAmount),
          errorText: _customAmountInvalid
              ? l10n.t(L10nKey.settingsBudgetInvalidAmount)
              : null,
          maxLines: 1,
          inset: true,
          submitOnEnter: false,
          textDirection: TextDirection.ltr,
          technical: true,
          onChanged: (_) {
            markDirty();
            if (_customAmountInvalid) {
              setState(() => _customAmountInvalid = false);
            }
          },
          onSubmitted: _applyCustomAmount,
        ),
      ),
      EngravedButton(
        label: l10n.t(L10nKey.settingsBudgetApplyAmount),
        primary: true,
        compact: true,
        onPressed: _applyCustomAmount,
      ),
    ],
    spacing: 8,
    runSpacing: 6,
    crossAxisAlignment: _customAmountInvalid
        ? WrapCrossAlignment.start
        : WrapCrossAlignment.center,
  );

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    return ListenableBuilder(
      listenable: ctrl.stores.modelPicker,
      builder: (context, _) => _buildBody(context, ctrl),
    );
  }

  Widget _buildBody(BuildContext context, FolioController ctrl) {
    final l10n = BistreLocalizations.of(context);
    final s = ctrl.settings, isUnlimited = s.isWalletUnlimited;
    final capMicros = s.walletDailyCeilingMicros;
    final syncedCap = capMicros != null
        ? formatMicrosUsd(capMicros, includeSymbol: false)
        : (_customAmountCtrl.text.isEmpty ? '10.00' : _customAmountCtrl.text);
    final rtl = l10n.textDirection == TextDirection.rtl;
    final dailySpend = ctrl.walletDailySpendMicros;
    final spentStr = formatMicrosUsd(dailySpend, isolateLtr: rtl);
    final capStr = capMicros != null
        ? formatMicrosUsd(capMicros, isolateLtr: rtl)
        : l10n.t(L10nKey.settingsBudgetUnlimited);
    final ratio = (capMicros != null && capMicros > 0)
        ? (dailySpend / capMicros).clamp(0.0, 1.0)
        : 0.0;
    final spendBadgeLabel = isUnlimited ? spentStr : '$spentStr / $capStr';
    final percentLabel = isUnlimited ? null : '${(ratio * 100).round()}%';

    return AutoCommitSettingsField(
      controller: _customAmountCtrl,
      focusNode: _customAmountFocus,
      syncedValue: syncedCap,
      autoSync: capMicros != null && !_customAmountInvalid,
      commitEnabled: !isUnlimited,
      onCommit: _commitCustomAmount,
      builder: (context, markDirty) => settingsScrollPage(
        context,
        controller: _scrollCtrl,
        child: bistreColumn([
          BudgetTodaySpendCard(
            spendBadgeLabel: spendBadgeLabel,
            percentLabel: percentLabel,
            isUnlimited: isUnlimited,
            ratio: ratio,
            reduceMotionOverride: ctrl.reduceMotionOverride,
          ),
          SchemaSettingsSheet(
            controller: ctrl,
            sectionIds: const ['trust.budget', 'trust.prices'],
            excludeRowIds: isUnlimited
                ? const {'wallet_daily_ceiling_micros'}
                : const <String>{},
            suppressDescriptionRowIds: const {'pricing_auto_refresh'},
            customRowBuilders: {
              'wallet_unlimited': (_) => settingsToggleRow(
                anchorKey: 'trust.unlimited',
                label: l10n.t(L10nKey.settingsBudgetUnlimitedToggle),
                value: isUnlimited,
                reduceMotionOverride: ctrl.reduceMotionOverride,
                onChanged: (unlimited) {
                  if (unlimited) {
                    setState(() => _customAmountInvalid = false);
                    unawaited(
                      ctrl.applySettingMutation(
                        const EngineSettingMutation.boolValue(
                          'wallet_unlimited',
                          true,
                        ),
                      ),
                    );
                  } else {
                    final parsed =
                        FolioController.parseUsdToMicros(
                          _customAmountCtrl.text,
                        ) ??
                        10000000;
                    _applyCap(parsed > 0 ? parsed : 10000000);
                  }
                },
              ),
              'wallet_daily_ceiling_micros': (ctx) {
                final isPreset = _quickCaps.any((p) => p.$1 == capMicros);
                final showCustom =
                    _customSelected || (capMicros != null && !isPreset);
                return BistreSettingRow(
                  anchorKey: 'trust.daily_limit',
                  label: l10n.t(L10nKey.settingsBudgetCustomAmount),
                  clampedTrailing: true,
                  trailing: BistreDropdown<int?>(
                    key: const ValueKey('budget_quick_cap_dropdown'),
                    semanticsLabel: l10n.t(L10nKey.settingsBudgetCustomAmount),
                    expand: true,
                    searchable: true,
                    reduceMotionOverride: ctrl.reduceMotionOverride,
                    selected: showCustom ? null : capMicros,
                    onSelected: (micros) {
                      if (micros != null) {
                        _applyCap(micros);
                      } else {
                        setState(() {
                          _customSelected = true;
                          _customAmountInvalid = false;
                        });
                        restoreFocusNextFrame(_customAmountFocus);
                      }
                    },
                    options: [
                      BistreDropdownOption<int?>(
                        value: null,
                        label: l10n.t(L10nKey.settingsBudgetCustomAmount),
                      ),
                      for (final preset in _quickCaps)
                        BistreDropdownOption<int?>(
                          value: preset.$1,
                          label: rtl ? l10n.isolateLtr(preset.$2) : preset.$2,
                        ),
                    ],
                  ),
                  bottomSpacing: showCustom ? BistreSpacing.s12 : 0,
                  bottom: DisclosureReveal(
                    open: showCustom,
                    reduceMotionOverride: ctrl.reduceMotionOverride,
                    childBuilder: (_) =>
                        _buildDailyLimitInput(ctx, l10n, markDirty),
                  ),
                );
              },
            },
            rowBottomBuilders: {
              'pricing_auto_refresh': (_) => EngravedButton(
                key: const Key('safety_refresh_prices_btn'),
                label: l10n.t(L10nKey.settingsPricesRefreshNow),
                compact: true,
                icon: BistreUiIcon.refresh,
                onPressed: () =>
                    unawaited(ctrl.modelCatalogController.refreshPrices()),
              ).align(AlignmentDirectional.centerStart),
            },
          ),
          WalletSpendBreakdownSection(controller: ctrl),
          SchemaSettingsSheet(
            controller: ctrl,
            sectionIds: const ['trust.privacy', 'trust.preset'],
            suppressDescriptionRowIds: const {
              'provider_stateless_default',
              'mask_window_title',
            },
          ),
        ], spacing: BistreSpacing.s24),
      ),
    );
  }
}

class BudgetTodaySpendCard extends StatelessWidget {
  const BudgetTodaySpendCard({
    super.key,
    required this.spendBadgeLabel,
    required this.isUnlimited,
    required this.ratio,
    required this.reduceMotionOverride,
    this.percentLabel,
  });

  final String spendBadgeLabel;
  final String? percentLabel;
  final bool isUnlimited, reduceMotionOverride;
  final double ratio;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final critical = !isUnlimited && ratio >= 0.95;
    final approaching = !isUnlimited && !critical && ratio >= 0.75;
    final barColor = critical
        ? theme.statusErr
        : approaching
        ? theme.statusWarn
        : theme.accentBrass;
    final rubricColor = isUnlimited ? theme.statusOk : barColor;
    final statusTone = isUnlimited
        ? SettingsStatusTone.ok
        : critical
        ? SettingsStatusTone.error
        : approaching
        ? SettingsStatusTone.warn
        : SettingsStatusTone.ok;
    final ruleColor = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    return bistreColumn([
      const FolioDivider(),
      Padding(
        key: const Key('budget_spend_rubric'),
        padding: const EdgeInsetsDirectional.fromSTEB(0, 12, 0, 14),
        child: bistreColumn([
          bistreWrap(
            [
              bistreRow([
                BistreIcon(BistreUiIcon.shield, size: 15, color: rubricColor),
                SettingsPageHeader(
                  title: l10n.t(L10nKey.settingsBudgetTodaySpend),
                  role: InkTextRole.titleMedium,
                  fontWeight: FontWeight.w600,
                ).flexible,
              ], spacing: 8),
              bistreWrap(
                [
                  SettingsStatusIndicator(
                    label: spendBadgeLabel,
                    tone: statusTone,
                    tabularFigures: true,
                  ),
                  if (percentLabel case final pct?)
                    SettingsLtrMetricText(
                      pct,
                      key: const Key('budget_spend_percent'),
                      color: critical || approaching
                          ? barColor
                          : theme.inkMuted,
                      fontWeight: FontWeight.w600,
                    ),
                ],
                spacing: 10,
                runSpacing: 4,
                center: true,
              ),
            ],
            spacing: 10,
            runSpacing: 6,
            alignment: WrapAlignment.spaceBetween,
            center: true,
          ),
          if (!isUnlimited)
            _CalibratedSpendBar(
              key: const ValueKey<String>('budget_calibrated_progress_bar'),
              ratio: ratio,
              barColor: barColor,
              ruleColor: ruleColor,
              reduceMotionOverride:
                  reduceMotionOverride || theme.reducedEffects,
            ),
        ], spacing: 10),
      ),
      const FolioDivider(),
    ]);
  }
}

class _CalibratedSpendBar extends StatelessWidget {
  const _CalibratedSpendBar({
    super.key,
    required this.ratio,
    required this.barColor,
    required this.ruleColor,
    required this.reduceMotionOverride,
  });

  final double ratio;
  final Color barColor, ruleColor;
  final bool reduceMotionOverride;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final w = constraints.maxWidth.isFinite ? constraints.maxWidth : 0.0;
        final bar = FolioProgressBar(
          progress: ratio,
          height: 7,
          borderless: true,
          color: barColor,
          reduceMotionOverride: reduceMotionOverride,
        );
        return Stack(
          alignment: AlignmentDirectional.centerStart,
          children: [
            FolioCarvedWell(
              radius: BistreRadius.full,
              fill: theme.reducedEffects
                  ? theme.bgSurface
                  : theme.recessedSurfaceOn(
                      theme.bgCanvas,
                      lightDepth: 0.07,
                      darkDepth: 0.32,
                    ),
              borderColor: ruleColor,
              depth: 0.85,
              child: Padding(
                padding: const EdgeInsetsDirectional.all(1.0),
                child: ClipRRect(borderRadius: BistreRadius.full, child: bar),
              ),
            ),
            if (w >= 120)
              for (final mark in const <double>[0.75, 0.90])
                PositionedDirectional(
                  start: w * mark,
                  top: 1,
                  bottom: 1,
                  width: 1.5,
                  child: ColoredBox(
                    key: ValueKey<String>(
                      'budget_threshold_tick_${(mark * 100).round()}',
                    ),
                    color: theme.reducedEffects
                        ? theme.bgCanvas
                        : theme.bgCanvas.withValues(alpha: 0.88),
                  ),
                ),
          ],
        );
      },
    );
  }
}
