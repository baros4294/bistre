part of 'folio_controller.dart';

mixin _FolioControllerDelegates on FolioControllerBase {
  FolioController get _f => this as FolioController;

  Future<void> selectThread(String threadId) =>
      _f.threadController.selectThread(threadId);
  Future<void> createNewFolio({
    String? title,
    String? assistantId,
    String? projectId,
  }) => _f.threadController.createNewFolio(
    title: title,
    assistantId: assistantId,
    projectId: projectId,
  );
  void restoreSteeringAttachments(List<EngineNodeAttachment> items) =>
      _f.composerDraftController.restoreSteeringAttachments(items);
  Future<void> refreshPrices() => _f.modelCatalogController.refreshPrices();
  Future<void> recordRecentModel(String providerId, String modelId) =>
      _f.modelCatalogController.recordRecentModel(providerId, modelId);
  Future<void> checkForUpdates({
    String? feedUrlOverride,
    bool background = false,
  }) => _f.otaStorageController.checkForUpdates(
    feedUrlOverride: feedUrlOverride,
    background: background,
  );
  Future<int?> fetchModelsForProvider(
    String providerId, {
    bool showErrorToast = false,
  }) => _f.providerCatalogController.fetchModelsForProvider(
    providerId,
    showErrorToast: showErrorToast,
  );
  Future<bool> saveProviderApiKey(String providerId, String rawKey) =>
      _f.providerCatalogController.saveProviderApiKey(providerId, rawKey);
  Future<void> loadAgentWorkspaceConfig() =>
      _f.threadWorkspaceController.loadAgentWorkspaceConfig();
  Future<int> loadThreadKvExtras(
    String threadId,
    int generation, {
    bool notifyOnComplete = true,
  }) => _f.threadBranchController.loadThreadKvExtras(
    threadId,
    generation,
    notifyOnComplete: notifyOnComplete,
  );
  Future<bool> submitPassage(String rawText, {String lane = 'steer'}) =>
      _f.composerDraftController.submitPassage(rawText, lane: lane);
  Future<void> regenerateFromAssistantNode(
    EngineNode assistantNode, {
    String guidance = '',
    String? providerId,
    String? modelId,
  }) => _f.messageMutationController.regenerateFromAssistantNode(
    assistantNode,
    guidance: guidance,
    providerId: providerId,
    modelId: modelId,
  );
  Future<void> updateSearch(
    String query, {
    String? preferredNodeId,
    bool revealMatch = true,
  }) => _f.threadSearchController.updateSearch(
    query,
    preferredNodeId: preferredNodeId,
    revealMatch: revealMatch,
  );
  Future<void> revealNode(String threadId, String nodeId) =>
      _f.threadBranchController.revealNode(threadId, nodeId);
  Future<void> setWorkspaceRootPath(String path) =>
      _f.threadWorkspaceController.setWorkspaceRootPath(path);
  Future<void> setWebSearchEndpoint(String endpoint) =>
      _f.assistantCatalogController.setWebSearchEndpoint(endpoint);
  Future<bool> addMcpServer(EngineMcpServerConfig server) =>
      _f.mcpController.addMcpServer(server);
  Future<bool> setMcpToken(String serverId, String token) =>
      _f.mcpController.setMcpToken(serverId, token);
  void closeAttachmentPreview() =>
      _f.threadTransferController.closeAttachmentPreview();
  void closePinnedPanel() => _f.settingsController.closePinnedPanel();
  void closeTurnDetails() => _f.threadTransferController.closeTurnDetails();
  Future<int> refreshChatFiles({
    bool notifyOnComplete = true,
    int? generation,
  }) => _f.libraryController.refreshChatFiles(
    notifyOnComplete: notifyOnComplete,
    generation: generation,
  );
  Future<void> refreshCheckpoints() =>
      _f.libraryController.refreshCheckpoints();
  Future<int> refreshTodos({bool notifyOnComplete = true, int? generation}) =>
      _f.threadBranchController.refreshTodos(
        notifyOnComplete: notifyOnComplete,
        generation: generation,
      );
  Future<EngineTodoItemRecord?> createTodo(
    String title, {
    String details = '',
    String status = 'pending',
    int priority = 0,
    List<EngineTodoProofLink> proofLinks = const <EngineTodoProofLink>[],
  }) => _f.threadBranchController.createTodo(
    title,
    details: details,
    status: status,
    priority: priority,
    proofLinks: proofLinks,
  );
  Future<EngineTodoItemRecord?> toggleTodoStatus(String todoId) =>
      _f.threadBranchController.toggleTodoStatus(todoId);
  Future<EngineTodoItemRecord?> updateTodo(
    String todoId, {
    String? title,
    String? details,
    String? status,
    int? priority,
    int? position,
    String? completedAtNodeId,
    List<EngineTodoProofLink>? proofLinks,
  }) => _f.threadBranchController.updateTodo(
    todoId,
    title: title,
    details: details,
    status: status,
    priority: priority,
    position: position,
    completedAtNodeId: completedAtNodeId,
    proofLinks: proofLinks,
  );
  Future<bool> deleteTodo(String todoId) =>
      _f.threadBranchController.deleteTodo(todoId);
  Future<void> refreshWorkspaceHooks() =>
      _f.threadWorkspaceController.refreshWorkspaceHooks();
  Future<ProviderAdvancedConfig> loadProviderAdvanced(String providerId) =>
      _f.providerCatalogController.loadProviderAdvanced(providerId);
  EngineResolvedEndpoint resolveProviderEndpoint(
    String dialect,
    String baseUrl,
  ) => _f.providerCatalogController.resolveProviderEndpoint(dialect, baseUrl);
  Future<List<WalletUsageBucket>> walletUsageByPurpose({
    required int sinceUnixMs,
  }) => _f.otaStorageController.walletUsageByPurpose(sinceUnixMs: sinceUnixMs);
  Future<WalletSpendBreakdown> walletSpendBreakdown({
    required int sinceUnixMs,
  }) => _f.otaStorageController.walletSpendBreakdown(sinceUnixMs: sinceUnixMs);
  Future<String?> exportWalletLedger({
    required int sinceUnixMs,
    required String format,
  }) => _f.otaStorageController.exportWalletLedger(
    sinceUnixMs: sinceUnixMs,
    format: format,
  );
  Future<bool> resetVault() => _f.otaStorageController.resetVault();
}
