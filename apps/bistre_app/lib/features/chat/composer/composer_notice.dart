import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/layout/label_control_layout.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/crash_recorder.dart';
import '../../shell/chrome/model_picker_popover.dart';
import '../../shell/controller/folio_controller.dart';
import 'wallet_cap_bump_bar.dart';

/// The compact inline notice above the composer: a status dot, one plain sentence, a compact
/// action group (primary fix, inline model switch, and redacted diagnostic copy), and dismiss;
/// announced to screen readers. It shows the last error, or else a reply a restart cut off,
/// which stays on its chat until it is tried again or closed. Actions sit beside the sentence
/// and drop below it when both do not fit (phone, large text).
class ComposerNotice extends StatefulWidget {
  const ComposerNotice({super.key, required this.controller});

  final FolioController controller;

  /// Whether there is anything to show.
  static bool shows(FolioController ctrl) =>
      ctrl.lastDiagnosticKey != null || ctrl.interruptedRun != null;

  @override
  State<ComposerNotice> createState() => _ComposerNoticeState();
}

class _ComposerNoticeState extends State<ComposerNotice> {
  static const Set<String> _kSwitchModelDiags = <String>{
    'diag.provider.rate_limited',
    'diag.provider.request_failed',
    'diag.provider.quota_exhausted',
    'diag.provider.auth_failed',
    'diag.provider.reply_refused',
    'diag.provider.context_overflow',
    'diag.provider.pinned_unavailable',
    'diag.provider.model_required',
  };

  final OverlayPortalController _modelPickerCtrl = OverlayPortalController();
  final LayerLink _modelPickerLink = LayerLink();
  final GlobalKey _modelPickerKey = GlobalKey();

  Future<void> _switchModelAndRetry(
    FolioController ctrl,
    String providerId,
    String modelId, {
    required bool retryInterrupted,
  }) async {
    final tid = ctrl.activeThread?.id;
    if (tid == null || ctrl.isThreadStreaming(tid)) return;
    final updated = await ctrl.setActiveProviderAndModel(
      providerId,
      modelId,
      forOpenChat: true,
    );
    if (!updated || !mounted || ctrl.activeThread?.id != tid) return;
    if (retryInterrupted && ctrl.interruptedRun != null) {
      await ctrl.retryInterruptedRun();
      return;
    }
    final lastUser = ctrl.visibleBranchNodes.reversed
        .where((n) => n.role == 'user')
        .firstOrNull;
    if (lastUser != null) await ctrl.regenerateFromUserNode(lastUser);
  }

  Future<void> _copyFailureDiagnostic(FolioController ctrl) async {
    final key = ctrl.lastDiagnosticKey;
    if (key == null || key == 'diag.provider.request_healed') return;
    final model = ctrl.activeModelId.trim();
    final lines = <String>[
      'diagnostic=$key',
      'provider_dialect=${ctrl.activeProvider?.dialect ?? 'none'}',
      'model=${model.isEmpty ? 'none' : model}',
      if (ctrl.lastDiagnosticDetail?.trim() case final d? when d.isNotEmpty)
        'detail=$d',
      if (ctrl.lastDiagnosticReason?.trim() case final r? when r.isNotEmpty)
        'reason=$r',
    ];
    await ctrl.copyText(CrashRecorder.redactSecrets(lines.join('\n')));
  }

  Widget _buildSwitchModelButton(
    FolioController ctrl,
    BistreThemeData theme,
    BistreLocalizationController l10n, {
    required bool interrupted,
  }) => FolioOverlay(
    controller: _modelPickerCtrl,
    overlayBuilder: (_) => ModelPickerPopover(
      controller: ctrl,
      link: _modelPickerLink,
      anchorKey: _modelPickerKey,
      onDismiss: _modelPickerCtrl.hide,
      onModelSelected: (providerId, modelId) => unawaited(
        _switchModelAndRetry(
          ctrl,
          providerId,
          modelId,
          retryInterrupted: interrupted,
        ),
      ),
    ),
    child: CompositedTransformTarget(
      key: _modelPickerKey,
      link: _modelPickerLink,
      child: EngravedButton(
        label: l10n.t(L10nKey.chatFixSwitchModel),
        semanticsLabel: l10n.t(L10nKey.chatFixSwitchModelA11y),
        compact: true,
        trailing: BistreIcon(
          BistreUiIcon.chevronDown,
          size: 11,
          color: theme.inkMuted,
        ),
        onPressed: _modelPickerCtrl.toggle,
      ),
    ),
  );

  Widget _buildActions(
    String diag,
    bool interrupted,
    bool isHealNotice,
    bool isChatCapBlock,
    FolioController ctrl,
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final fix = _fixFor(diag, interrupted, isChatCapBlock, ctrl, l10n);
    final actions = <Widget>[
      ?fix,
      if (interrupted || _kSwitchModelDiags.contains(diag))
        _buildSwitchModelButton(ctrl, theme, l10n, interrupted: interrupted),
      if (ctrl.lastDiagnosticKey != null && !isHealNotice)
        EngravedButton(
          label: l10n.t(L10nKey.chatFixCopyDetails),
          semanticsLabel: l10n.t(L10nKey.chatFixCopyDetailsA11y),
          compact: true,
          leading: BistreIcon(
            BistreUiIcon.copy,
            size: 13,
            color: theme.inkSecondary,
          ),
          onPressed: () => unawaited(_copyFailureDiagnostic(ctrl)),
        ),
    ];
    if (actions.isEmpty) return const SizedBox.shrink();
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: actions,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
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
                  control: _buildActions(
                    diag,
                    interrupted != null,
                    isHealNotice,
                    isChatCapBlock,
                    ctrl,
                    theme,
                    l10n,
                  ),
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

  static (L10nKey, SettingsTab, String?)? _settingsLinkFor(String diag) =>
      switch (diag) {
        'diag.provider.not_configured' ||
        'diag.provider.pinned_unavailable' ||
        'diag.provider.model_required' ||
        'diag.provider.auth_failed' ||
        'diag.provider.quota_exhausted' ||
        'diag.provider.reply_refused' ||
        'diag.provider.body_invalid' ||
        'diag.provider.headers_invalid' => (
          L10nKey.settingsTabProviders,
          SettingsTab.providers,
          null,
        ),
        'diag.crypto.vault_unavailable' => (
          L10nKey.settingsTabProviders,
          SettingsTab.providers,
          'providers.enabled',
        ),
        'diag.network.destination_blocked' => (
          L10nKey.settingsTabProviders,
          SettingsTab.providers,
          'providers.base_url',
        ),
        'diag.hooks.approval_required' => (
          L10nKey.chatFixReviewHooks,
          SettingsTab.agent,
          null,
        ),
        'diag.mcp.request_failed' => (
          L10nKey.chatFixMcpServers,
          SettingsTab.agent,
          'agent.mcp',
        ),
        'diag.tool.path_denied' => (
          L10nKey.chatFixWorkspaceFolders,
          SettingsTab.agent,
          'agent.workspace_dir',
        ),
        'diag.tool.tier_blocked' || 'diag.tool.approval_required' => (
          L10nKey.chatFixToolPermissions,
          SettingsTab.agent,
          'agent.permissions',
        ),
        'diag.storage.disk_full' || 'diag.storage.search_index_corrupt' => (
          L10nKey.chatFixStorage,
          SettingsTab.updates,
          'updates.db_size',
        ),
        'diag.sync.conflict' || 'diag.sync.failed' => (
          L10nKey.chatFixSyncSettings,
          SettingsTab.updates,
          'updates.sync',
        ),
        'diag.wallet.check_unavailable' => (
          L10nKey.chatFixSpendingLimit,
          SettingsTab.trust,
          null,
        ),
        _ => null,
      };

  /// Fixable notices jump straight to the fix via a declarative action table.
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
    if (diag == 'diag.wallet.ceiling_exceeded') {
      return WalletCapBumpBar(controller: ctrl, isChatCap: isChatCapBlock);
    }
    if (_settingsLinkFor(diag) case (final label, final tab, final anchor)) {
      return button(
        label,
        () => anchor != null
            ? ctrl.openSettingsAt(tab, anchorKey: anchor)
            : ctrl.openSettings(tab),
      );
    }
    return switch (diag) {
      'diag.daemon.disconnected' || 'diag.daemon.unavailable' => button(
        L10nKey.chatFixReconnect,
        () => unawaited(ctrl.reconnectEventStream()),
      ),
      'diag.provider.rate_limited' ||
      'diag.provider.request_failed' ||
      'diag.network.captive_portal' ||
      'diag.storage.io_error' => () {
        final lastUser = ctrl.lastVisibleByRole('user');
        final allowReconcile =
            diag == 'diag.network.captive_portal' ||
            diag == 'diag.storage.io_error';
        if (lastUser == null && !allowReconcile) return null;
        return button(L10nKey.chatActionRegenerate, () {
          ctrl.clearDiagnostic();
          unawaited(
            lastUser != null
                ? ctrl.regenerateFromUserNode(lastUser)
                : ctrl.reconcileAfterReconnect(),
          );
        });
      }(),
      'diag.provider.context_overflow' => button(L10nKey.chatFixShorten, () {
        ctrl.clearDiagnostic();
        unawaited(ctrl.compactActiveThread());
      }),
      'diag.run.indeterminate_halt' => button(
        L10nKey.chatFixReviewRun,
        ctrl.openStudioPane,
      ),
      'diag.run.step_limit_reached' ||
      'diag.provider.reply_truncated' ||
      'diag.provider.stream_interrupted' => button(
        L10nKey.chatActionContinue,
        () {
          ctrl.clearDiagnostic();
          final last = ctrl.lastVisibleByRole('assistant');
          unawaited(
            last != null
                ? ctrl.continueTurn(last)
                : ctrl.submitPassage(l10n.t(L10nKey.chatFixContinueMessage)),
          );
        },
      ),
      'diag.wallet.price_unknown' => button(
        L10nKey.chatFixAllowUnpricedOnce,
        () => unawaited(ctrl.allowUnpricedOnceAndRetry()),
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
      'heal_drop_reasoning' ||
      'heal_drop_reasoning_once' => L10nKey.noticeHealDropReasoning,
      'heal_strip_builtin_tools' => L10nKey.noticeHealDropTools,
      'heal_strip_sampling_params' => L10nKey.noticeHealStripSampling,
      'heal_strip_service_tier' => L10nKey.noticeHealStripServiceTier,
      'heal_strip_adaptive_thinking' => L10nKey.noticeHealStripAdaptiveThinking,
      'heal_fallback_input_file' => L10nKey.noticeHealInputFileFallback,
      'heal_drop_server_chain' => L10nKey.noticeHealDropServerChain,
      'heal_strip_thought_signatures' =>
        L10nKey.noticeHealStripThoughtSignatures,
      'heal_strip_reply_prefill' => L10nKey.noticeHealStripReplyPrefill,
      'heal_strip_prompt_cache_control' =>
        L10nKey.noticeHealStripPromptCacheControl,
      'heal_strip_include' => L10nKey.noticeHealStripInclude,
      _ => null,
    };
    return key != null
        ? l10n.t(key)
        : l10n.tRawKey('diag.provider.request_healed');
  }
}
