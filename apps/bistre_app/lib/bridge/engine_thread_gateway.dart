import 'dart:typed_data';

import 'engine_harness_records.dart';
import 'engine_records.dart';
import 'engine_render_projection.dart';
import 'engine_thread_snapshot.dart';

/// Threads, DAG nodes, windowed paging, turns, drafts, FTS5 search, compaction,
/// pins, grounding, checkpoints, goals, workspace hooks, and chat export (`ThreadStore`).
abstract interface class EngineThreadGateway {
  Future<EngineThread> createThread(
    String title,
    String mode, {
    String? topic,
    String? assistantId,
    String? projectId,
  });
  Future<EngineThread> updateThread({
    required String threadId,
    String? title,
    bool? isPinned,
    String? topic,
    String? mode,
    String? assistantId,
    String? providerIdOverride,
    bool clearProviderOverride = false,
    String? modelIdOverride,
    bool clearModelOverride = false,
    String? systemPromptOverride,
    bool clearSystemPromptOverride = false,
    int? temperatureMilli,
    bool clearTemperature = false,
    int? maxOutputTokens,
    bool clearMaxOutputTokens = false,
    int? topPMilli,
    bool clearTopP = false,
  });
  Future<void> deleteThread(String threadId);
  Future<int> setThreadsPinnedBatch(List<String> threadIds, bool isPinned);
  Future<int> deleteThreadsBatch(List<String> threadIds);
  Future<List<EngineThread>> listThreads();
  Future<List<EngineThread>> listThreadsPage({
    required int limit,
    required int offset,
  }) async {
    final all = await listThreads();
    if (offset >= all.length || limit <= 0) return const <EngineThread>[];
    final end = offset + limit;
    return all.sublist(offset, end > all.length ? all.length : end);
  }

  Future<EngineNode> appendNode({
    required String threadId,
    String? parentId,
    required String role,
    required String content,
  });
  Future<List<EngineNode>> listNodes(String threadId);
  Future<EngineRenderProjection> getThreadRenderProjection(
    EngineRenderProjectionRequest request,
  );
  Future<EngineThreadSnapshot> loadThreadSnapshot(
    EngineThreadSnapshotRequest request,
  );
  Future<EngineUnfoldBranchResult> unfoldBranch(
    EngineUnfoldBranchRequest request,
  );
  Future<List<EngineNode>> listNodesWindow({
    required String threadId,
    String? beforeNodeId,
    required int limit,
  });
  Future<List<EngineNode>> listNodesWindowAround({
    required String threadId,
    required String anchorNodeId,
    int before = 30,
    int after = 30,
  });
  Future<EngineThreadSummary> listThreadSummary(String threadId);
  Future<List<EngineNode>> listPinnedNodes(String threadId);
  Future<List<EngineTreeOutlineNode>> listTreeOutline(String threadId);
  Future<int> getThreadSpendMicros(String threadId);
  Future<int> threadHistoryRev(String threadId);
  Future<EngineNode> sendAndStreamReply({
    required String threadId,
    String? parentId,
    required String userContent,
  });
  Future<EngineNode> sendAndStreamReplyWithAttachments({
    required String threadId,
    String? parentId,
    required String userContent,
    required List<EngineAttachmentInput> attachments,
  });
  Future<EngineNode> sendAndStreamReplyWithContext({
    required String threadId,
    String? parentId,
    required String userContent,
    List<EngineAttachmentInput> attachments = const <EngineAttachmentInput>[],
    required List<EngineResolvedContextItem> contextItems,
  });
  Future<String> continueTurn({
    required String threadId,
    required String assistantNodeId,
  });
  Future<String> regenerateReply({
    required String threadId,
    required String userNodeId,
  });
  Future<String> regenerateReplyGuided({
    required String threadId,
    required String userNodeId,
    required String guidance,
    String? providerId,
    String? modelId,
  });
  Future<EngineNode> editUserNodeAndStream({
    required String threadId,
    required String nodeId,
    required String newContent,
  });
  Future<EngineNode> editReply({
    required String threadId,
    required String nodeId,
    required String content,
  });
  Future<void> deleteNode({required String threadId, required String nodeId});
  Future<EngineThread> forkThread({
    required String threadId,
    required String nodeId,
  });
  Future<List<String>> setNodeExcluded({
    required String threadId,
    required String nodeId,
    required bool excluded,
  });
  Future<List<String>> listExcludedNodes(String threadId);
  Future<String> askSideQuestion({
    required String threadId,
    required String question,
  });
  Future<EngineThreadGoal?> getThreadGoal(String threadId);
  Future<EngineRawExchange?> rawExchange(String requestId);
  Future<String> draftNextMessage({
    required String threadId,
    required String note,
  });
  Future<bool> cancelActiveRun(String threadId);
  Future<bool> retryRunNow(String threadId);
  Future<void> saveDraft(String threadId, String text);
  Future<String?> loadDraft(String threadId);
  Future<List<EngineSearchHit>> searchNodes(
    String query, {
    String? threadId,
    int limit = 20,
    String? workspaceId,
    String? role,
    int? createdAfterMs,
    int? createdBeforeMs,
  });
  Future<EngineContextBreakdown> contextBreakdown(
    String threadId,
    String leafNodeId, {
    String draft = '',
  });
  Future<EnginePruneThreadContextResult> pruneThreadContext({
    required String threadId,
    int keepRecentTurns = 4,
    int? targetTokens,
  });
  Future<void> allowUnpricedOnce(String threadId);
  Future<EngineWorkspaceHooksStatus?> workspaceHooksStatus(
    String workspaceRoot,
  );
  Future<void> approveWorkspaceHooks(String workspaceRoot, String digest);
  Future<List<EngineGroundingSource>> listThreadGrounding(String threadId);
  Future<EngineResolveContextResponse> resolveContextMentions(
    String threadId,
    List<EngineContextMentionRequest> mentions,
  );
  Future<List<EngineTodoItemRecord>> listTodosForBranch(
    String threadId, {
    String? headNodeId,
  });
  Future<EngineTodoItemRecord> createTodo({
    required String threadId,
    required String title,
    String details = '',
    String status = 'pending',
    int priority = 0,
    int? position,
    String? createdAtNodeId,
    String? completedAtNodeId,
    List<EngineTodoProofLink> proofLinks = const <EngineTodoProofLink>[],
  });
  Future<EngineTodoItemRecord> updateTodo(
    String id, {
    String? title,
    String? details,
    String? status,
    int? priority,
    int? position,
    String? completedAtNodeId,
    List<EngineTodoProofLink>? proofLinks,
  });
  Future<bool> deleteTodo(String id);
  Future<String> rewindCheckpoint({
    required String workspaceRoot,
    required String checkpointId,
  });
  Future<List<EngineCheckpoint>> listCheckpoints(
    String threadId, {
    int limit = 50,
  });
  Future<Uint8List?> getCheckpointBlob(String checkpointId);
  Future<String?> setContextStartPin({
    required String threadId,
    String? nodeId,
  });
  Future<String?> getContextStartPin(String threadId);
  Future<EngineThread> generateThreadTitle(String threadId);
  Future<EngineNode> translateNode({
    required String threadId,
    required String nodeId,
    String? targetLanguage,
  });
  Future<EngineInspectedRequest> inspectNextRequest({
    required String threadId,
    required String draft,
  });
  Future<String> exportThread({
    required String threadId,
    required String format,
    String? branchScope,
    bool? includeThinking,
    bool? includeTools,
  });
  Future<int> importThreadsJson(String rawJson);
  Future<int> exportChatsZip(String destPath);
  Future<int> importChatsZip(String srcPath);
}
