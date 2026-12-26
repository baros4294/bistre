import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/pasted_file_staging.dart';
import 'agent_run_controller.dart';
import 'assistant_catalog_controller.dart';
import 'attachment_controller.dart';
import 'composer_draft_controller.dart';
import 'engine_event_controller.dart';
import 'folio_branch_paging_extension.dart';
import 'folio_controller_base.dart';
import 'folio_controller_models.dart';
import 'folio_delegation_extension.dart';
import 'host_handoff_controller.dart';
import 'library_controller.dart';
import 'mcp_controller.dart';
import 'memory_cron_controller.dart';
import 'message_mutation_controller.dart';
import 'model_catalog_controller.dart';
import 'ota_storage_controller.dart';
import 'provider_catalog_controller.dart';
import 'session_lifecycle_controller.dart';
import 'session_ops_controller.dart';
import 'settings_controller.dart';
import 'stores/render_projection_sync.dart';
import 'thread_activation_controller.dart';
import 'thread_branch_controller.dart';
import 'thread_controller.dart';
import 'thread_search_controller.dart';
import 'thread_store.dart';
import 'thread_transfer_controller.dart';
import 'thread_workspace_controller.dart';
import 'tool_approval_controller.dart';
import 'voice_controller.dart';

export '../chrome/shell_search_coordinator.dart' show InlineFindMatch;
export '../chrome/shortcut_combo.dart' show ShortcutActionSpec;
export 'agent_run_controller.dart';
export 'assistant_catalog_controller.dart';
export 'assistant_tool_config.dart';
export 'attachment_controller.dart';
export 'catalog_store.dart';
export 'composer_draft_controller.dart';
export 'engine_event_controller.dart';
export 'folio_branch_paging_extension.dart';
export 'folio_controller_models.dart';
export 'folio_delegation_extension.dart';
export 'host_handoff_controller.dart';
export 'kv_persistence_helper.dart' show handleKeyboardImageInsertion;
export 'library_controller.dart';
export 'mcp_controller.dart';
export 'media_voice_store.dart';
export 'memory_cron_controller.dart';
export 'message_mutation_controller.dart';
export 'model_catalog_controller.dart';
export 'ota_storage_controller.dart';
export 'provider_catalog_controller.dart';
export 'session_lifecycle_controller.dart';
export 'session_ops_controller.dart';
export 'session_store.dart';
export 'settings_controller.dart';
export 'shell_state_adapter.dart';
export 'store_routing.dart' show ShellStoreBindings, StoreMask;
export 'thread_activation_controller.dart';
export 'thread_branch_controller.dart';
export 'thread_controller.dart';
export 'thread_search_controller.dart';
export 'thread_store.dart';
export 'thread_transfer_controller.dart';
export 'thread_workspace_controller.dart';
export 'tool_approval_controller.dart';
export 'ui_display_prefs.dart';
export 'ui_prefs_store.dart';
export 'voice_controller.dart';

/// Pure `ChangeNotifier` state coordinator for Bistre's native desktop & mobile UI.
///
/// Domain operations are decomposed into focused single-responsibility controllers;
/// branch navigation/paging and delegation facades live in
/// `folio_branch_paging_extension.dart` and `folio_delegation_extension.dart`.
class FolioController extends FolioControllerBase
    with
        FolioBranchPagingMixin,
        FolioDelegationMixin,
        SettingsControllerFacade {
  FolioController({
    required super.gateway,
    required super.defaultThreadTitle,
    super.onLocaleSynced,
    super.translateKey,
    super.isDevEnvironment,
    super.clock,
    super.pendingCrashReport,
  });

  late final ThreadController threadController = ThreadController(this);
  late final ComposerDraftController composerDraftController =
      ComposerDraftController(this);
  late final MessageMutationController messageMutationController =
      MessageMutationController(this);
  late final ThreadBranchController threadBranchController =
      ThreadBranchController(this);
  late final ThreadWorkspaceController threadWorkspaceController =
      ThreadWorkspaceController(this);
  late final ThreadSearchController threadSearchController =
      ThreadSearchController(this);
  late final ThreadTransferController threadTransferController =
      ThreadTransferController(this);
  late final ProviderCatalogController providerCatalogController =
      ProviderCatalogController(this);
  late final ModelCatalogController modelCatalogController =
      ModelCatalogController(this);
  late final AssistantCatalogController assistantCatalogController =
      AssistantCatalogController(this);
  late final LibraryController libraryController = LibraryController(this);
  late final McpController mcpController = McpController(this);
  late final MemoryCronController memoryCronController = MemoryCronController(
    this,
  );
  late final OtaStorageController otaStorageController = OtaStorageController(
    this,
  );
  late final SettingsController settingsController = SettingsController(this);
  late final SessionLifecycleController lifecycleController =
      SessionLifecycleController(this);
  late final HostHandoffController hostHandoffController =
      HostHandoffController(this);
  late final EngineEventController engineEventController =
      EngineEventController(this);
  late final ThreadActivationController threadActivationController =
      ThreadActivationController(this);
  late final AgentRunController agentRunController = AgentRunController(this);
  late final ToolApprovalController toolApprovalController =
      ToolApprovalController(this);
  late final SessionOpsController sessionOpsController = SessionOpsController(
    this,
  );
  late final AttachmentController attachmentController = AttachmentController(
    this,
  );
  late final VoiceController voiceController = VoiceController(this);

  static const Duration searchDebounce = ThreadStore.searchDebounce;

  /// Parses user USD text (e.g. `"12.50"` or `"$0.75"`) into exact integer micro-USD (`<= 1e15`),
  /// rejecting negative, overflow, and ambiguous comma-decimal inputs.
  static int? parseUsdToMicros(String raw) {
    var s = raw.trim();
    if (s.startsWith(r'$')) s = s.substring(1).trim();
    if (s.contains(',')) {
      if (!RegExp(r'^\d{1,3}(?:,\d{3})+(?:\.\d*)?$').hasMatch(s)) return null;
      s = s.replaceAll(',', '');
    }
    if (!RegExp(r'^(?:\d+(?:\.\d{0,6})?|\.\d{1,6})$').hasMatch(s)) return null;
    final parts = s.split('.');
    final whole = parts[0].isEmpty ? 0 : int.tryParse(parts[0]);
    final frac = parts.length < 2 ? 0 : int.tryParse(parts[1].padRight(6, '0'));
    if (whole == null || frac == null || whole > 1000000000) return null;
    return whole == 1000000000 && frac > 0 ? null : whole * 1000000 + frac;
  }

  // --- Identity-keyed Sidebar List Memos (zero string-join allocation) ---

  (List<EngineThread>, List<String>, List<EngineThread>)? _filteredThreadsMemo;
  (List<EngineThread>, List<String>, List<EngineThread>)? _pinnedThreadsMemo;
  (int, List<String>, List<EngineNode>)? _filteredPinnedNodesMemo;

  static List<T> _selectById<T>(
    List<T> items,
    List<String> ids,
    String Function(T) idOf,
  ) {
    if (ids.isEmpty) return const [];
    final byId = <String, T>{for (final item in items) idOf(item): item};
    return <T>[
      for (final id in ids)
        if (byId[id] case final item?) item,
    ];
  }

  static bool _sameStringList(List<String> a, List<String> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  List<EngineThread> get filteredThreads {
    ensureShellStateSynced();
    final ids = shellState.current.sidebar.filteredThreadIds;
    final source = threadStore.threads;
    if (ids.length == source.length) return source;
    if (_filteredThreadsMemo case (final s, final k, final list)
        when identical(s, source) && _sameStringList(k, ids)) {
      return list;
    }
    final list = _selectById(source, ids, (t) => t.id);
    _filteredThreadsMemo = (source, ids, list);
    return list;
  }

  List<EngineThread> get pinnedThreads {
    ensureShellStateSynced();
    final ids = shellState.current.sidebar.pinnedThreadIds;
    final source = threadStore.threads;
    if (_pinnedThreadsMemo case (final s, final k, final list)
        when identical(s, source) && _sameStringList(k, ids)) {
      return list;
    }
    final list = _selectById(source, ids, (t) => t.id);
    _pinnedThreadsMemo = (source, ids, list);
    return list;
  }

  List<EngineNode> get filteredPinnedNodes {
    ensureShellStateSynced();
    final ids = shellState.current.sidebar.filteredPinnedNodeIds;
    final pinned = threadStore.pinnedNodes;
    final srcSig = Object.hash(pinned.length, threadStore.pinnedNodeIds.length);
    if (_filteredPinnedNodesMemo case (final s, final k, final list)
        when s == srcSig && _sameStringList(k, ids)) {
      return list;
    }
    final list = _selectById(pinned, ids, (n) => n.id);
    _filteredPinnedNodesMemo = (srcSig, ids, list);
    return list;
  }

  // --- FolioControllerBase Contract Overrides ---

  @override
  bool isThreadStreaming(String threadId) =>
      session.isThreadActiveOrPending(threadId, now());

  @override
  void onBranchProjectionSynced() {
    unawaited(threadBranchController.refreshTodos());
  }

  @override
  String get workspaceRootPath => threadStore.workspaceRootPath;

  @override
  Future<void> reloadActiveNodes(String threadId) async {
    final proj = await gateway.getThreadRenderProjection(
      EngineRenderProjectionRequest(
        threadId: threadId,
        selectedChildren: Map<String, int>.of(threadStore.selectedChildIndex),
        showThinkingCards: prefs.uiPrefs.showThinkingCards,
        showToolCards: prefs.uiPrefs.showToolCards,
        isStreaming: isThreadStreaming(threadId),
        limit: threadStore.activeWindowLimit,
      ),
    );
    final spend = proj.hasEarlier
        ? await gateway.getThreadSpendMicros(threadId)
        : null;
    if (threadStore.activeThread?.id != threadId) return;
    seedThreadRenderProjection(this, threadId, proj);
    threadStore.partialThreadSpendMicros = spend;
  }

  @override
  void cleanupThreadState(String threadId) {
    super.cleanupThreadState(threadId);
    reconcileStagedAttachments();
  }

  @override
  void dispose() {
    unawaited(PastedFileStaging.wipeOwner(this, dataDir: session.bootDataDir));
    super.dispose();
  }

  @override
  EngineProvider? get activeProvider {
    ensureShellStateSynced();
    final pid = shellState.current.activeProviderId;
    if (pid == null) return null;
    return catalog.providers.where((p) => p.id == pid).firstOrNull;
  }

  @override
  String? get lastDiagnosticDetail =>
      session.diagnosticFor(threadStore.activeThread?.id)?.detail;

  @override
  List<ComposerAttachment> get attachments =>
      media.attachmentsFor(threadStore.activeThread?.id);

  @override
  void reconcileStagedAttachments() =>
      attachmentController.reconcileStagedAttachments();

  @override
  bool isStillOn(String threadId, int generation) =>
      threadActivationController.isStillOn(threadId, generation);

  @override
  void showToast(
    L10nKey key, {
    Map<String, Object?>? args,
    ToastTone tone = ToastTone.info,
    Duration? duration,
    L10nKey? actionKey,
    VoidCallback? onAction,
  }) => settingsController.showToast(
    key,
    args: args,
    tone: tone,
    duration: duration,
    actionKey: actionKey,
    onAction: onAction,
  );

  @override
  Future<void> openWebLink(String url) => settingsController.openWebLink(url);

  @override
  Future<void> copyText(String text) => settingsController.copyText(text);

  @override
  Future<bool> applySettingMutation(
    EngineSettingMutation mutation, {
    bool quiet = false,
    bool notifyUi = true,
  }) => settingsController.applySettingMutation(
    mutation,
    quiet: quiet,
    notifyUi: notifyUi,
  );

  @override
  Future<void> flushPendingDraft() =>
      composerDraftController.flushPendingDraft();

  @override
  void recordUiLog(String level, String category, String message) =>
      sessionOpsController.recordUiLog(level, category, message);

  @override
  Future<void> saveCachedModels(
    String providerId,
    List<EngineProviderModel> models,
  ) => modelCatalogController.saveCachedModels(providerId, models);
}
