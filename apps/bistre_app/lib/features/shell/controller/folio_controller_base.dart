import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../app/app_appearance.dart';
import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/font_manager.dart';
import '../../../platform/host_bridge.dart';
import '../../../platform/host_memory.dart' show IdleMemoryManager;
import '../../../platform/power_guard_host.dart';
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
    this.onClockFormatSynced,
    this.translateKey,
    this.isDevEnvironment = false,
    this.clock = DateTime.now,
    String? pendingCrashReport,
  }) : threadStore = ThreadStore(defaultThreadTitle: defaultThreadTitle),
       catalog = CatalogStore(),
       media = MediaVoiceStore() {
    session = SessionStore(
      pendingCrashReport: pendingCrashReport,
      clock: clock,
      shouldPace: () =>
          !session.lowMemoryMode &&
          !session.safeMode &&
          !prefs.settings.reduceMotionOverride,
    );
    prefs = UiPrefsStore(computeAppearance: currentAppearance);
    stores = ShellStoreBindings(session, threadStore, catalog, media, prefs);
    _detachIdleCacheClear = IdleMemoryManager.instance.registerCacheClearHook(
      _evictIdleStoreCaches,
    );
  }

  VoidCallback? _detachIdleCacheClear;

  void _evictIdleStoreCaches() {
    if (session.disposed) return;
    session.trimIdleRunCaches(now: clock());
    catalog.clearIdleCaches(
      activeProviderId: activeProvider?.id,
      activeModelId: resolveActiveModelId(),
      keepStorageFiles: prefs.settingsOpen,
    );
    if (!prefs.settingsOpen && !prefs.loadingSystemFonts) {
      prefs
        ..systemFonts = const <LocalFontEntry>[]
        ..systemFontsLoaded = false;
      BistreFontManager.clearSystemFontsCache();
    }
  }

  final BistreEngineGateway gateway;
  final DateTime Function() clock;
  final FutureOr<void> Function(String locale)? onLocaleSynced;
  final void Function(String clockFormat)? onClockFormatSynced;
  final String Function(L10nKey key)? translateKey;
  bool isDevEnvironment;

  String tKey(L10nKey key) => translateKey?.call(key) ?? '#${key.index}';

  void attachPendingCrashReport(String? r) => session.pendingCrashReport = r;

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
    final leaf = threadStore.lastVisibleNodeId;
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
    final tid = threadStore.activeThread?.assistantId;
    if (tid != null && tid.trim().isNotEmpty) return tid;
    if (catalog.activeAssistantId.trim().isNotEmpty) {
      return catalog.activeAssistantId;
    }
    return catalog.assistants.firstOrNull?.id ?? 'default_assistant';
  }

  EngineAssistant? get activeAssistant =>
      catalog.assistants.where((a) => a.id == activeAssistantId).firstOrNull ??
      catalog.assistants.firstOrNull;

  EngineProvider? _findProvider(String? rawId, {required bool requireEnabled}) {
    final id = rawId?.trim();
    if (id == null || id.isEmpty) return null;
    for (final p in catalog.providers) {
      if (p.id == id && (!requireEnabled || p.isEnabled)) return p;
    }
    return null;
  }

  @protected
  EngineProvider? resolveActiveProvider() =>
      _findProvider(
        threadStore.activeThread?.providerIdOverride,
        requireEnabled: false,
      ) ??
      _findProvider(activeAssistant?.defaultProviderId, requireEnabled: true) ??
      _findProvider(
        catalog.defaultModels.globalProviderId,
        requireEnabled: true,
      ) ??
      _findProvider(prefs.settings.activeProviderId, requireEnabled: true) ??
      catalog.providers.where((p) => p.isReady).firstOrNull ??
      catalog.providers.firstOrNull;

  @protected
  String resolveActiveModelId() {
    final provider = activeProvider;
    String? matching(String? rawModel, [String? rawPid]) {
      final m = rawModel?.trim();
      if (m == null || m.isEmpty) return null;
      final pid = rawPid?.trim() ?? '';
      if (pid.isNotEmpty && provider != null && provider.id != pid) return null;
      return m;
    }

    return matching(threadStore.activeThread?.modelIdOverride) ??
        matching(activeAssistant?.defaultModelId) ??
        matching(
          catalog.defaultModels.globalModelId,
          catalog.defaultModels.globalProviderId,
        ) ??
        matching(
          prefs.settings.activeModelId,
          prefs.settings.activeProviderId,
        ) ??
        matching(provider?.defaultModel) ??
        '';
  }

  bool get isStreaming =>
      activeThread != null && isThreadStreaming(activeThread!.id);

  bool get isSwitchingThread => threadStore.transitions.isSwitching;

  List<EngineNode> get visibleBranchNodes => threadStore.visibleBranchNodes;

  EngineNode? lastVisibleByRole(String role) =>
      visibleBranchNodes.reversed.where((n) => n.role == role).firstOrNull;

  static String extractDiagKey(Object error) =>
      ThreadDiagnosticState.extractKey(error);

  static String? extractDiagDetail(Object error) =>
      ThreadDiagnosticState.extractDetail(error);

  static String? extractDiagReason(String? detail) =>
      ThreadDiagnosticState.extractReason(detail);

  static L10nKey resolveDictationErrorKey(Object error) {
    if (extractDiagDetail(error) == 'local_stt_model_not_installed') {
      return L10nKey.voiceDictateLocalModelRequired;
    }
    return L10nKey.tryFromKey(extractDiagKey(error)) ??
        L10nKey.voiceDictateMicUnavailable;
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
    String? detail,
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
    _detachIdleCacheClear?.call();
    _detachIdleCacheClear = null;
    session.chatState.dictationSeq++;
    BistrePowerGuardHost.detachPowerEventListener();
    unawaited(flushPendingDraft());
    BistreHostBridge.detachMicPcmListener();
    unawaited(BistreHostBridge.stopMicCapture());
    if (media.resetLiveVoiceToIdle() case LiveVoiceActive(:final sessionId)) {
      unawaited(gateway.stopLiveVoiceSession(sessionId));
    }
    stores.dispose();
    super.dispose();
  }
}
