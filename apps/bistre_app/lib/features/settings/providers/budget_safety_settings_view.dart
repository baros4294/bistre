import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/layout/formatters.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/composer/composer_tools_control.dart'
    show trustPresetDescriptionKey;
import '../../shell/controller/folio_controller.dart';
import '../shell/settings_helpers.dart';
import '../shell/settings_rows.dart';
import 'spend_breakdown_section.dart';

/// Safety & Budget Studio:
/// - Explicit Unlimited spending toggle (`walletDailyCeilingMicros == null`)
/// - Validated USD daily & per-chat spending limits (`A-047`) + quick chips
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
  final TextEditingController _chatLimitCtrl = TextEditingController();
  final FocusNode _chatLimitFocus = FocusNode();
  bool _customAmountInvalid = false;
  bool _chatLimitInvalid = false;
  String? _lastThreadId;
  int? _lastSyncedChatCap;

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
    disposeNotifiers(<ChangeNotifier>[
      _scrollCtrl,
      _customAmountCtrl,
      _customAmountFocus,
      _chatLimitCtrl,
      _chatLimitFocus,
    ]);
    super.dispose();
  }

  void _syncAmountInput() {
    final cap = widget.controller.settings.walletDailyCeilingMicros;
    if (cap != null) {
      _customAmountCtrl.text = formatMicrosUsd(cap, includeSymbol: false);
    } else if (_customAmountCtrl.text.isEmpty) {
      _customAmountCtrl.text = '10.00';
    }
    _lastThreadId = widget.controller.activeThread?.id;
    final chatCap = _lastSyncedChatCap =
        widget.controller.activeChatSpendLimitMicros;
    _chatLimitCtrl.text = chatCap != null
        ? formatMicrosUsd(chatCap, includeSymbol: false)
        : '';
  }

  void _applyChatLimit() {
    final text = _chatLimitCtrl.text.trim();
    if (text.isEmpty) {
      if (_chatLimitInvalid) setState(() => _chatLimitInvalid = false);
      unawaited(widget.controller.setActiveChatSpendLimitMicros(null));
      return;
    }
    final parsed = FolioController.parseUsdToMicros(text);
    if (parsed == null || parsed <= 0) {
      setState(() => _chatLimitInvalid = true);
      return;
    }
    setState(() => _chatLimitInvalid = false);
    _chatLimitCtrl.text = formatMicrosUsd(parsed, includeSymbol: false);
    unawaited(widget.controller.setActiveChatSpendLimitMicros(parsed));
  }

  void _applyCustomAmount() {
    final parsed = FolioController.parseUsdToMicros(_customAmountCtrl.text);
    if (parsed == null || parsed <= 0) {
      return setState(() => _customAmountInvalid = true);
    }
    setState(() => _customAmountInvalid = false);
    _customAmountCtrl.text = formatMicrosUsd(parsed, includeSymbol: false);
    unawaited(
      widget.controller.updateSettings(
        widget.controller.settings.copyWith(walletDailyCeilingMicros: parsed),
      ),
    );
  }

  Widget _buildLimitInput(
    BuildContext context,
    BistreLocalizationController l10n, {
    required String semanticsLabel,
    required TextEditingController controller,
    required FocusNode focusNode,
    required bool compact,
    required bool primaryApply,
    required bool invalid,
    required VoidCallback clearError,
    required VoidCallback onApply,
    Widget? extraAction,
  }) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Wrap(
        spacing: 8,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          SizedBox(
            width: math.min(
              math.max(120.0, MediaQuery.sizeOf(context).width - 64.0),
              textScaledWidth(context, 156),
            ),
            child: QuillInput(
              controller: controller,
              focusNode: focusNode,
              placeholder: l10n.t(L10nKey.placeholderAmountUsd),
              semanticsLabel: semanticsLabel,
              hasError: invalid,
              maxLines: 1,
              compact: compact,
              submitOnEnter: false,
              onChanged: (_) => clearError(),
              onSubmitted: onApply,
            ),
          ),
          EngravedButton(
            label: l10n.t(L10nKey.settingsBudgetApplyAmount),
            primary: primaryApply,
            compact: true,
            onPressed: onApply,
          ),
          ?extraAction,
        ],
      ),
      if (invalid)
        SettingsInlineError(
          message: l10n.t(L10nKey.settingsBudgetInvalidAmount),
        ),
    ],
  );

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    return ListenableBuilder(
      listenable: ctrl,
      builder: (context, _) => _buildBody(context, ctrl),
    );
  }

  Widget _buildBody(BuildContext context, FolioController ctrl) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final s = ctrl.settings;
    final isUnlimited = s.isWalletUnlimited;
    final capMicros = s.walletDailyCeilingMicros;
    if (capMicros != null &&
        !_customAmountFocus.hasFocus &&
        !_customAmountInvalid) {
      final synced = formatMicrosUsd(capMicros, includeSymbol: false);
      if (_customAmountCtrl.text != synced) _customAmountCtrl.text = synced;
    }
    final activeTid = ctrl.activeThread?.id;
    final chatCap = ctrl.activeChatSpendLimitMicros;
    final chatChanged =
        activeTid != _lastThreadId || chatCap != _lastSyncedChatCap;
    if (chatChanged) {
      _lastThreadId = activeTid;
      _lastSyncedChatCap = chatCap;
      _chatLimitInvalid = false;
    }
    if (chatChanged || (!_chatLimitFocus.hasFocus && !_chatLimitInvalid)) {
      final syncedChat = chatCap != null
          ? formatMicrosUsd(chatCap, includeSymbol: false)
          : '';
      if (_chatLimitCtrl.text != syncedChat &&
          !isImeComposing(_chatLimitCtrl.value)) {
        _chatLimitCtrl.text = syncedChat;
      }
    }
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

    final body = ScrollEdgeFade(
      fadeColor: theme.bgCanvas,
      child: SingleChildScrollView(
        controller: _scrollCtrl,
        padding: settingsPagePadding(context, top: 22, bottom: 40),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            FolioSurface(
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
                            : (ratio >= 0.9
                                  ? WaxSealStatus.error
                                  : WaxSealStatus.ok),
                      ),
                    ],
                  ),
                  if (!isUnlimited) ...[
                    const SizedBox(height: 12),
                    FolioProgressBar(
                      progress: ratio,
                      height: 6,
                      color: ratio >= 0.9 ? theme.statusErr : theme.accentBrass,
                      reduceMotionOverride: ctrl.reduceMotionOverride,
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: BistreSpacing.s24),
            SpendBreakdownSection(controller: ctrl),
            const SizedBox(height: BistreSpacing.s24),
            BistreSettingsSection(
              title: l10n.t(L10nKey.settingsTrustCeilingHeading),
              children: [
                SettingsToggleRow(
                  anchorKey: 'trust.unlimited',
                  label: l10n.t(L10nKey.settingsBudgetUnlimitedToggle),
                  value: isUnlimited,
                  reduceMotionOverride: ctrl.reduceMotionOverride,
                  onChanged: (unlimited) {
                    setState(() => _customAmountInvalid = false);
                    if (unlimited) {
                      unawaited(
                        ctrl.updateSettings(
                          s.copyWith(setWalletUnlimited: true),
                        ),
                      );
                    } else {
                      final parsed =
                          FolioController.parseUsdToMicros(
                            _customAmountCtrl.text,
                          ) ??
                          10000000;
                      final safeCap = parsed > 0 ? parsed : 10000000;
                      _customAmountCtrl.text = formatMicrosUsd(
                        safeCap,
                        includeSymbol: false,
                      );
                      unawaited(
                        ctrl.updateSettings(
                          s.copyWith(walletDailyCeilingMicros: safeCap),
                        ),
                      );
                    }
                  },
                ),
                if (!isUnlimited)
                  BistreSettingRow(
                    anchorKey: 'trust.custom_amount',
                    label: l10n.t(L10nKey.settingsBudgetCustomAmount),
                    bottom: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _buildLimitInput(
                          context,
                          l10n,
                          semanticsLabel: l10n.t(
                            L10nKey.settingsBudgetCustomAmount,
                          ),
                          controller: _customAmountCtrl,
                          focusNode: _customAmountFocus,
                          compact: false,
                          primaryApply: true,
                          invalid: _customAmountInvalid,
                          clearError: () {
                            if (_customAmountInvalid) {
                              setState(() => _customAmountInvalid = false);
                            }
                          },
                          onApply: _applyCustomAmount,
                        ),
                        const SizedBox(height: 10),
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: [
                            for (final preset in _quickCaps)
                              InkChip(
                                label: rtl
                                    ? l10n.isolateLtr(preset.$2)
                                    : preset.$2,
                                selected: capMicros == preset.$1,
                                onSelected: () {
                                  setState(() => _customAmountInvalid = false);
                                  _customAmountCtrl.text = preset.$2
                                      .replaceFirst(r'$', '');
                                  unawaited(
                                    ctrl.updateSettings(
                                      s.copyWith(
                                        walletDailyCeilingMicros: preset.$1,
                                      ),
                                    ),
                                  );
                                },
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                if (ctrl.activeThread != null)
                  BistreSettingRow(
                    label: l10n.t(L10nKey.settingsBudgetChatLimit),
                    description: l10n.t(L10nKey.settingsBudgetChatLimitHint),
                    bottom: _buildLimitInput(
                      context,
                      l10n,
                      semanticsLabel: l10n.t(L10nKey.settingsBudgetChatLimit),
                      controller: _chatLimitCtrl,
                      focusNode: _chatLimitFocus,
                      compact: true,
                      primaryApply: false,
                      invalid: _chatLimitInvalid,
                      clearError: () {
                        if (_chatLimitInvalid) {
                          setState(() => _chatLimitInvalid = false);
                        }
                      },
                      onApply: _applyChatLimit,
                      extraAction: ctrl.activeChatSpendLimitMicros != null
                          ? EngravedButton(
                              label: l10n.t(L10nKey.settingsProfileAvatarClear),
                              compact: true,
                              onPressed: () {
                                setState(() => _chatLimitInvalid = false);
                                _chatLimitCtrl.clear();
                                unawaited(
                                  ctrl.setActiveChatSpendLimitMicros(null),
                                );
                              },
                            )
                          : null,
                    ),
                  ),
              ],
            ),
            const SizedBox(height: BistreSpacing.s24),
            BistreSettingsSection(
              anchorKey: 'trust.prices',
              title: l10n.t(L10nKey.settingsPricesHeading),
              children: [
                SettingsToggleRow(
                  anchorKey: 'trust.prices_auto_refresh',
                  label: l10n.t(L10nKey.settingsPricesAutoRefresh),
                  description: l10n.t(L10nKey.settingsPricesAutoRefreshHint),
                  value: s.pricingAutoRefresh,
                  reduceMotionOverride: ctrl.reduceMotionOverride,
                  onChanged: (on) => unawaited(
                    ctrl.updateSettings(s.copyWith(pricingAutoRefresh: on)),
                  ),
                  bottom: Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: EngravedButton(
                      label: l10n.t(L10nKey.settingsPricesRefreshNow),
                      compact: true,
                      onPressed: () => unawaited(ctrl.refreshPrices()),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: BistreSpacing.s24),
            BistreSettingsSection(
              title: l10n.t(L10nKey.settingsTrustPrivacyHeading),
              children: [
                for (final (anchorKey, labelKey, hintKey, val, patch)
                    in <
                      (
                        String,
                        L10nKey,
                        L10nKey,
                        bool,
                        EngineSettings Function(bool),
                      )
                    >[
                      (
                        'trust.stateless',
                        L10nKey.settingsTrustStateless,
                        L10nKey.settingsTrustStatelessHint,
                        s.providerStatelessDefault,
                        (v) => s.copyWith(providerStatelessDefault: v),
                      ),
                      (
                        'trust.mask_titles',
                        L10nKey.settingsTrustMaskTitles,
                        L10nKey.settingsTrustMaskTitlesHint,
                        s.maskWindowTitleAndNotifications,
                        (v) => s.copyWith(maskWindowTitleAndNotifications: v),
                      ),
                    ])
                  SettingsToggleRow(
                    anchorKey: anchorKey,
                    label: l10n.t(labelKey),
                    description: l10n.t(hintKey),
                    value: val,
                    reduceMotionOverride: ctrl.reduceMotionOverride,
                    onChanged: (v) =>
                        unawaited(ctrl.updateSettings(patch(v), quiet: true)),
                  ),
              ],
            ),
            const SizedBox(height: BistreSpacing.s24),
            BistreSettingsSection(
              title: l10n.t(L10nKey.settingsTrustPresetHeading),
              children: [
                SettingsDropdownRow<String>(
                  anchorKey: 'trust.preset',
                  dropdownKey: const ValueKey<String>(
                    'safety_tool_access_dropdown',
                  ),
                  label: l10n.t(L10nKey.settingsTrustPresetRowLabel),
                  description: l10n.t(trustPresetDescriptionKey(s.trustPreset)),
                  selected: normalizeTrustPreset(s.trustPreset),
                  onSelected: (v) => unawaited(
                    ctrl.updateSettings(s.copyWith(trustPreset: v)),
                  ),
                  options: trustPresetOptions(l10n),
                ),
              ],
            ),
          ],
        ),
      ),
    );
    return SettingsScrollAnchorHost(controller: _scrollCtrl, child: body);
  }
}
