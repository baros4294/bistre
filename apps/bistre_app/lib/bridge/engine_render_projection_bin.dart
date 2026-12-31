part of 'engine_render_projection.dart';

const List<String> _kRowKinds = <String>[
  'user_message',
  'assistant_turn',
  'tool_activity_group',
  'compaction_summary',
  'branch_fold_banner',
  'ask_user_prompt',
  'plan_approval',
  'goal_check_note',
  'background_task_wakeup',
  'streaming_turn',
];
const List<String> _kRowRoles = <String>[
  'user',
  'assistant',
  'tool',
  'system',
  'branch_fold',
];
const List<String> _kRowActions = <String>[
  'copy',
  'edit',
  'regenerate',
  'continue',
  'delete',
  'branch_switch',
  'pin_context',
  'pin_reply',
  'toggle_exclude',
  'unfold_branch',
  'approve_plan',
  'revise_plan',
  'answer_question',
  'copy_plain',
  'reply',
  'translate',
  'save_skill',
  'branch_new_chat',
  'inspect_turn',
  'speak',
  'regenerate_with_model',
];
const List<String> _kStepKinds = <String>['thought', 'tool_call'];

String _readRowAction(BinReader r) => r.readTagOr(_kRowActions, 'unknown');

EngineNodeAttachment _readRenderAttachment(BinReader r) {
  r.readString(); // id
  final name = r.readString();
  final mimeType = r.readString();
  final blobRelPath = r.readString();
  final sizeBytes = r.readU64();
  r.readString(); // blake3_hex
  return EngineNodeAttachment(
    name: name,
    mimeType: mimeType,
    sizeBytes: sizeBytes,
    blobRelPath: blobRelPath,
  );
}

List<EngineNodeAttachment> _readAttachments(BinReader r) =>
    r.readList(_readRenderAttachment);

EngineRenderStep _readStep(BinReader r) => EngineRenderStep(
  id: r.readString(),
  kind: r.readTagOr(_kStepKinds, 'unknown'),
  index: r.readU32(),
  toolName: r.readString(),
  summary: r.readString(),
  status: r.readString(),
  text: r.readString(),
  argumentsJson: r.readString(),
  riskTier: r.readString(),
  diffText: r.readOptString(),
  checkpointId: r.readOptString(),
  durationMs: r.readU64(),
  hasSignature: r.readBool(),
  attachments: _readAttachments(r),
);

List<EngineRenderStep> _readSteps(BinReader r) => r.readList(_readStep);

EngineRenderTurn _readTurn(BinReader r) {
  final steps = _readSteps(r);
  final totalDurationMs = r.readU64();
  final toolCount = r.readU32();
  final hasSignature = r.readBool();
  final TurnUsageSummary? usage = switch (r.readU8()) {
    0 => null,
    1 => TurnUsageSummary(
      requestCount: r.readU32(),
      totalInputTokens: r.readU64(),
      totalOutputTokens: r.readU64(),
      totalCachedInputTokens: r.readU64(),
      totalCacheCreationInputTokens: r.readU64(),
      totalReasoningTokens: r.readU64(),
      totalCostMicros: r.readI64(),
      allCostsKnown: r.readBool(),
      anyEstimated: r.readBool(),
      totalElapsedMs: r.readU64(),
      totalDecodeMs: r.readU64(),
      totalDecodeTokens: r.readU64(),
      totalDecodeTokensNet: r.readBool(),
      totalOutputChunks: r.readU64(),
      firstTokenMs: r.readU64(),
      firstVisibleMs: r.readU64(),
    ),
    _ => throw const FormatException('render_turn_usage_tag'),
  };
  return EngineRenderTurn(
    steps: steps,
    totalDurationMs: totalDurationMs,
    toolCount: toolCount,
    hasSignature: hasSignature,
    turnUsage: usage,
  );
}

EngineRenderRowStyle _readStyle(int bits) => EngineRenderRowStyle(
  isExcluded: (bits & (1 << 0)) != 0,
  isPinnedContextStart: (bits & (1 << 1)) != 0,
  isPinnedReply: (bits & (1 << 2)) != 0,
  isIncomplete: (bits & (1 << 3)) != 0,
  isTruncated: (bits & (1 << 4)) != 0,
  showBottomDivider: (bits & (1 << 5)) != 0,
  canAct: (bits & (1 << 6)) != 0,
);

EngineRenderRow _readRow(BinReader r) {
  final key = r.readString();
  final slotKey = r.readString();
  final kind = r.readTagOr(_kRowKinds, 'unknown');
  final nodeId = r.readOptString();
  final parentId = r.readOptString();
  final nodeIndex = r.readOptU32();
  final coveredNodeIds = r.readStrings();
  final role = r.readTagOr(_kRowRoles, 'unknown');
  final createdAtMs = r.readI64();
  final title = r.readOptString();
  final body = r.readString();
  final contextChips = readContextChipsBin(r);
  final attachments = _readAttachments(r);
  final providerMetaJson = r.readOptString();
  final actions = r.readList(_readRowAction);
  final style = _readStyle(r.readU8());
  final flags = r.readU8();
  final branchPager = (flags & (1 << 0)) != 0
      ? EngineRenderBranchPager(
          parentKey: r.readString(),
          index: r.readU32(),
          total: r.readU32(),
          siblingIds: r.readStrings(),
        )
      : null;
  final turn = (flags & (1 << 1)) != 0 ? _readTurn(r) : null;
  String? askQuestion;
  var askOptions = const <String>[];
  if ((flags & (1 << 2)) != 0) {
    askQuestion = r.readString();
    askOptions = r.readStrings();
  }
  String? planTitle, planSummary;
  if ((flags & (1 << 3)) != 0) {
    planTitle = r.readOptString();
    planSummary = r.readString();
  }
  final branchFold = (flags & (1 << 4)) != 0
      ? EngineRenderBranchFold(
          foldedBranchHead: r.readOptString(),
          foldedCount: r.readU32(),
          summary: r.readString(),
        )
      : null;
  final displayFrameBin = (flags & (1 << 5)) != 0 ? r.readBytesCopy() : null;
  final contentHash = r.readU64();
  return EngineRenderRow(
    key: key,
    slotKey: slotKey,
    kind: kind,
    nodeId: nodeId,
    parentId: parentId,
    nodeIndex: nodeIndex,
    coveredNodeIds: coveredNodeIds,
    role: role,
    createdAtMs: createdAtMs,
    title: title,
    body: body,
    contextChips: contextChips,
    attachments: attachments,
    providerMetaJson: providerMetaJson,
    actions: actions,
    style: style,
    branchPager: branchPager,
    turn: turn,
    askQuestion: askQuestion,
    askOptions: askOptions,
    planTitle: planTitle,
    planSummary: planSummary,
    branchFold: branchFold,
    displayFrameBin: displayFrameBin,
    contentHash: contentHash,
  );
}

EngineRenderProjection _decodeRenderProjectionBin(Uint8List bytes) {
  final r = BinReader(bytes);
  r.expectVersion(_kRenderBinVersion);
  final schemaVersion = r.readU32();
  final threadId = r.readString();
  final rows = r.readList(_readRow);
  final visibleNodeCount = r.readU32();
  final navTurnCount = r.readU32();
  final committedIds = r.readStrings();
  final trailingLiveSteps = _readSteps(r);
  final trailingDurationMs = r.readU64();
  final trailingHasSignature = r.readBool();
  final hasEarlier = r.readBool();
  final oldestNodeId = r.readOptString();
  r.finish();
  return EngineRenderProjection(
    schemaVersion: schemaVersion,
    threadId: threadId,
    rows: rows,
    visibleNodeCount: visibleNodeCount,
    navTurnCount: navTurnCount,
    committedToolCallIds: committedIds.toSet(),
    trailingLiveSteps: trailingLiveSteps,
    trailingDurationMs: trailingDurationMs,
    trailingHasSignature: trailingHasSignature,
    hasEarlier: hasEarlier,
    oldestNodeId: oldestNodeId,
  );
}

EngineUnfoldBranchResult _decodeUnfoldBranchBin(Uint8List bytes) {
  final r = BinReader(bytes);
  r.expectVersion(_kRenderBinVersion);
  final threadId = r.readString();
  final foldedBranchHead = r.readString();
  final foldNodeId = r.readOptString();
  final nodes = readProjectedNodes(r);
  final rows = r.readList(_readRow);
  r.finish();
  return EngineUnfoldBranchResult(
    threadId: threadId,
    foldedBranchHead: foldedBranchHead,
    foldNodeId: foldNodeId,
    nodes: nodes,
    rows: rows,
  );
}
