import 'engine_catalog_rpc.dart';
import 'engine_harness_records.dart';
import 'engine_records.dart';
import 'history_bin.dart';
import 'record_bin.dart';

/// Mixin implementing thread, node, messaging, history, grounding, and context RPCs
/// on [FrbBistreEngineGateway].
mixin FrbThreadRpcMixin {
  Future<EngineNode> _node(String m, [List<Object?> p = const []]) =>
      frbRpcBin(m, decodeProjectedNodeBin, p);
  Future<List<EngineNode>> _nodes(String m, [List<Object?> p = const []]) =>
      frbRpcBin(m, decodeProjectedNodesBin, p);
  Future<EngineThread> _thread(String m, [List<Object?> p = const []]) =>
      frbRpcBin(m, decodeThreadBin, p);

  Future<EngineThread> createThread(
    String title,
    String mode, {
    String? topic,
    String? assistantId,
    String? projectId,
  }) => _thread('create_thread', [
    projectId,
    title,
    frbNormalizeMode(mode),
    topic,
    assistantId,
  ]);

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
  }) => _thread('update_thread', [
    threadId,
    frbWithClearables(
      {
        'title': title,
        'is_pinned': isPinned,
        'topic': topic,
        'mode': mode == null ? null : frbNormalizeMode(mode),
        'assistant_id': assistantId,
      },
      [
        ('provider_id_override', clearProviderOverride, providerIdOverride),
        ('model_id_override', clearModelOverride, modelIdOverride),
        (
          'system_prompt_override',
          clearSystemPromptOverride,
          systemPromptOverride,
        ),
        ('temperature_milli', clearTemperature, temperatureMilli),
        ('max_output_tokens', clearMaxOutputTokens, maxOutputTokens),
        ('top_p_milli', clearTopP, topPMilli),
      ],
    ),
  ]);

  Future<void> deleteThread(String id) => frbRpcJson('delete_thread', [id]);
  Future<int> setThreadsPinnedBatch(List<String> ids, bool p) =>
      frbRpcInt('set_threads_pinned_batch', [ids, p]);
  Future<int> deleteThreadsBatch(List<String> ids) =>
      frbRpcInt('delete_threads_batch', [ids]);
  Future<List<EngineThread>> listThreads() =>
      frbRpcBin('list_threads', decodeThreadsBin, [null]);
  Future<List<EngineThread>> listThreadsPage({
    required int limit,
    required int offset,
  }) => frbRpcBin('list_threads_page', decodeThreadsBin, [null, limit, offset]);

  Future<EngineNode> appendNode({
    required String threadId,
    String? parentId,
    required String role,
    required String content,
  }) => _node('append_node', [threadId, parentId, role, content, null]);

  Future<EngineNode> sendAndStreamReply({
    required String threadId,
    String? parentId,
    required String userContent,
  }) => _node('send_and_stream_reply', [threadId, parentId, userContent]);

  Future<String> continueTurn({
    required String threadId,
    required String assistantNodeId,
  }) => frbRpcStr('continue_turn', [threadId, assistantNodeId]);

  Future<EngineNode> sendAndStreamReplyWithAttachments({
    required String threadId,
    String? parentId,
    required String userContent,
    required List<EngineAttachmentInput> attachments,
  }) => _node('send_and_stream_reply_with_attachments', [
    threadId,
    parentId,
    userContent,
    [for (final a in attachments) a.toWireMap()],
  ]);

  Future<EngineNode> sendAndStreamReplyWithContext({
    required String threadId,
    String? parentId,
    required String userContent,
    List<EngineAttachmentInput> attachments = const <EngineAttachmentInput>[],
    required List<EngineResolvedContextItem> contextItems,
  }) => _node('send_and_stream_reply_with_context', [
    threadId,
    parentId,
    userContent,
    [for (final a in attachments) a.toWireMap()],
    [for (final c in contextItems) c.toWireMap()],
  ]);

  Future<String> exportThread({
    required String threadId,
    required String format,
    String? branchScope,
    bool? includeThinking,
    bool? includeTools,
  }) => frbRpcStr('export_thread', [
    threadId,
    format,
    branchScope,
    includeThinking,
    includeTools,
  ]);

  Future<int> importThreadsJson(String rawJson) =>
      frbRpcInt('import_threads_json', [rawJson]);
  Future<int> exportChatsZip(String p) => frbRpcInt('export_chats_zip', [p]);
  Future<int> importChatsZip(String p) => frbRpcInt('import_chats_zip', [p]);

  Future<String> regenerateReply({
    required String threadId,
    required String userNodeId,
  }) => frbRpcStr('regenerate_reply', [threadId, userNodeId]);

  Future<String> regenerateReplyGuided({
    required String threadId,
    required String userNodeId,
    required String guidance,
    String? providerId,
    String? modelId,
  }) => frbRpcStr('regenerate_reply_guided', [
    threadId,
    userNodeId,
    guidance,
    providerId,
    modelId,
  ]);

  Future<EngineNode> editUserNodeAndStream({
    required String threadId,
    required String nodeId,
    required String newContent,
  }) => _node('edit_user_node_and_stream', [threadId, nodeId, newContent]);

  Future<void> deleteNode({required String threadId, required String nodeId}) =>
      frbRpcJson('delete_node', [threadId, nodeId]);

  Future<EngineThread> forkThread({
    required String threadId,
    required String nodeId,
  }) => _thread('fork_thread', [threadId, nodeId]);

  Future<List<String>> setNodeExcluded({
    required String threadId,
    required String nodeId,
    required bool excluded,
  }) => frbRpcStrList('set_node_excluded', [threadId, nodeId, excluded]);

  Future<List<String>> listExcludedNodes(String id) =>
      frbRpcStrList('list_excluded_nodes', [id]);

  Future<EngineNode> editReply({
    required String threadId,
    required String nodeId,
    required String content,
  }) => _node('edit_reply', [threadId, nodeId, content]);

  Future<String> askSideQuestion({
    required String threadId,
    required String question,
  }) => frbRpcStr('ask_side_question', [threadId, question]);

  Future<EngineThreadGoal?> getThreadGoal(String id) =>
      frbRpcBin('get_thread_goal', decodeOptGoalBin, [id]);

  Future<EngineRawExchange?> rawExchange(String requestId) =>
      frbRpcBin('raw_exchange', decodeOptRawExchangeBin, [requestId]);

  Future<List<EngineChatFile>> listChatFiles(String threadId) =>
      frbRpcBin('list_chat_files', decodeChatFilesBin, [threadId]);

  Future<String> draftNextMessage({
    required String threadId,
    required String note,
  }) => frbRpcStr('draft_next_message', [threadId, note]);

  Future<List<EngineNode>> listNodes(String id) => _nodes('list_nodes', [id]);
  Future<void> saveDraft(String id, String text) =>
      frbRpcJson('save_draft', [id, text]);
  Future<String?> loadDraft(String id) =>
      frbRpcBin('load_draft', decodeOptDraftTextBin, [id]);

  Future<EngineContextBreakdown> contextBreakdown(
    String threadId,
    String leafNodeId, {
    String draft = '',
  }) => frbRpcBin('context_breakdown', decodeContextBreakdownBin, [
    threadId,
    leafNodeId,
    draft,
  ]);

  Future<EnginePruneThreadContextResult> pruneThreadContext({
    required String threadId,
    int keepRecentTurns = 4,
    int? targetTokens,
  }) => frbRpcBin('prune_thread_context', decodePruneResultBin, [
    threadId,
    keepRecentTurns,
    targetTokens,
  ]);

  Future<void> allowUnpricedOnce(String threadId) =>
      frbRpcJson('allow_unpriced_once', [threadId]);

  Future<List<EngineGroundingSource>> listThreadGrounding(String tid) =>
      frbRpcBin('list_thread_grounding', decodeThreadGroundingBin, [tid]);

  Future<String?> setContextStartPin({
    required String threadId,
    String? nodeId,
  }) => frbRpcOptStr('set_context_start_pin', [threadId, nodeId]);

  Future<String?> getContextStartPin(String id) =>
      frbRpcOptStr('get_context_start_pin', [id]);

  Future<EngineThread> generateThreadTitle(String id) =>
      _thread('generate_thread_title', [id]);

  Future<EngineNode> translateNode({
    required String threadId,
    required String nodeId,
    String? targetLanguage,
  }) => _node('translate_node', [threadId, nodeId, targetLanguage]);

  Future<EngineInspectedRequest> inspectNextRequest({
    required String threadId,
    required String draft,
  }) => frbRpcBin('inspect_next_request', decodeInspectedRequestBin, [
    threadId,
    draft,
  ]);

  Future<List<EngineNode>> listNodesWindow({
    required String threadId,
    String? beforeNodeId,
    required int limit,
  }) => _nodes('list_nodes_window', [threadId, beforeNodeId, limit]);

  Future<List<EngineNode>> listNodesWindowAround({
    required String threadId,
    required String anchorNodeId,
    int before = 30,
    int after = 30,
  }) => _nodes('list_nodes_window_around', [
    threadId,
    anchorNodeId,
    before,
    after,
  ]);

  Future<EngineThreadSummary> listThreadSummary(String threadId) =>
      frbRpcBin('list_thread_summary', decodeThreadSummaryBin, [threadId]);

  Future<List<EngineNode>> listPinnedNodes(String id) =>
      _nodes('list_pinned_nodes', [id]);

  Future<List<EngineTreeOutlineNode>> listTreeOutline(String id) =>
      frbRpcBin('list_tree_outline', decodeTreeOutlineBin, [id]);

  Future<List<EngineUnreadDoneEntry>> listUnreadDoneSummary() =>
      frbRpcBin('list_unread_done_summary', decodeUnreadDoneEntriesBin);

  Future<int> getThreadSpendMicros(String id) =>
      frbRpcInt('thread_spend_micros', [id]);

  Future<int> threadHistoryRev(String id) =>
      frbRpcInt('thread_history_rev', [id]);

  Future<EngineResolveContextResponse> resolveContextMentions(
    String threadId,
    List<EngineContextMentionRequest> mentions,
  ) => frbRpcBin('resolve_context_mentions', decodeResolveContextResponseBin, [
    threadId,
    [for (final m in mentions) m.toWireMap()],
  ]);

  Future<List<EngineTodoItemRecord>> listTodosForBranch(
    String threadId, {
    String? headNodeId,
  }) => frbRpcBin('list_todos_for_branch', decodeTodosBin, [
    threadId,
    headNodeId,
  ]);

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
  }) async {
    final raw = await frbRpcJson('create_todo', [
      <String, Object?>{
        'thread_id': threadId,
        'title': title,
        'details': details,
        'status': status,
        'priority': priority,
        'position': ?position,
        'created_at_node_id': ?createdAtNodeId,
        'completed_at_node_id': ?completedAtNodeId,
        'proof_links': [for (final link in proofLinks) link.toWireMap()],
      },
    ]);
    return EngineTodoItemRecord.fromJson(
      (raw! as Map<Object?, Object?>).cast<String, Object?>(),
    );
  }

  Future<EngineTodoItemRecord> updateTodo(
    String id, {
    String? title,
    String? details,
    String? status,
    int? priority,
    int? position,
    String? completedAtNodeId,
    List<EngineTodoProofLink>? proofLinks,
  }) async {
    final raw = await frbRpcJson('update_todo', [
      id,
      <String, Object?>{
        'title': ?title,
        'details': ?details,
        'status': ?status,
        'priority': ?priority,
        'position': ?position,
        'completed_at_node_id': ?completedAtNodeId,
        if (proofLinks != null)
          'proof_links': [for (final link in proofLinks) link.toWireMap()],
      },
    ]);
    return EngineTodoItemRecord.fromJson(
      (raw! as Map<Object?, Object?>).cast<String, Object?>(),
    );
  }

  Future<bool> deleteTodo(String id) => frbRpcBool('delete_todo', [id]);
}
