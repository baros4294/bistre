import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_status_mark.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/chrome/model_picker_popover.dart';
import '../../shell/controller/folio_controller.dart';
import '../../shell/controller/kv_persistence_helper.dart'
    show copyRedactedDiagnostic;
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

  final FolioOverlayController _modelPickerCtrl = FolioOverlayController();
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
    final lastUser = ctrl.lastVisibleByRole('user');
    if (lastUser != null) await ctrl.regenerateFromUserNode(lastUser);
  }

  Future<void> _copyFailureDiagnostic(FolioController ctrl) async {
    final key = ctrl.lastDiagnosticKey;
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
      reason: ctrl.lastDiagnosticReason,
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
      trailing: BistreIcon(
        BistreUiIcon.chevronDown,
        size: 11,
        color: theme.inkMuted,
      ),
      onPressed: _modelPickerCtrl.toggle,
    ),
  );

  List<Widget> _buildActions(
    String diag,
    bool interrupted,
    bool isChatCapBlock,
    FolioController ctrl,
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) => <Widget>[
    ?_fixFor(diag, interrupted, isChatCapBlock, ctrl, l10n),
    if (interrupted || _kSwitchModelDiags.contains(diag))
      _buildSwitchModelButton(ctrl, theme, l10n, interrupted: interrupted),
  ];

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
              : l10n.resolveDiagnosticText(diag));

    return DiagnosticBannerSurface(
      dotColor: needsContinue || isHealNotice || interrupted != null
          ? theme.statusWarn
          : theme.statusErr,
      message: displayText,
      reason: providerReason != null
          ? l10n.formatDiagnosticReason(providerReason)
          : null,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      onDismiss: interrupted != null
          ? ctrl.dismissInterruptedRun
          : ctrl.clearDiagnostic,
      onCopyDetails: ctrl.lastDiagnosticKey != null && !isHealNotice
          ? () => unawaited(_copyFailureDiagnostic(ctrl))
          : null,
      actions: _buildActions(
        diag,
        interrupted != null,
        isChatCapBlock,
        ctrl,
        theme,
        l10n,
      ),
    );
  }

  static const _p = SettingsTab.providers;
  static const _a = SettingsTab.agent;
  static const _u = SettingsTab.updates;
  static const _providersTab = (L10nKey.settingsTabProviders, _p, null);
  static const _kSettingsLinks = <String, (L10nKey, SettingsTab, String?)>{
    'diag.crypto.vault_unavailable': (
      L10nKey.settingsTabProviders,
      _p,
      'providers.enabled',
    ),
    'diag.network.destination_blocked': (
      L10nKey.settingsTabProviders,
      _p,
      'providers.base_url',
    ),
    'diag.hooks.approval_required': (L10nKey.chatFixReviewHooks, _a, null),
    'diag.mcp.request_failed': (L10nKey.chatFixMcpServers, _a, 'agent.mcp'),
    'diag.tool.path_denied': (
      L10nKey.chatFixWorkspaceFolders,
      _a,
      'agent.workspace_dir',
    ),
    'diag.tool.tier_blocked': (
      L10nKey.chatFixToolPermissions,
      _a,
      'agent.permissions',
    ),
    'diag.tool.approval_required': (
      L10nKey.chatFixToolPermissions,
      _a,
      'agent.permissions',
    ),
    'diag.storage.disk_full': (L10nKey.chatFixStorage, _u, 'updates.db_size'),
    'diag.storage.search_index_corrupt': (
      L10nKey.chatFixStorage,
      _u,
      'updates.db_size',
    ),
    'diag.sync.conflict': (L10nKey.chatFixSyncSettings, _u, 'updates.sync'),
    'diag.sync.failed': (L10nKey.chatFixSyncSettings, _u, 'updates.sync'),
    'diag.wallet.check_unavailable': (
      L10nKey.chatFixSpendingLimit,
      SettingsTab.trust,
      null,
    ),
  };

  static (L10nKey, SettingsTab, String?)? _settingsLinkFor(String diag) =>
      _kSettingsLinks[diag] ??
      switch (diag) {
        'diag.provider.not_configured' ||
        'diag.provider.pinned_unavailable' ||
        'diag.provider.model_required' ||
        'diag.provider.auth_failed' ||
        'diag.provider.quota_exhausted' ||
        'diag.provider.reply_refused' ||
        'diag.provider.body_invalid' ||
        'diag.provider.headers_invalid' => _providersTab,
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
