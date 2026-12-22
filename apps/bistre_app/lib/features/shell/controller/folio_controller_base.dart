import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../app/app_appearance.dart';
import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../../platform/power_guard_host.dart';
import '../../chat/timeline/tool_timeline_view.dart';
import 'catalog_store.dart';
import 'folio_controller_models.dart';
import 'live_turn_notifier.dart';
import 'media_voice_store.dart';
import 'session_store.dart';
import 'store_routing.dart';
import 'thread_store.dart';
import 'ui_display_prefs.dart';
import 'ui_prefs_store.dart';

export 'store_routing.dart' show ShellStoreBindings, StoreMask;

/// Shared state-store holder and cross-domain contract for `FolioController`.
///
/// Domain state lives in five standalone stores:
/// [session], [threadStore], [catalog], [media], and [prefs].
abstract class FolioControllerBase extends ChangeNotifier {
  FolioControllerBase({
    required this.gateway,
    required String defaultThreadTitle,
    this.onLocaleSynced,
    this.translateKey,
    this.isDevEnvironment = false,
    this.clock = DateTime.now,
    String? pendingCrashReport,
  }) : threadStore = ThreadStore(defaultThreadTitle: defaultThreadTitle),
       catalog = CatalogStore(),
       media = MediaVoiceStore() {
    session = SessionStore(
      pendingCrashReport: pendingCrashReport,
      shouldPace: () =>
          !session.lowMemoryMode &&
          !session.safeMode &&
          !prefs.settings.reduceMotionOverride,
    );
    prefs = UiPrefsStore(computeAppearance: currentAppearance);
    stores = ShellStoreBindings(session, threadStore, catalog, media, prefs);
  }

  final BistreEngineGateway gateway;
  EngineSessionGateway get sessionGateway => gateway;
  EngineThreadGateway get threadGateway => gateway;
  EngineCatalogGateway get catalogGateway => gateway;
  EngineMediaGateway get mediaGateway => gateway;
  EnginePrefsGateway get prefsGateway => gateway;
  final DateTime Function() clock;
  final FutureOr<void> Function(String locale)? onLocaleSynced;
  final String Function(L10nKey key)? translateKey;
  bool isDevEnvironment;

  String tKey(L10nKey key) => translateKey?.call(key) ?? key.key;

  void attachPendingCrashReport(String? report) =>
      session.pendingCrashReport = report;

  late final SessionStore session;
  final ThreadStore threadStore;
  final CatalogStore catalog;
  final MediaVoiceStore media;
  late final UiPrefsStore prefs;
  late final ShellStoreBindings stores;

  DateTime now() => clock();
  bool get disposed => session.disposed;
  ValueNotifier<EngineContextBreakdown> get contextBreakdown =>
      threadStore.contextBreakdown;
  ValueNotifier<AppAppearance> get appearance => prefs.appearanceNotifier;
  ValueNotifier<String?> get revealRequest => threadStore.revealRequest;
  LiveTurnNotifier get liveTurn => session.liveTurn;
  ValueNotifier<UpdateDownloadProgress?> get updateDownloadProgress =>
      catalog.updateDownloadProgress;
  ValueNotifier<int> get voiceState => media.voiceState;
  ValueNotifier<bool> get sidebarOpenNotifier => prefs.sidebarOpenNotifier;
  ValueNotifier<String> get sidebarFilterQuery => prefs.sidebarFilterQuery;
  SearchNotifier get search => threadStore.search;
  String get appWorkspaceRootPath => threadStore.workspaceRootPath;
  String get webSearchEndpoint => catalog.webSearchEndpoint;
  List<EngineMcpServerConfig> get mcpServers => catalog.mcpServers;
  String? get pinnedContextNodeId => threadStore.pinnedContextNodeId;
  List<EngineCheckpoint> get checkpoints => threadStore.checkpoints;
  String get activeThreadMode => threadStore.activeThread?.mode ?? 'act';
  ToastNotifier get toast => prefs.toast;
  ValueNotifier<({String threadId, int rev})> get threadLiveRevision =>
      threadStore.threadLiveRevision;
  ValueNotifier<({String? subRunId, int rev})> get subagentTranscriptRevision =>
      session.subagentTranscriptRevision;
  ValueNotifier<bool> get draftSavedState => threadStore.draftSavedState;

  void reconcileStagedAttachments() {}

  bool isCurrentThread(String threadId, [int? generation]) => generation != null
      ? isStillOn(threadId, generation)
      : !session.disposed && threadStore.activeThread?.id == threadId;

  void notify([int mask = StoreMask.all]) => stores.dispatch(
    mask,
    onAttachments: reconcileStagedAttachments,
    onContextUsage: syncContextUsage,
    onAggregate: super.notifyListeners,
  );

  void wakeContextUsage() {
    if (!session.contextUsageDeferred) return;
    session.contextUsageDeferred = false;
    syncContextUsage();
  }

  void invalidateContextUsage() {
    threadStore.contextUsageKey = null;
    syncContextUsage();
  }

  void syncContextUsage() {
    if (session.bootState != BootState.ready ||
        session.postBootDeferred ||
        session.contextUsageDeferred)
      return;
    final thread = threadStore.activeThread?.id;
    final leaf = visibleBranchNodes.lastOrNull?.id;
    final key = '$thread|$leaf|${threadStore.pinnedContextNodeId}';
    if (key == threadStore.contextUsageKey) return;
    threadStore.contextUsageKey = key;
    final seq = ++threadStore.contextUsageSeq;
    if (thread == null || leaf == null) {
      threadStore.contextBreakdown.value = EngineContextBreakdown.empty;
      return;
    }
    bool stale() => seq != threadStore.contextUsageSeq || session.disposed;
    unawaited(
      gateway
          .contextBreakdown(thread, leaf)
          .then(
            (usage) {
              if (!stale()) threadStore.contextBreakdown.value = usage;
            },
            onError: (Object e) {
              if (stale()) return;
              threadStore.contextUsageKey = null;
              noteNonFatal('context_usage', e);
            },
          ),
    );
  }

  AppAppearance currentAppearance() => AppAppearance(
    isDark: isDark,
    themeId: prefs.settings.theme,
    accentPreset: prefs.settings.accentPreset,
    customAccentHex: prefs.settings.customAccentHex,
    typography: resolvedTypography,
    reducedEffects: session.lowMemoryMode || session.safeMode,
    reduceMotion: session.safeMode || prefs.settings.reduceMotionOverride,
    syntaxThemeId: isDark
        ? prefs.uiPrefs.codeSyntaxThemeDark
        : prefs.uiPrefs.codeSyntaxThemeLight,
    customTheme: prefs.uiPrefs.customTheme,
  );

  void noteNonFatal(String where, Object error) {
    final key = extractDiagKey(error);
    recordUiLog('warn', where, key);
    debugPrint('[bistre] non-fatal $where: $key');
  }

  void fail(Object error, {String? threadId}) {
    if (session.disposed) return;
    final key = extractDiagKey(error);
    final detail = extractDiagDetail(error);
    final reason = extractDiagReason(detail);
    if (prefs.settingsOpen && (threadId == null || threadId.isEmpty)) {
      session.setSettingsDiagnostic(key, detail: detail, reason: reason);
      recordUiLog('error', 'settings', '$key ($error)');
      notify(StoreMask.session);
      return;
    }
    final tid = threadId ?? threadStore.activeThread?.id;
    session.setDiagnosticFor(tid, key, detail: detail, reason: reason);
    session.chatState.lastDiagnosticDetail = detail;
    recordUiLog('error', 'action', '$key ($error)');
    notify(StoreMask.sessionComposer);
  }

  void clearSettingsDiagnostic() {
    if (session.disposed || session.settingsDiagnostic == null) return;
    session.clearSettingsDiagnostic();
    notify(StoreMask.session);
  }

  /// Whether async work bound to `(threadId, threadGen, branchGen)` may still mutate
  /// the open thread's DAG/branch state (`A-040`).
  bool isSameBranchState(String threadId, int threadGen, int branchGen) =>
      !session.disposed &&
      threadStore.activeThread?.id == threadId &&
      threadStore.threadGeneration == threadGen &&
      threadStore.branchGeneration == branchGen;

  /// Returns the subset of [candidateIds] with an active/starting run, active
  /// agent run, or running background task.
  List<String> activeThreadIdsIn(Iterable<String> candidateIds) =>
      session.activeThreadIdsIn(candidateIds);

  /// Clears all per-thread maps, attachments, and split-pane references (`A-040` / `A-095`).
  void cleanupThreadState(String threadId) {
    session.clearThreadData(threadId);
    media.clearAttachmentsFor(threadId);
    threadStore.manuallyRenamedThreads.remove(threadId);
    threadStore.pendingNodeDeletes.drain((k) => k.$1 == threadId);
    if (prefs.splitSecondaryThreadId == threadId) {
      prefs.splitSecondaryThreadId = null;
      prefs.splitViewOpen = false;
    }
  }

  Future<void> guardVoid(Future<void> Function() action, {String? threadId}) =>
      guardBool(action, threadId: threadId);

  Future<T> runNonFatal<T>(
    String where,
    Future<T> Function() action,
    T fallback,
  ) async {
    try {
      return await action();
    } catch (e) {
      noteNonFatal(where, e);
      return fallback;
    }
  }

  Future<void> nonFatalVoid(String where, Future<void> Function() action) =>
      runNonFatal<void>(where, action, null);

  Future<T?> guardNullable<T>(Future<T?> Function() run, [String? tid]) =>
      guardOr<T?>(null, run, threadId: tid);

  void replaceSettings(EngineSettings next) {
    prefs.settingsSaveTimer?.cancel();
    prefs.pendingQuietSettings = null;
    ++prefs.settingsSeq;
    prefs.settings = next;
    prefs.sidebarOpen = prefs.sidebarOpenNotifier.value = next.sidebarOpen;
  }

  EngineSettings get settings => prefs.settings;
  UiDisplayPrefs get uiPrefs => prefs.uiPrefs;
  bool get isDark => BistreThemePreset.isDarkFor(
    prefs.settings.theme,
    systemIsDark: prefs.systemIsDark,
  );
  BistreTypographyConfig get resolvedTypography => BistreTypographyConfig(
    proseFontFamily: prefs.loadedProseFontFamily,
    monoFontFamily: prefs.loadedMonoFontFamily,
    baseFontSizePx: prefs.settings.fontSizePx.clamp(12, 28).toDouble(),
    lineHeightFactor: (prefs.settings.lineHeightBps.clamp(13000, 20000)) / 1e4,
    readingWidthPx: prefs.settings.readingWidthPx.toDouble().clamp(
      BistreSpacing.readingWidthMin,
      BistreSpacing.readingWidthMax,
    ),
  );
  List<EngineProvider> get providers => catalog.providers;
  List<EngineProviderModel> modelsForProvider(String providerId) =>
      catalog.modelsByProvider[providerId] ?? const [];
  List<EngineAssistant> get assistants => catalog.assistants;
  List<EngineThread> get threads => threadStore.threads;
  EngineThread? get activeThread => threadStore.activeThread;
  List<EngineNode> get nodes => threadStore.nodes;
  String get activeAssistantId =>
      threadStore.activeThread?.assistantId ?? catalog.activeAssistantId;
  EngineAssistant? get activeAssistant =>
      catalog.assistants.where((a) => a.id == activeAssistantId).firstOrNull ??
      catalog.assistants.firstOrNull;

  bool get isStreaming =>
      threadStore.activeThread != null &&
      isThreadStreaming(threadStore.activeThread!.id);

  bool get isSwitchingThread => threadStore.switchingToThreadId != null;

  List<EngineNode> get visibleBranchNodes => threadStore.visibleBranchNodes;

  EngineNode? lastVisibleByRole(String role) =>
      visibleBranchNodes.reversed.where((n) => n.role == role).firstOrNull;

  static final _diagKeyRe = RegExp(r'\bdiag\.[a-z0-9_.]+\b');
  static final _detailRe = RegExp(r'(\()?diag\.[a-z0-9_.]+(:|\s\()([^\r\n]+)');
  static final _diagReasonRe = RegExp(r'(?:^|;)reason=([^;]+)');

  static String extractDiagKey(Object error) =>
      _diagKeyRe.firstMatch(error.toString())?.group(0) ??
      'diag.internal.error';

  static String? extractDiagDetail(Object error) {
    final match = _detailRe.firstMatch(error.toString());
    if (match == null) return null;
    final wrapped = match.group(1) != null || match.group(2)!.endsWith('(');
    var raw = match.group(3)!.trim();
    if (wrapped && raw.endsWith(')'))
      raw = raw.substring(0, raw.length - 1).trim();
    return raw.isEmpty ? null : raw;
  }

  static String? extractDiagReason(String? detail) {
    final raw = _diagReasonRe.firstMatch(detail ?? '')?.group(1)?.trim();
    return (raw == null || raw.isEmpty) ? null : raw;
  }

  // Cross-mixin contracts.
  bool isThreadStreaming(String threadId);
  bool isDefaultThreadTitle(String title);
  void selectSiblingNodeById(String parentKey, String nodeId);
  List<ToolActivityEntry> get toolActivities;
  EngineProvider? get activeProvider;
  String get activeModelId;
  String get workspaceRootPath;
  List<EngineThread> get openTabs;
  bool get androidKeepReadyInBackground;
  AndroidPowerState get androidPowerState;
  List<EngineBackgroundTask> get backgroundTasks;
  bool get dictationPaused;
  bool get liveVoiceHandsFree;
  String? get lastDiagnosticDetail;
  List<ComposerAttachment> get attachments;
  ({EngineProvider provider, String modelId})? get readAloudModel;
  String get sideQuestion;
  String? get sideAnswer;

  Future<bool> refreshAgentRuns();
  Future<({List<EngineNode> nodes, bool earlier})> loadNodes(
    String threadId, {
    int keep = 0,
  });
  Future<void> reloadActiveNodes(String threadId);
  Future<int> refreshThreadSummary({bool notifyOnComplete = true});
  Future<int> refreshTreeOutline({bool notifyOnComplete = true});
  Future<void> loadProjects();
  void syncChatFolder();
  void setLowMemoryMode(bool enabled);
  Future<void> activateThread(
    EngineThread thread, {
    bool deferExtras = false,
    EngineBootSnapshot? snapshot,
  });
  void flushDeferredThreadExtras(String threadId, int generation);
  void handleEngineEvent(BistreEvent event);
  bool isStillOn(String threadId, int generation);
  Future<void> refreshRunsAndPower();
  Future<void> selectThread(String threadId);
  Future<void> createNewFolio({
    String? title,
    String? assistantId,
    String? projectId,
  });
  Future<bool> enqueueSteeringMessage(String text);
  Future<void> removeSteeringMessage(String steeringId);
  Future<void> markThreadViewed(String threadId);
  Future<void> restoreUnreadDone();
  Future<void> restorePendingApprovals();
  Future<void> reconcileLiveRuns();
  Future<void> reconcileAfterReconnect();
  Future<void> syncAndroidService();
  void swapLiveTurnFor(String? previousThreadId, String nextThreadId);
  void onRunStarted(String threadId, String nodeId);
  void onStepCommitted(EngineNode node);
  void onTextDelta(String threadId, String delta, String nodeId);
  void onThinkingDelta(String threadId, String delta, String nodeId);
  bool onRunFinished(String threadId, String nodeId, {required bool cancelled});
  void recordToolActivityFor(ToolActivityEntry entry);
  void showToast(
    L10nKey key, {
    Map<String, Object?>? args,
    ToastTone tone = ToastTone.info,
    Duration? duration,
    L10nKey? actionKey,
    VoidCallback? onAction,
  });
  void dismissToast({bool triggerExpire = false});
  void openSettings([SettingsTab? tab]);
  void openSettingsAt(
    SettingsTab tab, {
    String? sectionKey,
    String? anchorKey,
    String? disclosureId,
    String? settingKey,
    String? providerId,
  });
  Future<void> openWebLink(String url);
  void openLink(String url) => unawaited(openWebLink(url));
  Future<void> copyText(String text);
  void copyCode(String text) => unawaited(copyText(text));
  Future<bool> applySettingsPatch(
    EngineSettings Function(EngineSettings current) patch, {
    bool quiet = false,
    bool notifyUi = true,
    bool? showSavedToast,
    Duration? debounce,
  });
  Future<bool> updateSettings(EngineSettings next, {bool quiet = false});
  Future<void> persistCurrentWindowBounds();
  Future<void> refreshPrices();
  Future<void> refreshPricesAndCatalogs();
  Future<void> recordRecentModel(String providerId, String modelId);
  Future<void> clearProviderModelCache(String providerId);
  Future<void> checkForUpdates({
    String? feedUrlOverride,
    bool background = false,
  });
  Future<void> loadPendingUpdate();
  Future<void> undoDeleteThread(String threadId);
  Future<void> flushPendingDeletes();
  Future<void> flushPendingNodeDeletes({String? threadId});
  List<EngineThread> withoutPendingDeletes(List<EngineThread> threads);
  Future<void> persistMcpServers({L10nKey? toast});
  Future<int?> fetchModelsForProvider(
    String providerId, {
    bool showErrorToast = false,
  });
  Future<bool> saveProviderApiKey(String providerId, String rawKey);
  Future<void> loadAgentWorkspaceConfig();
  Future<int> loadThreadKvExtras(
    String threadId,
    int generation, {
    bool notifyOnComplete = true,
  });
  Future<void> flushPendingDraft();
  Future<bool> submitPassage(String rawText);
  Future<void> regenerateFromAssistantNode(
    EngineNode assistantNode, {
    String guidance = '',
  });
  Future<void> updateSearch(String query);
  Future<void> revealNode(String threadId, String nodeId);
  void refreshInlineFindMatches({
    String? preferredNodeId,
    List<EngineSearchHit>? hits,
  });
  Future<void> setWorkspaceRootPath(String path);
  Future<void> setWebSearchEndpoint(String endpoint);
  Future<void> addMcpServer(EngineMcpServerConfig server);
  Future<bool> setMcpToken(String serverId, String token);
  void closeAttachmentPreview();
  void closePinnedPanel();
  void closeTurnDetails();
  Future<int> refreshChatActionState({
    bool notifyOnComplete = true,
    int? generation,
  });
  Future<int> refreshBackgroundTasks({
    bool notifyOnComplete = true,
    int? generation,
  });
  Future<void> refreshAndroidHostStates();
  void recordUiLog(String level, String category, String message);
  void insertDraftText(String text);
  void focusBranchNode(String targetNodeId);
  void closeSessionTree();
  void recordToolActivity(ToolActivityEntry entry);
  Future<int> refreshChatFiles({bool notifyOnComplete = true, int? generation});
  Future<void> refreshCheckpoints();
  Future<void> refreshLibrary();
  Future<void> loadExtendedKvPrefs();
  Future<int> refreshThreadGrounding({
    bool notifyOnComplete = true,
    int? generation,
  });
  Future<void> refreshWorkspaceHooks();
  Future<void> refreshGitBranch();
  Future<ProviderAdvancedConfig> loadProviderAdvanced(String providerId);
  EngineResolvedEndpoint resolveProviderEndpoint(
    String dialect,
    String baseUrl,
  );
  Future<void> saveCachedModels(
    String providerId,
    List<EngineProviderModel> models,
  );
  Future<void> loadAllAssistantTools();
  void handleLiveVoiceStateEvent(LiveVoiceStateEvent event);
  void handleLiveVoiceTranscriptEvent(LiveVoiceTranscriptEvent event);
  void handleLiveVoiceAudioEvent(LiveVoiceAudioEvent event);
  Future<void> handleHostActionRequested(HostActionRequestedEvent event);

  void closeInlineEditor({required bool project, bool respectGuard = false}) {
    if (prefs.dismissInlineEditor(project: project, respectGuard: respectGuard))
      notify(StoreMask.prefs);
  }

  void dismissProjectEditor() =>
      closeInlineEditor(project: true, respectGuard: true);
  void dismissAssistantEditor() =>
      closeInlineEditor(project: false, respectGuard: true);

  @override
  void dispose() {
    session.disposed = true;
    session.chatState.dictationSeq++;
    BistrePowerGuardHost.detachPowerEventListener();
    unawaited(flushPendingDraft());
    prefs.settingsSaveTimer?.cancel();
    if (prefs.pendingQuietSettings case final unsaved?)
      unawaited(gateway.saveSettings(unsaved));
    BistreDesktopHost.detachMicPcmListener();
    unawaited(BistreDesktopHost.stopMicCapture());
    if (media.liveVoiceSessionId case final activeVoiceId?) {
      media.liveVoiceSessionId = null;
      unawaited(gateway.stopLiveVoiceSession(activeVoiceId));
    }
    unawaited(flushPendingDeletes());
    stores.dispose();
    super.dispose();
  }
}
