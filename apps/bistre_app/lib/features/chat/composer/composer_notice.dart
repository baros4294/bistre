import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/layout/label_control_layout.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'wallet_cap_bump_bar.dart';

/// The compact inline notice above the composer: a status dot, one plain sentence, the one
/// fix it needs, and dismiss; announced to screen readers. It shows the last error, or else a
/// reply a restart cut off, which stays on its chat until it is tried again or closed. The fix
/// sits beside the sentence and drops below it when both do not fit (phone, large text).
class ComposerNotice extends StatelessWidget {
  const ComposerNotice({super.key, required this.controller});

  final FolioController controller;

  /// Whether there is anything to show.
  static bool shows(FolioController ctrl) =>
      ctrl.lastDiagnosticKey != null || ctrl.interruptedRun != null;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = controller;
    final interrupted = ctrl.lastDiagnosticKey == null
        ? ctrl.interruptedRun
        : null;
    final diag = ctrl.lastDiagnosticKey ?? interrupted?.errorKey;
    if (diag == null) return const SizedBox.shrink();
    final needsContinue =
        diag == 'diag.provider.reply_truncated' ||
        diag == 'diag.provider.stream_interrupted';
    final isHealNotice = diag == 'diag.provider.request_healed';
    final isChatCapBlock =
        diag == 'diag.wallet.ceiling_exceeded' &&
        ctrl.lastDiagnosticDetail == 'thread_spend_limit';
    final providerReason = ctrl.lastDiagnosticReason;
    final fix = _fixFor(diag, interrupted != null, isChatCapBlock, ctrl, l10n);
    final displayText = isHealNotice
        ? _healMessageFor(ctrl.lastDiagnosticDetail, l10n)
        : (isChatCapBlock
              ? l10n.t(L10nKey.chatNoticeChatLimitExceeded)
              : _resolveDiagText(diag, l10n));

    return FolioFadeSlide(
      beginOffset: const Offset(0, 0.12),
      reduceMotionOverride: ctrl.reduceMotionOverride,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: theme.bgElevated,
          borderRadius: BistreRadius.surface,
          border: Border.all(color: theme.borderHairline),
          boxShadow: theme.cardShadow,
        ),
        child: Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(
            BistreSpacing.s12,
            8,
            8,
            8,
          ),
          child: Row(
            children: [
              SizedBox.square(
                dimension: 6,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    // A cut-off reply or surgical request heal is a notice, not a failure.
                    color: needsContinue || isHealNotice || interrupted != null
                        ? theme.statusWarn
                        : theme.statusErr,
                    shape: BoxShape.circle,
                  ),
                ),
              ),
              const SizedBox(width: BistreSpacing.s8),
              Expanded(
                child: LabelControlLayout(
                  gap: BistreSpacing.s8,
                  label: Semantics(
                    liveRegion: true,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        InkText(displayText, role: InkTextRole.bodyCompact),
                        // The provider's own reason, localized when structured and isolated per UAX #9.
                        if (providerReason != null)
                          InkText(
                            _formatReason(providerReason, l10n),
                            role: InkTextRole.captionMeta,
                            color: theme.inkSecondary,
                          ),
                      ],
                    ),
                  ),
                  control: fix ?? const SizedBox.shrink(),
                ),
              ),
              const SizedBox(width: 4),
              BistreIconButton(
                icon: BistreUiIcon.close,
                size: 13,
                dimension: 26,
                semanticsLabel: l10n.t(L10nKey.shellDismiss),
                onPressed: interrupted != null
                    ? ctrl.dismissInterruptedRun
                    : ctrl.clearDiagnostic,
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Fixable notices jump straight to the fix.
  static Widget? _fixFor(
    String diag,
    bool interrupted,
    bool isChatCapBlock,
    FolioController ctrl,
    BistreLocalizationController l10n,
  ) {
    EngravedButton button(L10nKey label, VoidCallback onPressed) =>
        EngravedButton(
          label: l10n.t(label),
          compact: true,
          onPressed: onPressed,
        );
    if (interrupted) {
      return button(
        L10nKey.chatActionRegenerate,
        () => unawaited(ctrl.retryInterruptedRun()),
      );
    }
    return switch (diag) {
      'diag.provider.not_configured' ||
      'diag.provider.pinned_unavailable' ||
      'diag.provider.model_required' ||
      'diag.provider.auth_failed' ||
      'diag.provider.quota_exhausted' ||
      'diag.provider.reply_refused' => button(
        L10nKey.settingsTabProviders,
        () => ctrl.openSettings(SettingsTab.providers),
      ),
      'diag.provider.rate_limited' || 'diag.provider.request_failed' => () {
        final lastUser = ctrl.visibleBranchNodes.reversed
            .where((n) => n.role == 'user')
            .firstOrNull;
        if (lastUser == null) return null;
        return button(L10nKey.chatActionRegenerate, () {
          ctrl.clearDiagnostic();
          unawaited(ctrl.regenerateFromUserNode(lastUser));
        });
      }(),
      'diag.provider.context_overflow' => button(L10nKey.chatFixShorten, () {
        ctrl.clearDiagnostic();
        unawaited(ctrl.compactActiveThread());
      }),
      'diag.hooks.approval_required' => button(
        L10nKey.chatFixReviewHooks,
        () => ctrl.openSettings(SettingsTab.agent),
      ),
      'diag.provider.reply_truncated' || 'diag.provider.stream_interrupted' =>
        button(L10nKey.chatActionContinue, () {
          ctrl.clearDiagnostic();
          final lastAssistant = ctrl.visibleBranchNodes.reversed
              .where((n) => n.role == 'assistant')
              .firstOrNull;
          if (lastAssistant != null) {
            unawaited(ctrl.continueTurn(lastAssistant));
          } else {
            unawaited(
              ctrl.submitPassage(l10n.t(L10nKey.chatFixContinueMessage)),
            );
          }
        }),
      'diag.wallet.price_unknown' => button(
        L10nKey.chatFixAllowUnpricedOnce,
        () => unawaited(ctrl.allowUnpricedOnceAndRetry()),
      ),
      'diag.wallet.ceiling_exceeded' => WalletCapBumpBar(
        controller: ctrl,
        isChatCap: isChatCapBlock,
      ),
      _ => null,
    };
  }

  static final RegExp _kStructuredCodeRe = RegExp(
    r'^(?:diag\.[a-z0-9_.]+|[a-zA-Z0-9]+(?:[_.:/-][a-zA-Z0-9]+)+)$',
  );

  static String _resolveDiagText(
    String code,
    BistreLocalizationController l10n,
  ) => l10n.hasKey(code)
      ? l10n.tRawKey(code)
      : l10n.t(L10nKey.chatDiagUnknownCode, {'detail': l10n.isolateLtr(code)});

  static String _formatReason(String raw, BistreLocalizationController l10n) {
    final reason = raw.trim();
    if (l10n.hasKey(reason) || _kStructuredCodeRe.hasMatch(reason)) {
      return _resolveDiagText(reason, l10n);
    }
    return l10n.t(L10nKey.chatDiagProviderReason, {
      'reason': l10n.isolate(reason),
    });
  }

  static String _healMessageFor(
    String? detailCode,
    BistreLocalizationController l10n,
  ) {
    final code = (detailCode ?? '').split(';').first.trim();
    final key = switch (code) {
      'heal_drop_reasoning' => L10nKey.noticeHealDropReasoning,
      'heal_drop_tools' => L10nKey.noticeHealDropTools,
      'heal_strip_sampling_params' => L10nKey.noticeHealStripSampling,
      'heal_strip_temperature' => L10nKey.noticeHealStripTemperature,
      'heal_strip_service_tier' => L10nKey.noticeHealStripServiceTier,
      'heal_strip_openrouter_zdr' => L10nKey.noticeHealStripOpenrouterZdr,
      'heal_strip_adaptive_thinking' => L10nKey.noticeHealStripAdaptiveThinking,
      'heal_thinking_level_to_budget' =>
        L10nKey.noticeHealThinkingBudgetFallback,
      'heal_fallback_input_files' => L10nKey.noticeHealInputFileFallback,
      'heal_drop_server_chain' => L10nKey.noticeHealDropServerChain,
      'heal_strip_system_role' => L10nKey.noticeHealStripSystemRole,
      _ => null,
    };
    return key != null
        ? l10n.t(key)
        : l10n.tRawKey('diag.provider.request_healed');
  }
}
