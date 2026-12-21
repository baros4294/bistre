import 'package:flutter/foundation.dart' show immutable;

import '../../../bridge/bistre_engine.dart';
import '../../chat/markdown/search_highlight_spans.dart';

/// One navigable match inside the active conversation for `Ctrl+F` inline find.
@immutable
class InlineFindMatch {
  const InlineFindMatch({
    required this.nodeId,
    required this.occurrenceInNode,
    required this.createdAtMs,
    required this.isLoaded,
  });

  final String nodeId;

  /// 0-based occurrence index inside the node's text (`0` for unloaded FTS5 hits).
  final int occurrenceInNode;
  final int createdAtMs;
  final bool isLoaded;

  @override
  bool operator ==(Object other) =>
      other is InlineFindMatch &&
      other.nodeId == nodeId &&
      other.occurrenceInNode == occurrenceInNode &&
      other.createdAtMs == createdAtMs &&
      other.isLoaded == isLoaded;

  @override
  int get hashCode =>
      Object.hash(nodeId, occurrenceInNode, createdAtMs, isLoaded);
}

/// Builds a chronological list of inline find matches combining:
/// 1. Exact in-memory occurrences across currently loaded [visibleNodes].
/// 2. Unloaded paginated or off-branch FTS5 [ftsHits] from the same thread.
List<InlineFindMatch> buildInlineFindMatches({
  required String query,
  required List<EngineNode> visibleNodes,
  required List<EngineSearchHit> ftsHits,
}) {
  final trimmed = query.trim();
  if (trimmed.isEmpty) return const <InlineFindMatch>[];

  final loadedIds = <String>{};
  final loadedOrder = <String, int>{};
  final matches = <InlineFindMatch>[];

  for (var i = 0; i < visibleNodes.length; i++) {
    final node = visibleNodes[i];
    loadedIds.add(node.id);
    loadedOrder[node.id] = i;
    if (node.role == 'tool' ||
        node.role == 'tool_call' ||
        node.role == 'tool_result') {
      continue;
    }
    final count = countSearchMatches(node.content, trimmed);
    for (var occ = 0; occ < count; occ++) {
      matches.add(
        InlineFindMatch(
          nodeId: node.id,
          occurrenceInNode: occ,
          createdAtMs: node.createdAtMs,
          isLoaded: true,
        ),
      );
    }
  }

  final seenUnloaded = <String>{};
  for (final hit in ftsHits) {
    if (loadedIds.contains(hit.nodeId) || !seenUnloaded.add(hit.nodeId)) {
      continue;
    }
    matches.add(
      InlineFindMatch(
        nodeId: hit.nodeId,
        occurrenceInNode: 0,
        createdAtMs: hit.createdAtMs,
        isLoaded: false,
      ),
    );
  }

  matches.sort((a, b) {
    final timeCmp = a.createdAtMs.compareTo(b.createdAtMs);
    if (timeCmp != 0) return timeCmp;
    final aOrder = loadedOrder[a.nodeId];
    final bOrder = loadedOrder[b.nodeId];
    if (aOrder != null && bOrder != null && aOrder != bOrder) {
      return aOrder.compareTo(bOrder);
    }
    final idCmp = a.nodeId.compareTo(b.nodeId);
    if (idCmp != 0) return idCmp;
    return a.occurrenceInNode.compareTo(b.occurrenceInNode);
  });

  return matches;
}

/// Resolves the best active index into [matches], preserving focus on [preferredNodeId]
/// and [preferredOccurrence] when possible.
int resolveInlineFindIndex({
  required List<InlineFindMatch> matches,
  String? preferredNodeId,
  int preferredOccurrence = 0,
}) {
  if (matches.isEmpty) return -1;
  if (preferredNodeId != null) {
    final exact = matches.indexWhere(
      (m) =>
          m.nodeId == preferredNodeId &&
          m.occurrenceInNode == preferredOccurrence,
    );
    if (exact >= 0) return exact;
    final sameNode = matches.indexWhere((m) => m.nodeId == preferredNodeId);
    if (sameNode >= 0) return sameNode;
  }
  return 0;
}
