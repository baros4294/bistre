import 'dart:async';

import 'package:flutter/foundation.dart' show ChangeNotifier, ValueNotifier;

import '../../../app/shell_notifiers.dart';
import '../../../bridge/action_stream.dart' show BranchCompareFrame;
import '../../../bridge/bistre_engine.dart';
import 'stores/thread_transition_coordinator.dart';
import 'thread_dag_projection.dart';

export 'stores/thread_transition_coordinator.dart'
    show BranchStateToken, ThreadTransitionCoordinator, ThreadTransitionToken;
export 'thread_dag_projection.dart';

part 'thread_store_projection.dart';

abstract class _ThreadStoreState extends ChangeNotifier {
  _ThreadStoreState({required this.defaultThreadTitle})
    : defaultTitles = <String>{
        if (defaultThreadTitle.isNotEmpty) defaultThreadTitle,
      };

  static final RegExp _kWhitespaceRe = RegExp(r'\s+');

  String defaultThreadTitle;
  final Set<String> defaultTitles;

  List<EngineThread> _threads = const <EngineThread>[];
  List<EngineThread> get threads => _threads;
  set threads(List<EngineThread> value) {
    final changed = !_sidebarThreadsEqual(_threads, value);
    _threads = value;
    if (changed) bumpSidebarListRevision();
  }

  Set<String> _archivedThreadIds = <String>{};
  Set<String> get archivedThreadIds => _archivedThreadIds;
  set archivedThreadIds(Set<String> value) {
    final changed =
        _archivedThreadIds.length != value.length ||
        !_archivedThreadIds.containsAll(value);
    _archivedThreadIds = value;
    if (changed) bumpSidebarListRevision();
  }

  int _archivedRevision = 0;
  int get archivedRevision => _archivedRevision;
  set archivedRevision(int value) {
    if (_archivedRevision == value) return;
    _archivedRevision = value;
    bumpSidebarListRevision();
  }

  final Map<String, String> threadSnippets = <String, String>{};
  int snippetsRevision = 0;
  int totalThreadCount = 0;
  bool loadingMoreThreads = false;
  bool get hasMoreThreads => threads.length < totalThreadCount;

  /// Narrow notifier incremented only when sidebar thread membership, ordering,
  /// titles, pin states, timestamps, archive flags, or active selection change.
  final ValueNotifier<int> sidebarListRevision = ValueNotifier<int>(0);

  void bumpSidebarListRevision() {
    if (!_disposed) sidebarListRevision.value++;
  }

  static bool _sidebarThreadsEqual(List<EngineThread> a, List<EngineThread> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      final x = a[i], y = b[i];
      if (x.id != y.id ||
          x.title != y.title ||
          x.isPinned != y.isPinned ||
          x.updatedAtMs != y.updatedAtMs) {
        return false;
      }
    }
    return true;
  }

  bool isThreadArchived(String threadId) =>
      archivedThreadIds.contains(threadId);

  void setThreadSnippet(String threadId, String raw) {
    if (threadId.isEmpty) return;
    final clean = raw.replaceAll(_kWhitespaceRe, ' ').trim();
    if (clean.isEmpty) return;
    final clipped = clean.length > 160 ? clean.substring(0, 160) : clean;
    if (threadSnippets[threadId] == clipped) return;
    threadSnippets[threadId] = clipped;
    snippetsRevision++;
  }

  EngineThread? _activeThread;
  EngineThread? get activeThread => _activeThread;
  set activeThread(EngineThread? value) {
    final prev = _activeThread;
    _activeThread = value;
    if (prev?.id != value?.id ||
        prev?.title != value?.title ||
        prev?.isPinned != value?.isPinned) {
      bumpSidebarListRevision();
    }
  }

  List<EngineTodoItemRecord> activeTodos = const <EngineTodoItemRecord>[];
  EngineRenderProjection _renderProjection = EngineRenderProjection.empty;
  EngineRenderProjection get renderProjection {
    final proj = _renderProjection;
    if (proj.threadId.isEmpty) return proj;
    return proj.threadId == activeThread?.id
        ? proj
        : EngineRenderProjection.empty;
  }

  set renderProjection(EngineRenderProjection proj) {
    if (proj.threadId.isEmpty && proj.rows.isEmpty) {
      _renderProjection = EngineRenderProjection.empty;
      clearTransientCaches();
      return;
    }
    if (activeThread?.id != proj.threadId ||
        identical(_renderProjection, proj)) {
      return;
    }
    _renderProjection = proj;
    _visibleNodesCacheFor = null;
  }

  void clearTransientCaches() {
    _visibleNodesCacheFor = null;
    _visibleNodesCache = const <EngineNode>[];
    _loadedSpendFor = null;
    _loadedSpendMicros = 0;
    _dagProjection = null;
  }

  EngineRenderProjection? _visibleNodesCacheFor;
  List<EngineNode> _visibleNodesCache = const <EngineNode>[];
  EngineRenderProjection? _loadedSpendFor;
  int _loadedSpendMicros = 0;
  ThreadDagProjection? _dagProjection;
  int _dagProjectionSig = 0;

  String? renderProjectionKey;
  int renderProjectionSeq = 0;
  int activeWindowLimit = ThreadStore.kFeedPage;
  String? unfoldedThreadId;
  final Map<String, EngineUnfoldBranchResult> unfoldedBranches =
      <String, EngineUnfoldBranchResult>{};
  final Set<String> unfoldingBranchKeys = <String>{};
  bool loadingEarlierNodes = false;

  bool get hasEarlierNodes => renderProjection.hasEarlier;
  String? get oldestLoadedNodeId =>
      renderProjection.oldestNodeId ??
      renderProjection.rows.firstOrNull?.nodeId;

  void resetUnfoldedBranches([String? threadId]) {
    unfoldedThreadId = threadId;
    unfoldedBranches.clear();
    unfoldingBranchKeys.clear();
    comparingBranchParents.clear();
    compareBaseIndex.clear();
    compareSiblingIndex.clear();
    compareViewMode.clear();
    compareHydrationError.clear();
    compareSiblingsByParent.clear();
    compareDescendantsById.clear();
    compareFramesByParent.clear();
    lastJumpedPromptNodeId = null;
    _dagProjection = null;
  }

  final Set<String> comparingBranchParents = <String>{};
  final Map<String, int> compareBaseIndex = <String, int>{};
  final Map<String, int> compareSiblingIndex = <String, int>{};
  final Map<String, String> compareViewMode = <String, String>{};
  final Map<String, String> compareHydrationError = <String, String>{};
  final Map<String, List<EngineNode>> compareSiblingsByParent =
      <String, List<EngineNode>>{};
  final Map<String, int> compareDescendantsById = <String, int>{};
  final Map<String, (int, BranchCompareFrame)> compareFramesByParent =
      <String, (int, BranchCompareFrame)>{};
  String? lastJumpedPromptNodeId;

  Map<String, EngineNode> get unfoldedNodesById => <String, EngineNode>{
    for (final res in unfoldedBranches.values)
      for (final n in res.nodes) n.id: n,
  };
  int? partialThreadSpendMicros;

  final Map<String, int> selectedChildIndex = {};
  int branchSelectionVersion = 0;
  int lastProjectedBranchVersion = -1;

  final Set<String> manuallyRenamedThreads = {};

  final ThreadTransitionCoordinator transitions = ThreadTransitionCoordinator();
  int threadExtrasVersion = 0;

  final ValueNotifier<({String threadId, int rev})> threadLiveRevision =
      ValueNotifier<({String threadId, int rev})>((threadId: '', rev: 0));
  int _liveRevSeq = 0;

  void bumpThreadRevision(String threadId) {
    if (_disposed || threadId.isEmpty) return;
    threadLiveRevision.value = (threadId: threadId, rev: ++_liveRevSeq);
  }

  void syncActiveThreadFromList() {
    final activeId = _activeThread?.id;
    if (activeId == null) return;
    final refreshed = findThread(activeId);
    if (refreshed != null) _activeThread = refreshed;
  }

  EngineThread? findThread(String threadId) =>
      threads.where((t) => t.id == threadId).firstOrNull;

  void upsertThread(EngineThread updated, {bool reorder = false}) {
    if (_activeThread?.id == updated.id) _activeThread = updated;
    final idx = threads.indexWhere((t) => t.id == updated.id);
    final next = idx >= 0
        ? (List<EngineThread>.of(threads)..[idx] = updated)
        : <EngineThread>[...threads, updated];
    if (reorder) next.sort(ThreadStore.compareThreads);
    threads = next.toList(growable: false);
    if (idx < 0 && totalThreadCount < threads.length) {
      totalThreadCount = threads.length;
    }
  }

  String restoredDraft = '';
  int draftEpoch = 0;
  ({int epoch, String text})? draftInsert;
  Timer? draftDebounce;
  ({String threadId, String text})? pendingDraft;
  final ValueNotifier<bool> draftSavedState = ValueNotifier<bool>(false);
  final ValueNotifier<EngineContextBreakdown> contextBreakdown =
      ValueNotifier<EngineContextBreakdown>(EngineContextBreakdown.empty);
  String? contextUsageKey;
  int contextUsageSeq = 0;

  final ValueNotifier<String?> revealRequest = ValueNotifier<String?>(null);
  final SearchNotifier search = SearchNotifier();
  int searchSeq = 0;

  String? quotedExcerpt, pinnedContextNodeId;
  String replyPrefill = '';
  Set<String> pinnedNodeIds = <String>{};
  List<EngineNode> pinnedNodesCache = const [];
  EngineThreadSummary? activeThreadSummary;
  List<EngineTreeOutlineNode> treeOutline = const [];
  int? activeChatSpendLimitMicros;
  Map<String, String> toolPermissions = <String, String>{};
  Map<String, List<String>> shellPrefixAllowlist = <String, List<String>>{};
  List<EngineCheckpoint> checkpoints = const <EngineCheckpoint>[];
  List<EngineGroundingSource> threadGrounding = const <EngineGroundingSource>[];
  Map<String, List<EngineGroundingSource>> groundingByNode =
      const <String, List<EngineGroundingSource>>{};

  String workspaceRootPath = '';
  List<(String, bool)> workspaceEntries = const <(String, bool)>[];
  String? workspaceEntriesRoot;
  Future<void>? workspaceEntriesLoading;
  int workspaceEntryLoads = 0;
  EngineWorkspaceHooksStatus? workspaceHooks;
  List<String> workspaceFolders = const <String>[];
  String activeGitBranch = '', branchRoot = '';

  EngineInspectedRequest? inspectedRequest;
  String? inspectedRequestError;

  bool _disposed = false;

  void notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    draftDebounce?.cancel();
    sidebarListRevision.dispose();
    threadLiveRevision.dispose();
    revealRequest.dispose();
    search.dispose();
    contextBreakdown.dispose();
    draftSavedState.dispose();
    super.dispose();
  }
}

/// Standalone store for threads, Rust-projected transcript rows, windowed paging,
/// open tabs, drafts, search, workspace context, grounding, and pins.
class ThreadStore extends _ThreadStoreState with _ThreadStoreProjection {
  ThreadStore({required super.defaultThreadTitle});

  static const Duration searchDebounce = Duration(milliseconds: 150);
  static const int kFeedPage = 60;
  static const int kInitialNodesPageSize = 24;
  static const int kBootThreadsPageSize = 20;
  static const String kArchivedThreadsKvKey = 'sidebar.archived_thread_ids';
  static const int kThreadsPageSize = 40;

  /// Canonical sidebar ordering matching SQLite `ORDER BY is_pinned DESC, updated_at_ms DESC`.
  static int compareThreads(EngineThread a, EngineThread b) =>
      a.isPinned != b.isPinned
      ? (a.isPinned ? -1 : 1)
      : b.updatedAtMs.compareTo(a.updatedAtMs);
}
