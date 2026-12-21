import 'dart:convert';

import 'package:bistre_app/bridge/bistre_engine.dart';

import 'recording_stub_gateway.dart';

/// Search and lightweight thread-query stub helpers shared by [dispatchStubDefault].
List<EngineSearchHit> stubSearchNodes(RecordingStubGateway gw, StubCall c) {
  final q = (c.arg(0)! as String).trim().toLowerCase();
  if (q.isEmpty) return const <EngineSearchHit>[];
  final tid = c.named['threadId'] as String?;
  final limit = (c.named['limit'] as int?) ?? 20;
  final workspaceId = c.named['workspaceId'] as String?;
  final role = c.named['role'] as String?;
  final createdAfterMs = c.named['createdAfterMs'] as int?;
  final createdBeforeMs = c.named['createdBeforeMs'] as int?;
  final threadsById = <String, EngineThread>{
    for (final t in gw.threads) t.id: t,
  };
  final hits = <EngineSearchHit>[];
  for (final n in gw.nodes) {
    if (tid != null && n.threadId != tid) continue;
    final thread = threadsById[n.threadId];
    final ws = thread?.workspaceId ?? '';
    if (workspaceId != null && ws != workspaceId) continue;
    if (role != null && n.role != role) continue;
    if (createdAfterMs != null && n.createdAtMs < createdAfterMs) continue;
    if (createdBeforeMs != null && n.createdAtMs > createdBeforeMs) continue;
    if (!n.content.toLowerCase().contains(q)) continue;
    hits.add(
      EngineSearchHit(
        nodeId: n.id,
        threadId: n.threadId,
        threadTitle: thread?.title ?? '',
        workspaceId: ws,
        role: n.role,
        snippet: n.content,
        createdAtMs: n.createdAtMs,
      ),
    );
    if (hits.length >= limit) break;
  }
  return hits;
}

List<EngineNode> stubWindowAround(
  List<EngineNode> nodes,
  String anchorId,
  int before,
  int after,
) {
  final idx = nodes.indexWhere((n) => n.id == anchorId);
  if (idx < 0) return const <EngineNode>[];
  final start = (idx - before).clamp(0, nodes.length);
  final end = (idx + after + 1).clamp(0, nodes.length);
  return nodes.sublist(start, end);
}

List<EngineNode> stubPinnedNodes(RecordingStubGateway gw, String threadId) {
  final raw = gw.kvMeta['thread_pinned_nodes:$threadId'];
  if (raw == null || raw.trim().isEmpty) return const <EngineNode>[];
  final decoded = jsonDecode(raw);
  if (decoded is! List<Object?>) return const <EngineNode>[];
  final ids = <String>{
    for (final item in decoded)
      if (item is String && item.isNotEmpty) item,
  };
  return <EngineNode>[
    for (final n in gw.nodesOf(threadId))
      if (ids.contains(n.id)) n,
  ];
}

EngineThreadSummary stubThreadSummary(
  RecordingStubGateway gw,
  String threadId,
) {
  final ns = gw.nodesOf(threadId);
  var userTurns = 0;
  var assistantTurns = 0;
  var totalIn = 0;
  var totalOut = 0;
  var costMicros = 0;
  for (final n in ns) {
    if (n.role == 'user') userTurns++;
    if (n.role == 'assistant') assistantTurns++;
    final meta = n.usageMeta;
    if (meta != null) {
      totalIn += meta.inputTokens;
      totalOut += meta.outputTokens;
      costMicros += meta.costMicros;
    }
  }
  return EngineThreadSummary(
    threadId: threadId,
    totalNodes: ns.length,
    userTurns: userTurns,
    assistantTurns: assistantTurns,
    pinnedCount: stubPinnedNodes(gw, threadId).length,
    totalInputTokens: totalIn,
    totalOutputTokens: totalOut,
    settledCostMicros: costMicros,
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
