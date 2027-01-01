import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../app/shell_notifiers.dart' show ToastTone;
import '../../../design/controls/bistre_status_mark.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/host_bridge.dart';
import '../../shell/controller/folio_controller.dart';
import '../../shell/controller/kv_persistence_helper.dart'
    show copyRedactedDiagnostic;
import '../model_picker/model_picker_popover.dart';
import 'wallet_cap_bump_bar.dart';

/// The compact inline notice above the composer: a status dot, one plain sentence, a compact
/// action group (primary fix, inline model switch, and redacted diagnostic copy), and dismiss;
/// announced to screen readers. It shows the last error, or else a reply a restart cut off,
/// which stays on its chat until it is tried again or closed. Actions sit beside the sentence
/// and drop below it when both do not fit (phone, large text).
class ComposerNotice extends StatefulWidget {
  const ComposerNotice({
    super.key,
    required this.controller,
    this.onOpenMainWindow,
    this.animate = true,
  });

  final FolioController controller;

  /// Optional host handoff invoked when a Settings or Studio fix link is tapped
  /// inside a detached window (such as Quick Ask) instead of mutating hidden shell state.
  final VoidCallback? onOpenMainWindow;

  /// Whether [ComposerNotice] wraps itself in [FolioFadeSlide]. Set false when a parent
  /// [FolioBannerMotion] already drives entrance/exit.
  final bool animate;

  /// Whether there is anything to show.
  static bool shows(FolioController ctrl) =>
      ctrl.session.lastDiagnosticKey != null ||
      ctrl.agentRunController.interruptedRun != null;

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

  final FolioOverlayController _modelPickerCtrl = FolioOverlayController();
  final LayerLink _modelPickerLink = LayerLink();
  final GlobalKey _modelPickerKey = GlobalKey();

  @override
  void dispose() {
    _modelPickerCtrl.dispose();
    super.dispose();
  }

  Future<void> _switchModelAndRetry(
    FolioController ctrl,
    String providerId,
    String modelId, {
    required bool retryInterrupted,
  }) async {
    final tid = ctrl.activeThread?.id;
    if (tid == null || ctrl.isThreadStreaming(tid)) return;
    final updated = await ctrl.providerCatalogController
        .setActiveProviderAndModel(providerId, modelId, forOpenChat: true);
    if (!updated || !mounted || ctrl.activeThread?.id != tid) return;
    if (retryInterrupted && ctrl.agentRunController.interruptedRun != null) {
      await ctrl.agentRunController.retryInterruptedRun();
      return;
    }
    final lastUser = ctrl.lastVisibleByRole('user');
    if (lastUser != null)
      await ctrl.messageMutationController.regenerateFromUserNode(lastUser);
  }

  Future<void> _shortenContextOverflow(FolioController ctrl) async {
    final recovered = await ctrl.threadBranchController.compactActiveThread();
    if (!mounted) return;
    if (recovered) {
      ctrl.diagnosticsController.clearDiagnostic();
    } else {
      ctrl.showToast(
        L10nKey.diagProviderContextOverflow,
        tone: ToastTone.error,
      );
    }
  }

  Future<void> _copyFailureDiagnostic(FolioController ctrl) async {
    final key = ctrl.session.lastDiagnosticKey;
    if (key == null || key == 'diag.provider.request_healed') return;
    final model = ctrl.activeModelId.trim();
    await copyRedactedDiagnostic(
      ctrl,
      key,
      extra: <String>[
        'provider_dialect=${ctrl.activeProvider?.dialect ?? 'none'}',
        'model=${model.isEmpty ? 'none' : model}',
      ],
      detail: ctrl.lastDiagnosticDetail,
      reason: ctrl.session.lastDiagnosticReason,
    );
  }

  Widget _buildSwitchModelButton(
    FolioController ctrl,
    BistreThemeData theme,
    BistreLocalizationController l10n, {
    required bool interrupted,
  }) => anchoredPopoverTrigger(
    targetKey: _modelPickerKey,
    controller: _modelPickerCtrl,
    link: _modelPickerLink,
    reduceMotionOverride: ctrl.reduceMotionOverride,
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
    builder: (_, open) => EngravedButton(
      label: l10n.t(L10nKey.chatFixSwitchModel),
      semanticsLabel: l10n.t(L10nKey.chatFixSwitchModelA11y),
      expanded: open,
      compact: true,
      quiet: true,
      trailing: BistreUiIcon.chevronDown.glyph(11, theme.inkMuted),
      onPressed: _modelPickerCtrl.toggle,
    ),
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final interrupted = ctrl.session.lastDiagnosticKey == null
        ? ctrl.agentRunController.interruptedRun
        : null;
    final diag = ctrl.session.lastDiagnosticKey ?? interrupted?.errorKey;
    if (diag == null) return const SizedBox.shrink();
    final needsContinue = const {
      'diag.provider.reply_truncated',
      'diag.provider.stream_interrupted',
    }.contains(diag);
    final isHealNotice = diag == 'diag.provider.request_healed';
    final isMentionWarning = diag == 'diag.context.mention_failed';
    final isSpendingLimit = diag == 'diag.wallet.ceiling_exceeded';
    final isChatCapBlock =
        isSpendingLimit && ctrl.lastDiagnosticDetail == 'thread_spend_limit';
    final displayText = isHealNotice
        ? _healMessageFor(ctrl.lastDiagnosticDetail, l10n)
        : isChatCapBlock
        ? l10n.t(L10nKey.chatNoticeChatLimitExceeded)
        : l10n.resolveDiagnosticText(diag);
    final hasInterrupted = interrupted != null;
    final reasonText = ctrl.session.lastDiagnosticReason == null
        ? null
        : isMentionWarning
        ? l10n.isolate(ctrl.session.lastDiagnosticReason!)
        : l10n.formatDiagnosticReason(ctrl.session.lastDiagnosticReason!);
    final isReconnect = const {
      'diag.daemon.disconnected',
      'diag.daemon.unavailable',
      'diag.network.captive_portal',
    }.contains(diag);
    final isSoftRecovery =
        needsContinue ||
        isHealNotice ||
        isMentionWarning ||
        hasInterrupted ||
        isReconnect;
    final bannerIcon = isSpendingLimit
        ? BistreUiIcon.shield
        : (needsContinue || hasInterrupted || isReconnect)
        ? BistreUiIcon.refresh
        : BistreUiIcon.info;
    final canCopyDiag = !isHealNotice && !isMentionWarning && !isSpendingLimit;
    final diagCode = canCopyDiag
        ? extractHttpStatusLabel(
            ctrl.lastDiagnosticDetail,
            ctrl.session.lastDiagnosticReason,
          )
        : null;
    return buildDiagnosticBannerSurface(
      theme,
      l10n,
      dotColor: isSoftRecovery ? theme.statusWarn : theme.statusErr,
      icon: bannerIcon,
      stackActions: isSpendingLimit,
      animate: widget.animate,
      fade: true,
      message: displayText,
      diagnosticCode: diagCode,
      reason: reasonText,
      occurredAt: isHealNotice ? null : ctrl.session.lastDiagnosticAt,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      copyKey: const Key('composer_notice.copy_details'),
      useCopyIconButton: true,
      onDismiss: hasInterrupted
          ? ctrl.agentRunController.dismissInterruptedRun
          : ctrl.diagnosticsController.clearDiagnostic,
      onCopyDetails: ctrl.session.lastDiagnosticKey != null && canCopyDiag
          ? () => unawaited(_copyFailureDiagnostic(ctrl))
          : null,
      actions: <Widget>[
        ?_fixFor(diag, hasInterrupted, isChatCapBlock, ctrl, l10n),
        if (hasInterrupted || _kSwitchModelDiags.contains(diag))
          _buildSwitchModelButton(
            ctrl,
            theme,
            l10n,
            interrupted: hasInterrupted,
          ),
      ],
    );
  }

  static const _p = SettingsTab.providers,
      _a = SettingsTab.agent,
      _u = SettingsTab.data,
      _t = SettingsTab.trust;
  static const _prov = L10nKey.settingsTabProviders,
      _providersTab = (_prov, _p, null),
      _perms = (L10nKey.chatFixToolPermissions, _a, 'agent.permissions'),
      _storage = (L10nKey.chatFixStorage, _u, 'updates.db_size'),
      _kWs = L10nKey.chatFixWorkspaceFolders;
  static const _kSettingsLinks = <String, (L10nKey, SettingsTab, String?)>{
    'diag.crypto.vault_unavailable': (_prov, _p, 'providers.enabled'),
    'diag.network.destination_blocked': (_prov, _p, 'providers.base_url'),
    'diag.hooks.approval_required': (L10nKey.chatFixReviewHooks, _a, null),
    'diag.mcp.request_failed': (L10nKey.chatFixMcpServers, _a, 'agent.mcp'),
    'diag.tool.path_denied': (_kWs, _a, 'agent.workspace_dir'),
    'diag.tool.tier_blocked': _perms,
    'diag.tool.approval_required': _perms,
    'diag.storage.disk_full': _storage,
    'diag.storage.search_index_corrupt': _storage,
    'diag.wallet.check_unavailable': (L10nKey.chatFixSpendingLimit, _t, null),
    'diag.provider.not_configured': _providersTab,
    'diag.provider.pinned_unavailable': _providersTab,
    'diag.provider.model_required': _providersTab,
    'diag.provider.auth_failed': _providersTab,
    'diag.provider.quota_exhausted': _providersTab,
    'diag.provider.reply_refused': _providersTab,
    'diag.provider.body_invalid': _providersTab,
    'diag.provider.headers_invalid': _providersTab,
  };

  /// Fixable notices jump straight to the fix via a declarative action table.
  Widget? _fixFor(
    String diag,
    bool interrupted,
    bool isChatCapBlock,
    FolioController ctrl,
    BistreLocalizationController l10n,
  ) {
    EngravedButton button(L10nKey k, VoidCallback fn, {bool primary = true}) =>
        EngravedButton(
          label: l10n.t(k),
          primary: primary,
          compact: true,
          onPressed: fn,
        );
    if (interrupted) {
      return button(
        L10nKey.chatActionRegenerate,
        () => unawaited(ctrl.agentRunController.retryInterruptedRun()),
      );
    }
    if (diag == 'diag.wallet.ceiling_exceeded') {
      return WalletCapBumpBar(controller: ctrl, isChatCap: isChatCapBlock);
    }
    if (_kSettingsLinks[diag] case (final label, final tab, final anchor)) {
      return button(
        label,
        widget.onOpenMainWindow ??
            () => anchor != null
                ? ctrl.settingsController.openSettingsAt(tab, anchorKey: anchor)
                : ctrl.settingsController.openSettings(tab),
      );
    }
    return switch (diag) {
      'diag.daemon.disconnected' || 'diag.daemon.unavailable' => button(
        L10nKey.chatFixReconnect,
        () => unawaited(ctrl.engineEventController.reconnectEventStream()),
      ),
      'diag.provider.rate_limited' ||
      'diag.provider.request_failed' ||
      'diag.network.captive_portal' ||
      'diag.storage.io_error' => _buildRetryFix(diag, ctrl, button),
      'diag.provider.context_overflow' => button(
        L10nKey.chatFixShorten,
        () => unawaited(_shortenContextOverflow(ctrl)),
      ),
      'diag.run.indeterminate_halt'
          when widget.onOpenMainWindow != null ||
              BistreHostBridge.desktop != null =>
        button(
          L10nKey.chatFixReviewRun,
          widget.onOpenMainWindow ?? ctrl.settingsController.openStudioPane,
        ),
      'diag.run.step_limit_reached' ||
      'diag.provider.reply_truncated' ||
      'diag.provider.stream_interrupted' => button(
        L10nKey.chatActionContinue,
        () {
          ctrl.diagnosticsController.clearDiagnostic();
          final last = ctrl.lastVisibleByRole('assistant');
          unawaited(
            last != null
                ? ctrl.messageMutationController.continueTurn(last)
                : ctrl.composerDraftController.submitPassage(
                    l10n.t(L10nKey.chatFixContinueMessage),
                  ),
          );
        },
      ),
      'diag.wallet.price_unknown' => button(
        L10nKey.chatFixAllowUnpricedOnce,
        () => unawaited(
          ctrl.messageMutationController.allowUnpricedOnceAndRetry(),
        ),
      ),
      _ => null,
    };
  }

  Widget? _buildRetryFix(
    String diag,
    FolioController ctrl,
    EngravedButton Function(L10nKey, VoidCallback) button,
  ) {
    final lastUser = ctrl.lastVisibleByRole('user');
    final allowReconcile =
        diag == 'diag.network.captive_portal' ||
        diag == 'diag.storage.io_error';
    if (lastUser == null && !allowReconcile) return null;
    return button(L10nKey.chatActionRegenerate, () {
      ctrl.diagnosticsController.clearDiagnostic();
      unawaited(
        lastUser != null
            ? ctrl.messageMutationController.regenerateFromUserNode(lastUser)
            : ctrl.engineEventController.reconcileAfterReconnect(),
      );
    });
  }

  static const _kHealKeys = <String, L10nKey>{
    'heal_drop_reasoning': L10nKey.noticeHealDropReasoning,
    'heal_drop_reasoning_once': L10nKey.noticeHealDropReasoning,
    'heal_strip_builtin_tools': L10nKey.noticeHealDropTools,
    'heal_strip_sampling_params': L10nKey.noticeHealStripSampling,
    'heal_strip_service_tier': L10nKey.noticeHealStripServiceTier,
    'heal_strip_adaptive_thinking': L10nKey.noticeHealStripAdaptiveThinking,
    'heal_fallback_input_file': L10nKey.noticeHealInputFileFallback,
    'heal_drop_server_chain': L10nKey.noticeHealDropServerChain,
    'heal_strip_thought_signatures': L10nKey.noticeHealStripThoughtSignatures,
    'heal_strip_reply_prefill': L10nKey.noticeHealStripReplyPrefill,
    'heal_strip_prompt_cache_control':
        L10nKey.noticeHealStripPromptCacheControl,
    'heal_strip_include': L10nKey.noticeHealStripInclude,
  };

  static String _healMessageFor(
    String? detail,
    BistreLocalizationController l,
  ) => switch (_kHealKeys[(detail ?? '').split(';').first.trim()]) {
    final key? => l.t(key),
    null => l.tRawKey('diag.provider.request_healed'),
  };
}
