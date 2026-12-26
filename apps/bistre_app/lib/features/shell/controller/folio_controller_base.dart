import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../app/app_appearance.dart';
import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../../platform/power_guard_host.dart';
import 'catalog_store.dart';
import 'folio_controller_models.dart';
import 'live_turn_notifier.dart';
import 'media_voice_store.dart';
import 'session_store.dart';
import 'shell_state_adapter.dart';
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
      shellState: shellState,
      shouldPace: () =>
          !session.lowMemoryMode &&
          !session.safeMode &&
          !prefs.settings.reduceMotionOverride,
    );
    prefs = UiPrefsStore(computeAppearance: currentAppearance);
    stores = ShellStoreBindings(session, threadStore, catalog, media, prefs);
    prefs.sidebarFilterQuery.addListener(_onSidebarFilterChanged);
    if (pendingCrashReport != null) {
      shellState.setCrashReport(pendingCrashReport);
    }
  }

  final BistreEngineGateway gateway;
  final DateTime Function() clock;
  final FutureOr<void> Function(String locale)? onLocaleSynced;
  final String Function(L10nKey key)? translateKey;
  bool isDevEnvironment;

  String tKey(L10nKey key) => translateKey?.call(key) ?? key.key;

  void attachPendingCrashReport(String? r) => session.pendingCrashReport = r;

  late final SessionStore session;
  final ThreadStore threadStore;
  final CatalogStore catalog;
  final MediaVoiceStore media;
  late final UiPrefsStore prefs;
  late final ShellStoreBindings stores;
  final ShellStateAdapter shellState = ShellStateAdapter();

  Object? _catSig, _thrSig, _setSig, _runSig;
  String? _filterSig;

  void _onSidebarFilterChanged() {
    if (session.disposed) return;
    shellState.setSidebarFilter(_filterSig = prefs.sidebarFilterQuery.value);
  }

  /// Pushes changed domain inputs into the authoritative Rust `ShellReducer`.
  void syncShellState(int mask) {
    if (session.disposed) return;
    if ((mask & (StoreMask.catalog | StoreMask.composerCatalog)) != 0) {
      _syncCatalogToRust();
    }
    if ((mask & (StoreMask.thread | StoreMask.contextUsage)) != 0) {
      _syncThreadsToRust();
    }
    if ((mask & (StoreMask.prefs | StoreMask.appearance)) != 0) {
      _syncSettingsToRust();
    }
    if ((mask & StoreMask.run) != 0) {
      _syncRunsToRust();
      shellState.setBootState(
        session.bootState,
        safeMode: session.safeMode,
        lowMemoryMode: session.lowMemoryMode,
      );
    }
    if ((mask & (StoreMask.panel | StoreMask.prefs)) != 0) {
      shellState
        ..setSidebarOpen(prefs.sidebarOpen)
        ..setSidebarTab(prefs.sidebarTab)
        ..setChromePanel(
          settingsOpen: prefs.settingsOpen,
          settingsOpenedExplicitly: prefs.settingsOpenedExplicitly,
          settingsTab: prefs.settingsTab.name,
          workbenchOpen: prefs.workbenchOpen,
          workbenchTab: prefs.workbenchTab.name,
          searchPanelOpen: prefs.searchPanelOpen,
          globalSearchOpen: prefs.globalSearchOpen,
          commandPaletteOpen: prefs.commandPaletteOpen,
          pinnedPanelOpen: prefs.pinnedPanelOpen,
          rewindMenuOpen: prefs.rewindMenuOpen,
        );
    }
  }

  /// Ensures Rust `ShellReducer` reflects any direct store mutations before reading a projection.
  void ensureShellStateSynced() {
    if (session.disposed) return;
    if (_catSig != _curCatSig()) _syncCatalogToRust();
    if (_thrSig != _curThrSig()) _syncThreadsToRust();
    if (_setSig != _curSetSig()) _syncSettingsToRust();
    if (_runSig != _curRunSig()) _syncRunsToRust();
    final q = prefs.sidebarFilterQuery.value;
    if (_filterSig != q) shellState.setSidebarFilter(_filterSig = q);
  }

  Object _curCatSig() => (
    identityHashCode(catalog.providers),
    catalog.providers.length,
    identityHashCode(catalog.assistants),
    catalog.assistants.length,
    identityHashCode(catalog.defaultModels),
    catalog.activeAssistantId,
  );

  Object _curThrSig() => (
    identityHashCode(threadStore.threads),
    threadStore.threads.length,
    identityHashCode(threadStore.activeThread),
    identityHashCode(threadStore.renderProjection),
    threadStore.renderProjection.rows.length,
    threadStore.partialThreadSpendMicros,
    threadStore.pinnedNodeIds.length,
  );

  Object _curSetSig() => (identityHashCode(prefs.settings), prefs.systemIsDark);

  Object _curRunSig() =>
      (identityHashCode(session.agentRuns), session.agentRuns.length);

  void _syncCatalogToRust() {
    _catSig = _curCatSig();
    shellState.syncCatalog(
      providers: catalog.providers,
      assistants: catalog.assistants,
      defaultModels: catalog.defaultModels,
      fallbackAssistantId: catalog.activeAssistantId,
    );
  }

  void _syncThreadsToRust() {
    _thrSig = _curThrSig();
    var loadedSpend = 0;
    for (final n in threadStore.visibleBranchNodes) {
      loadedSpend += n.usageMeta?.costMicros ?? 0;
    }
    shellState.syncThreads(
      threads: threadStore.threads,
      activeThreadId: threadStore.activeThread?.id,
      pinnedNodes: threadStore.pinnedNodes,
      partialThreadSpendMicros: threadStore.partialThreadSpendMicros,
      loadedNodesSpendMicros: loadedSpend,
    );
  }

  void _syncSettingsToRust() {
    _setSig = _curSetSig();
    shellState.syncSettings(
      settings: prefs.settings,
      systemIsDark: prefs.systemIsDark,
    );
  }

  void _syncRunsToRust() {
    _runSig = _curRunSig();
    shellState.syncRuns(
      runs: session.agentRuns,
      pendingStartThreadIds: session.pendingStartThreadIds(now()),
      unreadDoneThreadIds: session.unreadDone,
      pendingSteeringCount: session
          .pendingSteeringFor(threadStore.activeThread?.id)
          .length,
      eventStreamDisconnected: session.eventStreamDisconnected,
    );
  }

  DateTime now() => clock();
  bool get disposed => session.disposed;
  ValueNotifier<EngineContextBreakdown> get contextBreakdown =>
      threadStore.contextBreakdown;
  ValueNotifier<AppAppearance> get appearance => prefs.appearanceNotifier;
  ValueNotifier<String?> get revealRequest => threadStore.revealRequest;
  LiveTurnNotifier get liveTurn => session.liveTurn;
  ValueNotifier<UpdateDownloadProgress?> get updateDownloadProgress =>
      catalog.updateDownloadProgress;
  ValueNotifier<String?> get speakingNodeIdNotifier =>
      media.speakingNodeIdNotifier;
  ValueNotifier<int> get voiceControlsState => media.voiceControlsState;
  ValueNotifier<bool> get sidebarOpenNotifier => prefs.sidebarOpenNotifier;
  ValueNotifier<String> get sidebarFilterQuery => prefs.sidebarFilterQuery;
  SearchNotifier get search => threadStore.search;
  String get webSearchEndpoint => catalog.webSearchEndpoint;
  List<EngineMcpServerConfig> get mcpServers => catalog.mcpServers;
  String? get pinnedContextNodeId => threadStore.pinnedContextNodeId;
  List<EngineCheckpoint> get checkpoints => threadStore.checkpoints;
  String get activeThreadMode {
    ensureShellStateSynced();
    return shellState.current.activeThreadMode;
  }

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

  void notify([int mask = StoreMask.all]) =>
      dispatchControllerNotify(this, mask, super.notifyListeners);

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
    final key = extractDiagKey(error), detail = extractDiagDetail(error);
    final reason = extractDiagReason(detail);
    final forSettings = prefs.settingsOpen && (threadId?.isEmpty ?? true);
    if (forSettings) {
      session.setSettingsDiagnostic(key, detail: detail, reason: reason);
    } else {
      final tid = threadId ?? activeThread?.id;
      session.setDiagnosticFor(tid, key, detail: detail, reason: reason);
      session.chatState.lastDiagnosticDetail = detail;
    }
    recordUiLog('error', forSettings ? 'settings' : 'action', '$key ($error)');
    notify(forSettings ? StoreMask.session : StoreMask.sessionComposer);
  }

  void clearSettingsDiagnostic() {
    if (session.disposed || session.settingsDiagnostic == null) return;
    session.clearSettingsDiagnostic();
    notify(StoreMask.session);
  }

  /// Current monotonic thread transition epoch.
  int get threadEpoch => threadStore.transitions.epoch;

  /// Current thread and branch state token for guarding async branch mutations.
  BranchStateToken get branchToken => threadStore.transitions.branchToken;

  /// Whether [epoch] still matches the current transition epoch and the
  /// controller is not disposed.
  bool isCurrentEpoch(int epoch) =>
      !session.disposed && threadStore.transitions.isCurrentEpoch(epoch);

  /// Whether async work bound to `(threadId, token)` may still mutate
  /// the open thread's DAG/branch state.
  bool isSameBranchState(String threadId, BranchStateToken token) =>
      !session.disposed &&
      threadStore.activeThread?.id == threadId &&
      threadStore.transitions.isCurrentBranch(token);

  /// Returns the subset of [candidateIds] with an active/pending run or running background task.
  List<String> activeThreadIdsIn(Iterable<String> candidateIds) =>
      session.activeThreadIdsIn(candidateIds, now());

  /// Clears all per-thread maps and attachments.
  void cleanupThreadState(String threadId) {
    session.clearThreadData(threadId);
    media.clearAttachmentsFor(threadId);
    threadStore.manuallyRenamedThreads.remove(threadId);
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
    ++prefs.settingsReplaceEpoch;
    prefs.settings = next;
    prefs.sidebarOpen = prefs.sidebarOpenNotifier.value = next.sidebarOpen;
    prefs.disabledThinkingLevels = next.disabledThinkingLevels.toSet();
    prefs.profileAvatarPath = next.userAvatarPath;
    _syncSettingsToRust();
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
  List<EngineNode> get nodes => threadStore.visibleBranchNodes;
  String get activeAssistantId {
    ensureShellStateSynced();
    return shellState.current.activeAssistantId;
  }

  EngineAssistant? get activeAssistant =>
      catalog.assistants.where((a) => a.id == activeAssistantId).firstOrNull ??
      catalog.assistants.firstOrNull;

  bool get isStreaming =>
      activeThread != null && isThreadStreaming(activeThread!.id);

  bool get isSwitchingThread => threadStore.transitions.isSwitching;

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

  // Minimal contracts invoked via FolioControllerBase helpers.
  bool isThreadStreaming(String threadId);
  EngineProvider? get activeProvider;
  String get workspaceRootPath;
  String? get lastDiagnosticDetail;
  List<ComposerAttachment> get attachments;
  Future<void> reloadActiveNodes(String threadId);
  bool isStillOn(String threadId, int generation);
  void showToast(
    L10nKey key, {
    Map<String, Object?>? args,
    ToastTone tone = ToastTone.info,
    Duration? duration,
    L10nKey? actionKey,
    VoidCallback? onAction,
  });
  Future<void> openWebLink(String url);
  void openLink(String url) => unawaited(openWebLink(url));
  Future<void> copyText(String text);
  void copyCode(String text) => unawaited(copyText(text));
  Future<bool> applySettingMutation(
    EngineSettingMutation mutation, {
    bool quiet = false,
    bool notifyUi = true,
  });
  Future<void> flushPendingDraft();
  void recordUiLog(String level, String category, String message);
  void onBranchProjectionSynced() {}
  Future<void> saveCachedModels(
    String providerId,
    List<EngineProviderModel> models,
  );

  @override
  void dispose() {
    session.disposed = true;
    session.chatState.dictationSeq++;
    BistrePowerGuardHost.detachPowerEventListener();
    unawaited(flushPendingDraft());
    BistreDesktopHost.detachMicPcmListener();
    unawaited(BistreDesktopHost.stopMicCapture());
    if (media.liveVoiceSessionId case final activeVoiceId?) {
      media.liveVoiceSessionId = null;
      unawaited(gateway.stopLiveVoiceSession(activeVoiceId));
    }
    prefs.sidebarFilterQuery.removeListener(_onSidebarFilterChanged);
    shellState.dispose();
    stores.dispose();
    super.dispose();
  }
}
