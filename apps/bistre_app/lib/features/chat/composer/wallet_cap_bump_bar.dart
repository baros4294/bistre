import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/layout/formatters.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';

/// Inline spending-cap recovery controls inside [ComposerNotice] when
/// `diag.wallet.ceiling_exceeded` blocks a chat turn (daily or active chat cap).
class WalletCapBumpBar extends StatefulWidget {
  const WalletCapBumpBar({
    super.key,
    required this.controller,
    required this.isChatCap,
  });

  final FolioController controller;
  final bool isChatCap;

  @override
  State<WalletCapBumpBar> createState() => _WalletCapBumpBarState();
}

class _WalletCapBumpBarState extends State<WalletCapBumpBar> {
  final TextEditingController _amountCtrl = TextEditingController();
  final FocusNode _amountFocus = FocusNode();
  bool _invalid = false, _busy = false, _customOpen = false;

  static const List<(String, int, bool)> _presetDeltas = <(String, int, bool)>[
    ('wallet_bump_preset_1', 1000000, true),
    ('wallet_bump_preset_5', 5000000, false),
  ];

  @override
  void dispose() {
    _amountCtrl.dispose();
    _amountFocus.dispose();
    super.dispose();
  }

  int _currentBaselineMicros() {
    final ctrl = widget.controller;
    if (widget.isChatCap) return ctrl.activeChatSpendLimitMicros ?? 0;
    return math.max(
      ctrl.settings.walletDailyCeilingMicros ?? 0,
      ctrl.walletDailySpendMicros,
    );
  }

  void _toggleCustom() {
    setState(() {
      _customOpen = !_customOpen;
      if (!_customOpen) _invalid = false;
    });
    if (_customOpen) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => mounted && _customOpen ? _amountFocus.requestFocus() : null,
      );
    }
  }

  Future<void> _applyMicros(int newCapMicros) async {
    if (_busy || newCapMicros <= 0) {
      if (newCapMicros <= 0) setState(() => _invalid = true);
      return;
    }
    final ctrl = widget.controller;
    final tid = ctrl.activeThread?.id;
    if (widget.isChatCap && tid == null) return;
    setState(() {
      _invalid = false;
      _busy = true;
    });
    ctrl.diagnosticsController.clearDiagnostic();
    if (widget.isChatCap) {
      await ctrl.threadBranchController.setActiveChatSpendLimitMicros(
        newCapMicros,
      );
    } else {
      await ctrl.applySettingMutation(
        EngineSettingMutation.intValue(
          'wallet_daily_ceiling_micros',
          newCapMicros,
        ),
      );
    }
    if (!ctrl.disposed && ctrl.session.lastDiagnosticKey == null) {
      final lastUser = ctrl.lastVisibleByRole('user');
      if (lastUser != null)
        await ctrl.messageMutationController.regenerateFromUserNode(lastUser);
    }
    if (!mounted) return;
    setState(() => _busy = false);
  }

  void _submitCustom() {
    final parsed = FolioController.parseUsdToMicros(_amountCtrl.text);
    if (parsed == null || parsed <= 0) {
      setState(() => _invalid = true);
      return;
    }
    unawaited(_applyMicros(parsed));
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final rtl = l10n.textDirection == TextDirection.rtl;
    final baseline = _currentBaselineMicros();
    return bistreColumn([
      bistreWrap(
        [
          for (final (keyName, delta, isPrimary) in _presetDeltas)
            EngravedButton(
              key: ValueKey(keyName),
              label: () {
                final raw = l10n.t(L10nKey.chatFixBumpPlusAmount, {
                  'amount': formatMicrosUsd(delta),
                });
                return rtl ? l10n.isolateLtr(raw) : raw;
              }(),
              primary: isPrimary && !_customOpen,
              quiet: !(isPrimary && !_customOpen),
              compact: true,
              onPressed: _busy
                  ? null
                  : () => unawaited(_applyMicros(baseline + delta)),
            ),
          EngravedButton(
            key: const ValueKey('wallet_bump_custom_toggle'),
            label: l10n.t(L10nKey.chatFixCustomAmount),
            quiet: true,
            compact: true,
            expanded: _customOpen,
            onPressed: _busy ? null : _toggleCustom,
          ),
          EngravedButton(
            key: const ValueKey('wallet_bump_open_settings'),
            label: l10n.t(L10nKey.chatFixSpendingLimit),
            quiet: true,
            compact: true,
            onPressed: () => widget.controller.settingsController.openSettings(
              SettingsTab.trust,
            ),
          ),
        ],
        spacing: 8,
        runSpacing: 6,
        center: true,
      ),
      DisclosureReveal(
        open: _customOpen,
        reduceMotionOverride: widget.controller.reduceMotionOverride,
        child: BistreSpacing.only(t: 8).pad(
          bistreWrap(
            [
              SizedBox(
                width: (MediaQuery.sizeOf(context).width - 140.0).clamp(
                  96.0,
                  120.0,
                ),
                child: QuillInput(
                  key: const ValueKey('wallet_bump_custom_input'),
                  controller: _amountCtrl,
                  focusNode: _amountFocus,
                  placeholder: l10n.t(L10nKey.placeholderAmountUsd),
                  semanticsLabel: l10n.t(L10nKey.settingsBudgetCustomAmount),
                  maxLines: 1,
                  compact: true,
                  technical: true,
                  onChanged: (_) =>
                      _invalid ? setState(() => _invalid = false) : null,
                  onSubmitted: _submitCustom,
                ),
              ),
              EngravedButton(
                key: const ValueKey('wallet_bump_apply'),
                label: l10n.t(L10nKey.chatFixRaiseAndRetry),
                primary: true,
                compact: true,
                onPressed: _busy ? null : _submitCustom,
              ),
            ],
            spacing: 6,
            center: true,
          ),
        ),
      ),
      BistreLiveStatus.text(
        _invalid ? l10n.t(L10nKey.settingsBudgetInvalidAmount) : '',
        color: theme.statusErr,
        padding: const EdgeInsetsDirectional.only(top: 4),
      ),
    ], start: true);
  }
}
