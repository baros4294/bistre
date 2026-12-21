import 'dart:convert';

import 'package:bistre_app/bridge/bistre_engine.dart';

import 'recording_stub_gateway.dart';

/// Search and lightweight thread-query stub helpers shared by [dispatchStubDefault].
List<EngineSearchHit> stubSearchNodes(RecordingStubGateway gw, StubCall c) {
  final q = (c.arg(0)! as String).trim().toLowerCase();
  if (q.isEmpty) return const <EngineSearchHit>[];
  final m = c.named;
  final threads = {for (final t in gw.threads) t.id: t};
  final after = m['createdAfterMs'] as int?,
      before = m['createdBeforeMs'] as int?;
  return [
    for (final n in gw.nodes)
      if ((m['threadId'] == null || n.threadId == m['threadId']) &&
          (m['workspaceId'] == null ||
              (threads[n.threadId]?.workspaceId ?? '') == m['workspaceId']) &&
          (m['role'] == null || n.role == m['role']) &&
          (after == null || n.createdAtMs >= after) &&
          (before == null || n.createdAtMs <= before) &&
          n.content.toLowerCase().contains(q))
        EngineSearchHit(
          nodeId: n.id,
          threadId: n.threadId,
          threadTitle: threads[n.threadId]?.title ?? '',
          workspaceId: threads[n.threadId]?.workspaceId ?? '',
          role: n.role,
          snippet: n.content,
          createdAtMs: n.createdAtMs,
        ),
  ].take((m['limit'] as int?) ?? 20).toList();
}

List<EngineNode> stubWindowAround(
  List<EngineNode> nodes,
  String anchorId,
  int before,
  int after,
) {
  final idx = nodes.indexWhere((n) => n.id == anchorId);
  if (idx < 0) return const <EngineNode>[];
  return nodes.sublist(
    (idx - before).clamp(0, nodes.length),
    (idx + after + 1).clamp(0, nodes.length),
  );
}

List<EngineNode> stubPinnedNodes(RecordingStubGateway gw, String threadId) {
  final raw = gw.kvMeta['thread_pinned_nodes:$threadId'];
  if (raw == null || raw.trim().isEmpty) return const <EngineNode>[];
  final decoded = jsonDecode(raw);
  if (decoded is! List<Object?>) return const <EngineNode>[];
  final ids = decoded.whereType<String>().where((s) => s.isNotEmpty).toSet();
  return gw.nodesOf(threadId).where((n) => ids.contains(n.id)).toList();
}

EngineThreadSummary stubThreadSummary(
  RecordingStubGateway gw,
  String threadId,
) {
  final ns = gw.nodesOf(threadId);
  var user = 0, assistant = 0, totalIn = 0, totalOut = 0, cost = 0;
  for (final n in ns) {
    if (n.role == 'user') user++;
    if (n.role == 'assistant') assistant++;
    if (n.usageMeta case final meta?) {
      totalIn += meta.inputTokens;
      totalOut += meta.outputTokens;
      cost += meta.costMicros;
    }
  }
  return EngineThreadSummary(
    threadId: threadId,
    totalNodes: ns.length,
    userTurns: user,
    assistantTurns: assistant,
    pinnedCount: stubPinnedNodes(gw, threadId).length,
    totalInputTokens: totalIn,
    totalOutputTokens: totalOut,
    settledCostMicros: cost,
    historyRev: ns.length,
  );
}

List<EngineTreeOutlineNode> stubTreeOutline(List<EngineNode> nodes) =>
    <EngineTreeOutlineNode>[
      for (final n in nodes)
        EngineTreeOutlineNode(
          id: n.id,
          parentId: n.parentId,
          role: n.role,
          preview: n.content.length <= 200
              ? n.content
              : n.content.substring(0, 200),
          createdAtMs: n.createdAtMs,
        ),
    ];
