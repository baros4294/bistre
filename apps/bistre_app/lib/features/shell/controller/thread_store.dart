import 'dart:async';

import 'package:flutter/foundation.dart' show ChangeNotifier, ValueNotifier;

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';

/// Standalone store for threads, DAG nodes, branch selection cache, windowed paging,
/// open tabs, drafts, search, workspace context, grounding, and pins.
class ThreadStore extends ChangeNotifier {
  ThreadStore({required String defaultThreadTitle})
    : defaultThreadTitle = defaultThreadTitle,
      defaultTitles = <String>{
        defaultThreadTitle,
        'New chat',
        'Cuộc trò chuyện mới',
        'محادثة جديدة',
      };

  static const Duration searchDebounce = Duration(milliseconds: 150);
  static const int kMaxOpenTabs = 8;

  /// How many messages a chat opens with; longer chats load older pages on request.
  static const int kFeedPage = 60;

  String defaultThreadTitle;
  final Set<String> defaultTitles;

  List<EngineThread> threads = const <EngineThread>[];
  EngineThread? activeThread;
  List<EngineNode> nodes = const <EngineNode>[];
  bool hasEarlierNodes = false;
  bool loadingEarlierNodes = false;
  int? partialThreadSpendMicros;

  final Map<String, int> selectedChildIndex = <String, int>{};
  int branchSelectionVersion = 0;
  List<EngineNode>? visibleBranchForNodes;
  int visibleBranchForVersion = -1;
  List<EngineNode> visibleBranchCache = const <EngineNode>[];
  List<EngineNode>? branchIndexFor;
  Map<String, List<EngineNode>> branchIndex =
      const <String, List<EngineNode>>{};
  int branchIndexBuilds = 0;
  Set<String> loadedIds = const <String>{};
  String? newestBranchTopId;

  final List<String> openTabIds = <String>[];
  final Map<String, Timer> pendingThreadDeletes = <String, Timer>{};
  final Set<String> manuallyRenamedThreads = <String>{};

  int threadGeneration = 0;
  String? switchingToThreadId;
  int threadExtrasVersion = 0;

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

  String? quotedExcerpt;
  String replyPrefill = '';
  String? pinnedContextNodeId;
  Set<String> pinnedNodeIds = <String>{};
  int? activeChatSpendLimitMicros;
  Map<String, String> toolPermissions = <String, String>{};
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
  String activeGitBranch = '';
  String branchRoot = '';

  EngineInspectedRequest? inspectedRequest;
  String? inspectedRequestError;

  bool _disposed = false;

  void notify() {
    if (!_disposed) notifyListeners();
  }

  /// Rebuilds the cached parent->children index whenever [nodes] changes identity.
  Map<String, List<EngineNode>> get childrenByParent {
    if (!identical(branchIndexFor, nodes)) {
      loadedIds = <String>{for (final n in nodes) n.id};
      branchIndex = groupNodesByParent(nodes, loadedIds);
      newestBranchTopId = topLoadedAncestor(nodes, nodes.lastOrNull);
      branchIndexFor = nodes;
      branchIndexBuilds++;
    }
    return branchIndex;
  }

  /// A message whose parent is not loaded (an earlier page) groups with the roots.
  String parentKeyOf(EngineNode node) {
    childrenByParent;
    final parent = node.parentId;
    return parent != null && loadedIds.contains(parent) ? parent : '__root__';
  }

  int defaultChildIndex(String parentKey) {
    final siblings = childrenByParent[parentKey] ?? const <EngineNode>[];
    if (parentKey != '__root__' || !hasEarlierNodes) return siblings.length - 1;
    childrenByParent;
    final at = siblings.indexWhere((n) => n.id == newestBranchTopId);
    return at < 0 ? siblings.length - 1 : at;
  }

  static Map<String, List<EngineNode>> groupNodesByParent(
    List<EngineNode> allNodes,
    Set<String> loaded,
  ) {
    final map = <String, List<EngineNode>>{};
    for (final node in allNodes) {
      final parent = node.parentId;
      final key = parent != null && loaded.contains(parent)
          ? parent
          : '__root__';
      map.putIfAbsent(key, () => <EngineNode>[]).add(node);
    }
    return map;
  }

  static String? topLoadedAncestor(
    List<EngineNode> allNodes,
    EngineNode? node,
  ) {
    if (node == null) return null;
    final byId = <String, EngineNode>{for (final n in allNodes) n.id: n};
    var current = node;
    for (var i = 0; i < allNodes.length; i++) {
      final parent = byId[current.parentId];
      if (parent == null) break;
      current = parent;
    }
    return current.id;
  }

  @override
  void dispose() {
    _disposed = true;
    draftDebounce?.cancel();
    revealRequest.dispose();
    search.dispose();
    contextBreakdown.dispose();
    draftSavedState.dispose();
    super.dispose();
  }
}
