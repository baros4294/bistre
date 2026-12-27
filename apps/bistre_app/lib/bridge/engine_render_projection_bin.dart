part of 'engine_render_projection.dart';

String _readRowKind(BinReader r) => switch (r.readU8()) {
  0 => 'user_message',
  1 => 'assistant_turn',
  2 => 'tool_activity_group',
  3 => 'compaction_summary',
  4 => 'branch_fold_banner',
  5 => 'ask_user_prompt',
  6 => 'plan_approval',
  7 => 'goal_check_note',
  8 => 'background_task_wakeup',
  9 => 'streaming_turn',
  _ => 'unknown',
};

String _readRowRole(BinReader r) => switch (r.readU8()) {
  0 => 'user',
  1 => 'assistant',
  2 => 'tool',
  3 => 'system',
  4 => 'branch_fold',
  _ => 'unknown',
};

String _readRowAction(BinReader r) => switch (r.readU8()) {
  0 => 'copy',
  1 => 'edit',
  2 => 'regenerate',
  3 => 'continue',
  4 => 'delete',
  5 => 'branch_switch',
  6 => 'pin_context',
  7 => 'pin_reply',
  8 => 'toggle_exclude',
  9 => 'unfold_branch',
  10 => 'approve_plan',
  11 => 'revise_plan',
  12 => 'answer_question',
  13 => 'copy_plain',
  14 => 'reply',
  15 => 'translate',
  16 => 'save_skill',
  17 => 'branch_new_chat',
  18 => 'inspect_turn',
  19 => 'speak',
  20 => 'regenerate_with_model',
  _ => 'unknown',
};

String _readStepKind(BinReader r) => switch (r.readU8()) {
  0 => 'thought',
  1 => 'tool_call',
  _ => 'unknown',
};

String _readMentionKind(BinReader r) => switch (r.readU8()) {
  0 => 'file',
  1 => 'diff',
  2 => 'memory',
  3 => 'thread',
  4 => 'mcp',
  _ => 'unknown',
};

List<EngineNodeAttachment> _readAttachments(BinReader r) {
  final n = r.readLen();
  if (n == 0) return const <EngineNodeAttachment>[];
  return List<EngineNodeAttachment>.generate(n, (_) {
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
  }, growable: false);
}

List<EngineContextChip> _readChips(BinReader r) {
  final n = r.readLen();
  if (n == 0) return const <EngineContextChip>[];
  return List<EngineContextChip>.generate(
    n,
    (_) => EngineContextChip(
      kind: _readMentionKind(r),
      target: r.readString(),
      label: r.readString(),
      truncated: r.readBool(),
    ),
    growable: false,
  );
}

List<EngineRenderStep> _readSteps(BinReader r) {
  final n = r.readLen();
  if (n == 0) return const <EngineRenderStep>[];
  return List<EngineRenderStep>.generate(
    n,
    (_) => EngineRenderStep(
      id: r.readString(),
      kind: _readStepKind(r),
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
    ),
    growable: false,
  );
}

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
      totalElapsedMs: 0,
      totalDecodeMs: 0,
      totalDecodeTokens: 0,
      totalDecodeTokensNet: false,
      totalOutputChunks: 0,
      firstTokenMs: 0,
      firstVisibleMs: 0,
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
  final kind = _readRowKind(r);
  final nodeId = r.readOptString();
  final parentId = r.readOptString();
  final nodeIndex = r.readOptU32();
  final coveredNodeIds = r.readStrings();
  final role = _readRowRole(r);
  final createdAtMs = r.readI64();
  final title = r.readOptString();
  final body = r.readString();
  final contextChips = _readChips(r);
  final attachments = _readAttachments(r);
  final providerMetaJson = r.readOptString();
  final actionLen = r.readLen();
  final actions = actionLen == 0
      ? const <String>[]
      : List<String>.generate(
          actionLen,
          (_) => _readRowAction(r),
          growable: false,
        );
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
  final displayFrameBin = (flags & (1 << 5)) != 0 ? r.readBytes() : null;
  return EngineRenderRow(
    key: key,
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
  );
}

EngineRenderProjection _decodeRenderProjectionBin(Uint8List bytes) {
  final r = BinReader(bytes);
  r.expectVersion(_kRenderBinVersion);
  final schemaVersion = r.readU32();
  final threadId = r.readString();
  final rowLen = r.readLen();
  final rows = rowLen == 0
      ? const <EngineRenderRow>[]
      : List<EngineRenderRow>.generate(
          rowLen,
          (_) => _readRow(r),
          growable: false,
        );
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
  final rowLen = r.readLen();
  final rows = rowLen == 0
      ? const <EngineRenderRow>[]
      : List<EngineRenderRow>.generate(
          rowLen,
          (_) => _readRow(r),
          growable: false,
        );
  r.finish();
  return EngineUnfoldBranchResult(
    threadId: threadId,
    foldedBranchHead: foldedBranchHead,
    foldNodeId: foldNodeId,
    nodes: nodes,
    rows: rows,
  );
}
