import '../../../bridge/bistre_engine.dart';
import '../../../design/layout/search_highlight_spans.dart';

/// One navigable match inside the active conversation for `Ctrl+F` inline find.
typedef InlineFindMatch = ({
  String nodeId,
  int occurrenceInNode,
  int createdAtMs,
  bool isLoaded,
});

List<InlineFindMatch> buildInlineFindMatches({
  required String query,
  required List<EngineNode> visibleNodes,
  required List<EngineSearchHit> ftsHits,
}) {
  final compiled = compileSearchQuery(query);
  if (compiled == null) return const [];
  final loadedIds = <String>{};
  final nodeMatches = <(String, int, int, bool, int?)>[];
  for (var i = 0; i < visibleNodes.length; i++) {
    final node = visibleNodes[i];
    loadedIds.add(node.id);
    if (node.role.startsWith('tool')) continue;
    final count = countCompiledSearchMatches(node.content, compiled);
    if (count > 0) nodeMatches.add((node.id, count, node.createdAtMs, true, i));
  }
  final seenUnloaded = <String>{};
  for (final hit in ftsHits) {
    if (!loadedIds.contains(hit.nodeId) && seenUnloaded.add(hit.nodeId)) {
      nodeMatches.add((hit.nodeId, 1, hit.createdAtMs, false, null));
    }
  }
  nodeMatches.sort((a, b) {
    final timeCmp = a.$3.compareTo(b.$3);
    if (timeCmp != 0) return timeCmp;
    if (a.$5 != null && b.$5 != null && a.$5 != b.$5) {
      return a.$5!.compareTo(b.$5!);
    }
    return a.$1.compareTo(b.$1);
  });
  return <InlineFindMatch>[
    for (final (id, count, ts, loaded, _) in nodeMatches)
      for (var occ = 0; occ < count; occ++)
        (nodeId: id, occurrenceInNode: occ, createdAtMs: ts, isLoaded: loaded),
  ];
}

int resolveInlineFindIndex({
  required List<InlineFindMatch> matches,
  String? preferredNodeId,
  int preferredOccurrence = 0,
}) {
  if (matches.isEmpty) return -1;
  if (preferredNodeId == null) return 0;
  final exact = matches.indexWhere(
    (m) =>
        m.nodeId == preferredNodeId &&
        m.occurrenceInNode == preferredOccurrence,
  );
  if (exact >= 0) return exact;
  final same = matches.indexWhere((m) => m.nodeId == preferredNodeId);
  return same >= 0 ? same : 0;
}
