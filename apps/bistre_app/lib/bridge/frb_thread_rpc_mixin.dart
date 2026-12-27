import 'engine_catalog_rpc.dart';
import 'engine_harness_records.dart';
import 'engine_records.dart';
import 'history_bin.dart';
import 'record_bin.dart';

typedef _J = Map<String, Object?>;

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

  Future<int> moveThreadsToProjectBatch(List<String> ts, String? p) =>
      frbRpcInt('move_threads_to_project_batch', [ts, p]);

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
    [for (final a in attachments) a.toJson()],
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
    [for (final a in attachments) a.toJson()],
    [for (final c in contextItems) c.toJson()],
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

  Future<void> deleteFromNode({
    required String threadId,
    required String nodeId,
  }) => frbRpcJson('delete_from_node', [threadId, nodeId]);

  Future<void> clearThreadMessages(String id) =>
      frbRpcJson('clear_thread_messages', [id]);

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

  Future<EngineThreadGoal?> setThreadGoal({
    required String threadId,
    required String objective,
  }) => frbRpcBin('set_thread_goal', decodeOptGoalBin, [threadId, objective]);

  Future<EngineRawExchange?> rawExchange(String requestId) =>
      frbRpcOpt('raw_exchange', EngineRawExchange.fromJson, [requestId]);

  Future<List<EngineChatFile>> listChatFiles(String threadId) =>
      frbRpcList('list_chat_files', EngineChatFile.fromJson, [threadId]);

  Future<String> draftNextMessage({
    required String threadId,
    required String note,
  }) => frbRpcStr('draft_next_message', [threadId, note]);

  Future<List<EngineNode>> listNodes(String id) => _nodes('list_nodes', [id]);
  Future<void> saveDraft(String id, String text) =>
      frbRpcJson('save_draft', [id, text]);
  Future<String?> loadDraft(String id) async =>
      ((await frbRpcJson('load_draft', [id])) as Map?)?['text'] as String?;

  Future<EngineContextBreakdown> contextBreakdown(
    String threadId,
    String leafNodeId, {
    String draft = '',
  }) => frbRpcObj('context_breakdown', EngineContextBreakdown.fromJson, [
    threadId,
    leafNodeId,
    draft,
  ]);

  Future<EnginePruneThreadContextResult> pruneThreadContext({
    required String threadId,
    int keepRecentTurns = 4,
    int? targetTokens,
  }) => frbRpcObj(
    'prune_thread_context',
    EnginePruneThreadContextResult.fromJson,
    [threadId, keepRecentTurns, targetTokens],
  );

  Future<void> allowUnpricedOnce(String threadId) =>
      frbRpcJson('allow_unpriced_once', [threadId]);

  Future<List<EngineGroundingSource>> listThreadGrounding(String tid) async => [
    for (final r
        in ((await frbRpcJson('list_thread_grounding', [tid]))! as List)
            .whereType<_J>())
      for (final s in (r['sources'] as List? ?? const []).whereType<_J>())
        EngineGroundingSource(
          nodeId: r['node_id'] as String? ?? '',
          url: s['url'] as String? ?? '',
          title: s['title'] as String? ?? '',
          citedText: s['cited_text'] as String?,
        ),
  ];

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
  }) => frbRpcObj('inspect_next_request', EngineInspectedRequest.fromJson, [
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
      frbRpcList('list_unread_done_summary', EngineUnreadDoneEntry.fromJson);

  Future<int> getThreadSpendMicros(String id) =>
      frbRpcInt('thread_spend_micros', [id]);

  Future<int> threadHistoryRev(String id) =>
      frbRpcInt('thread_history_rev', [id]);

  Future<EngineResolveContextResponse> resolveContextMentions(
    String threadId,
    List<EngineContextMentionRequest> mentions,
  ) => frbRpcObj(
    'resolve_context_mentions',
    EngineResolveContextResponse.fromJson,
    [
      threadId,
      [for (final m in mentions) m.toJson()],
    ],
  );

  Future<List<EngineTodoItemRecord>> listTodosForBranch(
    String threadId, {
    String? headNodeId,
  }) => frbRpcBin('list_todos_for_branch', decodeTodosBin, [
    threadId,
    headNodeId,
  ]);
}
