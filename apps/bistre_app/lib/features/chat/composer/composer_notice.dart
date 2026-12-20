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

enum _NoticeFix {
  reconnect(L10nKey.chatFixReconnect),
  providers(L10nKey.settingsTabProviders),
  retryUser(L10nKey.chatActionRegenerate),
  retryOrReconcile(L10nKey.chatActionRegenerate),
  shorten(L10nKey.chatFixShorten),
  hooks(L10nKey.chatFixReviewHooks),
  reviewRun(L10nKey.chatFixReviewRun),
  continueReply(L10nKey.chatActionContinue),
  allowUnpriced(L10nKey.chatFixAllowUnpricedOnce),
  trust(L10nKey.chatFixSpendingLimit);

  const _NoticeFix(this.label);
  final L10nKey label;
}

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
    final providerReason = ctrl.lastDiagnosticReason;
    final fix = _fixFor(diag, interrupted != null, ctrl, l10n);
    final displayText = isHealNotice
        ? _healMessageFor(ctrl.lastDiagnosticDetail, l10n)
        : _resolveDiagText(diag, l10n);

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

  /// Fixable notices jump straight to the fix via a declarative action table.
  static Widget? _fixFor(
    String diag,
    bool interrupted,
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
    final spec = _diagnosticFixes[diag];
    if (spec == null) return null;
    if (spec == _NoticeFix.retryUser &&
        !ctrl.visibleBranchNodes.any((n) => n.role == 'user')) {
      return null;
    }
    return button(spec.label, () => _runFix(spec, ctrl, l10n));
  }

  static void _runFix(
    _NoticeFix fix,
    FolioController ctrl,
    BistreLocalizationController l10n,
  ) {
    switch (fix) {
      case _NoticeFix.reconnect:
        unawaited(ctrl.reconnectEventStream());
      case _NoticeFix.providers:
        ctrl.openSettings(SettingsTab.providers);
      case _NoticeFix.retryUser || _NoticeFix.retryOrReconcile:
        final lastUser = ctrl.lastVisibleByRole('user');
        ctrl.clearDiagnostic();
        unawaited(
          lastUser != null
              ? ctrl.regenerateFromUserNode(lastUser)
              : ctrl.reconcileAfterReconnect(),
        );
      case _NoticeFix.shorten:
        ctrl.clearDiagnostic();
        unawaited(ctrl.compactActiveThread());
      case _NoticeFix.hooks:
        ctrl.openSettings(SettingsTab.agent);
      case _NoticeFix.reviewRun:
        ctrl.openStudioPane();
      case _NoticeFix.continueReply:
        ctrl.clearDiagnostic();
        final last = ctrl.lastVisibleByRole('assistant');
        unawaited(
          last != null
              ? ctrl.continueTurn(last)
              : ctrl.submitPassage(l10n.t(L10nKey.chatFixContinueMessage)),
        );
      case _NoticeFix.allowUnpriced:
        unawaited(ctrl.allowUnpricedOnceAndRetry());
      case _NoticeFix.trust:
        ctrl.openSettings(SettingsTab.trust);
    }
  }

  static const Map<String, _NoticeFix> _diagnosticFixes = <String, _NoticeFix>{
    'diag.daemon.disconnected': _NoticeFix.reconnect,
    'diag.daemon.unavailable': _NoticeFix.reconnect,
    'diag.provider.not_configured': _NoticeFix.providers,
    'diag.provider.pinned_unavailable': _NoticeFix.providers,
    'diag.provider.model_required': _NoticeFix.providers,
    'diag.provider.auth_failed': _NoticeFix.providers,
    'diag.provider.quota_exhausted': _NoticeFix.providers,
    'diag.provider.reply_refused': _NoticeFix.providers,
    'diag.provider.body_invalid': _NoticeFix.providers,
    'diag.provider.headers_invalid': _NoticeFix.providers,
    'diag.provider.rate_limited': _NoticeFix.retryUser,
    'diag.provider.request_failed': _NoticeFix.retryUser,
    'diag.network.captive_portal': _NoticeFix.retryOrReconcile,
    'diag.storage.io_error': _NoticeFix.retryOrReconcile,
    'diag.provider.context_overflow': _NoticeFix.shorten,
    'diag.hooks.approval_required': _NoticeFix.hooks,
    'diag.run.indeterminate_halt': _NoticeFix.reviewRun,
    'diag.provider.reply_truncated': _NoticeFix.continueReply,
    'diag.provider.stream_interrupted': _NoticeFix.continueReply,
    'diag.wallet.price_unknown': _NoticeFix.allowUnpriced,
    'diag.wallet.ceiling_exceeded': _NoticeFix.trust,
    'diag.wallet.check_unavailable': _NoticeFix.trust,
  };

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
