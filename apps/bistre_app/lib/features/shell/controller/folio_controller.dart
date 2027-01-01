import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/font_manager.dart';
import '../../../platform/pasted_file_staging.dart';
import '../../chat/composer/media_options_control.dart';
import 'agent_run_controller.dart';
import 'assistant_catalog_controller.dart';
import 'attachment_controller.dart';
import 'branch_compare_controller.dart';
import 'composer_draft_controller.dart';
import 'engine_event_controller.dart';
import 'folio_controller_base.dart';
import 'folio_controller_models.dart';
import 'folio_diagnostics_controller.dart';
import 'history_window_controller.dart';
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
import 'thread_activation_controller.dart';
import 'thread_branch_controller.dart';
import 'thread_controller.dart';
import 'thread_search_controller.dart';
import 'thread_store.dart';
import 'thread_transfer_controller.dart';
import 'thread_workspace_controller.dart';
import 'tool_approval_controller.dart';
import 'voice_controller.dart';

export '../chrome/shortcut_combo.dart' show ShortcutActionSpec;
export 'agent_run_controller.dart';
export 'assistant_catalog_controller.dart';
export 'attachment_controller.dart';
export 'branch_compare_controller.dart';
export 'catalog_store.dart';
export 'composer_draft_controller.dart';
export 'engine_event_controller.dart';
export 'folio_controller_models.dart';
export 'folio_diagnostics_controller.dart';
export 'history_window_controller.dart';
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

/// Pure `ChangeNotifier` state coordinator for Bistre's native desktop and mobile UI.
class FolioController extends FolioControllerBase {
  FolioController({
    required super.gateway,
    required super.defaultThreadTitle,
    super.onLocaleSynced,
    super.onClockFormatSynced,
    super.translateKey,
    super.isDevEnvironment,
    super.clock,
    super.pendingCrashReport,
  });

  static const Duration searchDebounce = ThreadStore.searchDebounce;
  static final _kGroupedUsdRe = RegExp(r'^\d{1,3}(?:,\d{3})+(?:\.\d*)?$');
  static final _kDecimalUsdRe = RegExp(r'^(?:\d+(?:\.\d{0,6})?|\.\d{1,6})$');

  final Map<String, Object> _lazyControllers = <String, Object>{};

  T _lazy<T extends Object>(String name, T Function(FolioController) create) =>
      (_lazyControllers[name] ??= create(this)) as T;

  ThreadController get threadController =>
      _lazy('threadController', ThreadController.new);
  ComposerDraftController get composerDraftController =>
      _lazy('composerDraftController', ComposerDraftController.new);
  MessageMutationController get messageMutationController =>
      _lazy('messageMutationController', MessageMutationController.new);
  ThreadBranchController get threadBranchController =>
      _lazy('threadBranchController', ThreadBranchController.new);
  BranchCompareController get branchCompareController =>
      _lazy('branchCompareController', BranchCompareController.new);
  HistoryWindowController get historyWindowController =>
      _lazy('historyWindowController', HistoryWindowController.new);
  FolioDiagnosticsController get diagnosticsController =>
      _lazy('diagnosticsController', FolioDiagnosticsController.new);
  ThreadWorkspaceController get threadWorkspaceController =>
      _lazy('threadWorkspaceController', ThreadWorkspaceController.new);
  ThreadSearchController get threadSearchController =>
      _lazy('threadSearchController', ThreadSearchController.new);
  ThreadTransferController get threadTransferController =>
      _lazy('threadTransferController', ThreadTransferController.new);
  ProviderCatalogController get providerCatalogController =>
      _lazy('providerCatalogController', ProviderCatalogController.new);
  ModelCatalogController get modelCatalogController =>
      _lazy('modelCatalogController', ModelCatalogController.new);
  AssistantCatalogController get assistantCatalogController =>
      _lazy('assistantCatalogController', AssistantCatalogController.new);
  LibraryController get libraryController =>
      _lazy('libraryController', LibraryController.new);
  McpController get mcpController => _lazy('mcpController', McpController.new);
  MemoryCronController get memoryCronController =>
      _lazy('memoryCronController', MemoryCronController.new);
  OtaStorageController get otaStorageController =>
      _lazy('otaStorageController', OtaStorageController.new);
  SettingsController get settingsController =>
      _lazy('settingsController', SettingsController.new);
  SessionLifecycleController get lifecycleController =>
      _lazy('lifecycleController', SessionLifecycleController.new);
  HostHandoffController get hostHandoffController =>
      _lazy('hostHandoffController', HostHandoffController.new);
  EngineEventController get engineEventController =>
      _lazy('engineEventController', EngineEventController.new);
  ThreadActivationController get threadActivationController =>
      _lazy('threadActivationController', ThreadActivationController.new);
  AgentRunController get agentRunController =>
      _lazy('agentRunController', AgentRunController.new);
  ToolApprovalController get toolApprovalController =>
      _lazy('toolApprovalController', ToolApprovalController.new);
  SessionOpsController get sessionOpsController =>
      _lazy('sessionOpsController', SessionOpsController.new);
  AttachmentController get attachmentController =>
      _lazy('attachmentController', AttachmentController.new);
  VoiceController get voiceController =>
      _lazy('voiceController', VoiceController.new);

  /// Parses user USD text (e.g. `"12.50"` or `"$0.75"`) into exact integer micro-USD (`<= 1e15`),
  /// rejecting negative, overflow, and ambiguous comma-decimal inputs.
  static int? parseUsdToMicros(String raw) {
    var s = raw.trim();
    if (s.startsWith(r'$')) s = s.substring(1).trim();
    if (s.contains(',')) {
      if (!_kGroupedUsdRe.hasMatch(s)) return null;
      s = s.replaceAll(',', '');
    }
    if (!_kDecimalUsdRe.hasMatch(s)) return null;
    final parts = s.split('.');
    final whole = parts[0].isEmpty ? 0 : int.tryParse(parts[0]);
    final frac = parts.length < 2 ? 0 : int.tryParse(parts[1].padRight(6, '0'));
    if (whole == null || frac == null || whole > 1000000000) return null;
    return whole == 1000000000 && frac > 0 ? null : whole * 1000000 + frac;
  }

  List<LocalFontEntry> get systemFonts => prefs.systemFonts;
  bool get reduceMotionOverride =>
      session.safeMode || prefs.settings.reduceMotionOverride;
  bool get sendOnEnter => prefs.settings.sendOnEnter;
  bool get showTokenMetrics => prefs.settings.showTokenMetrics;
  EngineStorageStats? get storageStats => catalog.storageStats;
  int get walletDailySpendMicros => catalog.walletDailySpendMicros;
  String? get loadingModelsProviderId => catalog.loadingModelsProviderId;
  EngineUpdateCheck? get updateCheck => catalog.updateCheck;
  bool get checkingUpdates => catalog.checkingUpdates;
  bool get stagingUpdate => catalog.stagingUpdate;
  bool get installingUpdate => catalog.installingUpdate;
  String? get pendingUpdateVersion => catalog.pendingUpdateVersion;
  bool get showUpdateBanner => catalog.showUpdateBanner;
  bool get hasConfiguredProvider => catalog.providers.any((p) => p.isReady);
  int get activeThreadSpendMicros =>
      threadStore.partialThreadSpendMicros ??
      threadStore.computeLoadedNodesSpendMicros();
  bool get pinnedPanelOpen => prefs.pinnedPanelOpen;
  String get replyPrefill => threadStore.replyPrefill;
  String get profileAvatarPath => prefs.profileAvatarPath;
  int? get activeChatSpendLimitMicros => threadStore.activeChatSpendLimitMicros;
  Map<String, String> get toolPermissions => threadStore.toolPermissions;
  ComposerAttachment? get previewingAttachment => media.previewingAttachment;
  List<ComposerAttachment> get previewingAttachments =>
      media.previewingAttachments;
  int get previewingAttachmentIndex => media.previewingAttachmentIndex;
  EngineNode? get inspectingTurnNode => media.inspectingTurnNode;
  String? get highlightedSettingKey => prefs.highlightedSettingKey;
  bool get sidebarOpen => prefs.sidebarOpen;
  SidebarTab get sidebarTab => prefs.sidebarTab;
  String get sidebarFilter => prefs.sidebarFilterQuery.value;
  bool get searchPanelOpen => prefs.searchPanelOpen;
  String? get quotedExcerpt => threadStore.quotedExcerpt;
  bool get settingsOpen => prefs.settingsOpen;
  bool get settingsOpenedExplicitly => prefs.settingsOpenedExplicitly;
  SettingsTab get settingsTab => prefs.settingsTab;
  bool get commandPaletteOpen => prefs.commandPaletteOpen;
  bool get shortcutsOverlayOpen => prefs.shortcutsOverlayOpen;
  L10nKey? get toastKey => prefs.toast.value?.key;
  String get restoredDraft => threadStore.restoredDraft;
  int get draftEpoch => threadStore.draftEpoch;
  MediaOptions get mediaOptions => prefs.mediaOptions;
  Set<String> get disabledThinkingLevels => prefs.disabledThinkingLevels;
  bool isDefaultThreadTitle(String title) =>
      threadStore.defaultTitles.contains(title);
  set defaultThreadTitle(String title) {
    threadStore.defaultThreadTitle = title;
    if (title.isNotEmpty && threadStore.defaultTitles.length < 16) {
      threadStore.defaultTitles.add(title);
    }
  }

  String get activeModelId => resolveActiveModelId();
  String get activeProviderModelDisplay => switch (activeProvider) {
    final p? when p.isReady => activeModelId.isEmpty ? p.name : activeModelId,
    _ => '',
  };

  ({EngineProvider provider, String modelId})? get readAloudModel =>
      modelCatalogController.readAloudModel;

  void toggleTheme() => unawaited(
    applySettingMutation(
      EngineSettingMutation.textValue('theme', isDark ? 'day' : 'night'),
      quiet: true,
    ),
  );

  @override
  bool isThreadStreaming(String threadId) =>
      session.isThreadActiveOrPending(threadId, now());
  @override
  String get workspaceRootPath => threadStore.workspaceRootPath;
  @override
  String? get lastDiagnosticDetail =>
      session.diagnosticFor(threadStore.activeThread?.id)?.detail;
  @override
  Future<void> reloadActiveNodes(String threadId) =>
      historyWindowController.reloadActiveNodes(threadId);
  List<EngineSteeringMessage> get pendingSteering =>
      session.pendingSteeringFor(activeThread?.id);
  List<EngineBackgroundTask> get backgroundTasks =>
      session.chatState.backgroundTasks;
  String get sideQuestion => session.chatState.sideQuestion;
  String? get sideAnswer => session.chatState.sideAnswer;
  bool get hasAnyActiveRun => activeRunCount > 0;
  int get activeRunCount =>
      session.agentRuns.where((r) => r.isActive).length +
      session.pendingStartThreadIds(now()).length;

  @override
  void onBranchProjectionSynced() =>
      unawaited(threadBranchController.refreshTodos());

  @override
  void cleanupThreadState(String threadId) {
    super.cleanupThreadState(threadId);
    reconcileStagedAttachments();
  }

  @override
  void dispose() {
    if (disposed) return;
    final transfer = _lazyControllers['threadTransferController'];
    if (transfer is ThreadTransferController) {
      transfer.dispose();
    }
    final draft = _lazyControllers['composerDraftController'];
    if (draft is ComposerDraftController) {
      draft.dispose();
    }
    unawaited(PastedFileStaging.wipeOwner(this, dataDir: session.bootDataDir));
    super.dispose();
  }

  @override
  EngineProvider? get activeProvider => resolveActiveProvider();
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
    String? detail,
    ToastTone tone = ToastTone.info,
    Duration? duration,
    L10nKey? actionKey,
    VoidCallback? onAction,
  }) => settingsController.showToast(
    key,
    args: args,
    detail: detail,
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
