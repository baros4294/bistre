import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../design/layout/formatters.dart';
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
  bool _invalid = false;
  bool _busy = false;

  static const List<(String, int)> _presetDeltas = <(String, int)>[
    ('wallet_bump_preset_1', 1000000),
    ('wallet_bump_preset_5', 5000000),
  ];

  @override
  void dispose() {
    _amountCtrl.dispose();
    _amountFocus.dispose();
    super.dispose();
  }

  int _currentBaselineMicros() {
    final ctrl = widget.controller;
    if (widget.isChatCap) {
      return ctrl.activeChatSpendLimitMicros ?? 0;
    }
    return math.max(
      ctrl.settings.walletDailyCeilingMicros ?? 0,
      ctrl.walletDailySpendMicros,
    );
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
    ctrl.clearDiagnostic();
    if (widget.isChatCap) {
      await ctrl.setActiveChatSpendLimitMicros(newCapMicros);
    } else {
      await ctrl.updateSettings(
        ctrl.settings.copyWith(walletDailyCeilingMicros: newCapMicros),
      );
    }
    if (!ctrl.disposed && ctrl.lastDiagnosticKey == null) {
      final lastUser = ctrl.visibleBranchNodes.reversed
          .where((n) => n.role == 'user')
          .firstOrNull;
      if (lastUser != null) {
        await ctrl.regenerateFromUserNode(lastUser);
      }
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
    final inputWidth = math.min(
      math.max(96.0, MediaQuery.sizeOf(context).width - 120.0),
      108.0,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Wrap(
          spacing: 6,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            for (final (keyName, delta) in _presetDeltas)
              EngravedButton(
                key: ValueKey<String>(keyName),
                label: l10n.t(L10nKey.chatFixBumpPlusAmount, <String, Object?>{
                  'amount': formatMicrosUsd(delta, isolateLtr: rtl),
                }),
                compact: true,
                onPressed: _busy
                    ? null
                    : () => unawaited(_applyMicros(baseline + delta)),
              ),
            SizedBox(
              width: inputWidth,
              child: QuillInput(
                key: const ValueKey<String>('wallet_bump_custom_input'),
                controller: _amountCtrl,
                focusNode: _amountFocus,
                placeholder: l10n.t(L10nKey.placeholderAmountUsd),
                semanticsLabel: l10n.t(L10nKey.settingsBudgetCustomAmount),
                maxLines: 1,
                compact: true,
                submitOnEnter: false,
                onChanged: (_) {
                  if (_invalid) setState(() => _invalid = false);
                },
                onSubmitted: _submitCustom,
              ),
            ),
            EngravedButton(
              key: const ValueKey<String>('wallet_bump_apply'),
              label: l10n.t(L10nKey.chatFixRaiseAndRetry),
              primary: true,
              compact: true,
              onPressed: _busy ? null : _submitCustom,
            ),
            EngravedButton(
              key: const ValueKey<String>('wallet_bump_open_settings'),
              label: l10n.t(L10nKey.chatFixSpendingLimit),
              compact: true,
              onPressed: () =>
                  widget.controller.openSettings(SettingsTab.trust),
            ),
          ],
        ),
        if (_invalid)
          Padding(
            padding: const EdgeInsetsDirectional.only(top: 4),
            child: InkText(
              l10n.t(L10nKey.settingsBudgetInvalidAmount),
              role: InkTextRole.captionMeta,
              color: theme.statusErr,
            ),
          ),
      ],
    );
  }
}
