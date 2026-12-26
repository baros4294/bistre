import 'dart:convert' show jsonDecode, jsonEncode;

import 'api.dart'
    show
        parseActionTriggerJsonOrNull,
        projectBranchCompareJsonOrNull,
        queryActionStreamJsonOrNull;

typedef _J = Map<String, Object?>;

/// Parsed trigger route returned by Rust `bistre_protocol::parse_action_trigger`.
final class ActionTriggerRoute {
  const ActionTriggerRoute({
    required this.trigger,
    required this.prefix,
    required this.query,
    required this.replaceStart,
    required this.replaceEnd,
  });

  static const ActionTriggerRoute empty = ActionTriggerRoute(
    trigger: 'palette',
    prefix: '',
    query: '',
    replaceStart: 0,
    replaceEnd: 0,
  );

  final String trigger, prefix, query;
  final int replaceStart, replaceEnd;

  factory ActionTriggerRoute.fromJson(_J j) => ActionTriggerRoute(
    trigger: j['trigger'] as String? ?? 'palette',
    prefix: j['prefix'] as String? ?? '',
    query: j['query'] as String? ?? '',
    replaceStart: (j['replace_start'] as num?)?.toInt() ?? 0,
    replaceEnd: (j['replace_end'] as num?)?.toInt() ?? 0,
  );
}

/// Candidate action submitted to the Rust unified action-stream ranker.
final class ActionItemInput {
  const ActionItemInput({
    required this.id,
    required this.trigger,
    required this.source,
    this.token = '',
    required this.label,
    this.description = '',
    this.section = '',
    this.badge = '',
    this.shortcut = '',
    this.keywords = const <String>[],
    this.usageCount = 0,
    this.recencyMs = 0,
    this.isKeyCombo = false,
    this.iconKey = '',
  });

  final String id, trigger, source, token, label, description, section, badge;
  final String shortcut, iconKey;
  final List<String> keywords;
  final int usageCount, recencyMs;
  final bool isKeyCombo;

  _J toJson() => <String, Object?>{
    'id': id,
    'trigger': trigger,
    'source': source,
    'token': token,
    'label': label,
    'description': description,
    'section': section,
    'badge': badge,
    'shortcut': shortcut,
    'keywords': keywords,
    'usage_count': usageCount,
    'recency_ms': recencyMs,
    'is_key_combo': isKeyCombo,
    'icon_key': iconKey,
  };
}

/// One deterministically ranked action projected by Rust.
final class ActionStreamItem {
  const ActionStreamItem({
    required this.id,
    required this.source,
    required this.token,
    required this.label,
    required this.description,
    required this.section,
    required this.badge,
    required this.shortcut,
    required this.isKeyCombo,
    required this.iconKey,
    required this.score,
  });

  final String id, source, token, label, description, section, badge, shortcut;
  final String iconKey;
  final bool isKeyCombo;
  final int score;

  factory ActionStreamItem.fromJson(_J j) => ActionStreamItem(
    id: j['id'] as String? ?? '',
    source: j['source'] as String? ?? 'builtin_command',
    token: j['token'] as String? ?? '',
    label: j['label'] as String? ?? '',
    description: j['description'] as String? ?? '',
    section: j['section'] as String? ?? '',
    badge: j['badge'] as String? ?? '',
    shortcut: j['shortcut'] as String? ?? '',
    isKeyCombo: j['is_key_combo'] as bool? ?? false,
    iconKey: j['icon_key'] as String? ?? '',
    score: (j['score'] as num?)?.toInt() ?? 0,
  );
}

/// Ranked projection returned by Rust `bistre_protocol::query_action_stream`.
final class ActionStreamProjection {
  const ActionStreamProjection({
    required this.route,
    required this.totalMatches,
    required this.items,
  });

  static const ActionStreamProjection empty = ActionStreamProjection(
    route: ActionTriggerRoute.empty,
    totalMatches: 0,
    items: <ActionStreamItem>[],
  );

  final ActionTriggerRoute route;
  final int totalMatches;
  final List<ActionStreamItem> items;

  factory ActionStreamProjection.fromJson(_J j) => ActionStreamProjection(
    route: j['route'] is Map<String, Object?>
        ? ActionTriggerRoute.fromJson(j['route']! as _J)
        : ActionTriggerRoute.empty,
    totalMatches: (j['total_matches'] as num?)?.toInt() ?? 0,
    items: <ActionStreamItem>[
      for (final raw in j['items'] as List<Object?>? ?? const <Object?>[])
        if (raw is Map<String, Object?>) ActionStreamItem.fromJson(raw),
    ],
  );
}

/// Parses composer or palette text via the Rust trigger-prefix router.
ActionTriggerRoute parseActionTrigger(String rawInput) {
  final raw = parseActionTriggerJsonOrNull(rawInput);
  if (raw == null || raw.isEmpty) return ActionTriggerRoute.empty;
  final decoded = jsonDecode(raw);
  return decoded is Map<String, Object?>
      ? ActionTriggerRoute.fromJson(decoded)
      : ActionTriggerRoute.empty;
}

/// Queries the single Rust-indexed action stream for `@`, `/`, or Command Palette.
ActionStreamProjection queryActionStream({
  required String trigger,
  required String query,
  required List<ActionItemInput> items,
  int limit = 64,
}) {
  final payload = jsonEncode(<String, Object?>{
    'trigger': trigger,
    'query': query,
    'limit': limit,
    'items': <Object?>[for (final i in items) i.toJson()],
  });
  final raw = queryActionStreamJsonOrNull(payload);
  if (raw == null || raw.isEmpty) return ActionStreamProjection.empty;
  final decoded = jsonDecode(raw);
  return decoded is Map<String, Object?>
      ? ActionStreamProjection.fromJson(decoded)
      : ActionStreamProjection.empty;
}

/// Input sibling record for Rust `bistre_protocol::project_branch_compare`.
final class BranchSiblingInput {
  const BranchSiblingInput({
    required this.id,
    required this.role,
    required this.modelId,
    required this.content,
    required this.createdAtMs,
    required this.descendantCount,
    required this.inputTokens,
    required this.outputTokens,
  });

  final String id, role, modelId, content;
  final int createdAtMs, descendantCount, inputTokens, outputTokens;

  _J toJson() => <String, Object?>{
    'id': id,
    'role': role,
    'model_id': modelId,
    'content': content,
    'created_at_ms': createdAtMs,
    'descendant_count': descendantCount,
    'input_tokens': inputTokens,
    'output_tokens': outputTokens,
  };
}

/// Projected summary for one sibling branch at a fork point.
final class BranchSiblingSummary {
  const BranchSiblingSummary({
    required this.id,
    required this.index,
    required this.total,
    required this.role,
    required this.modelId,
    required this.preview,
    required this.descendantCount,
    required this.tokenCount,
    required this.wordCount,
    required this.isActive,
    required this.isCompared,
  });

  final String id, role, modelId, preview;
  final int index, total, descendantCount, tokenCount, wordCount;
  final bool isActive, isCompared;

  factory BranchSiblingSummary.fromJson(_J j) => BranchSiblingSummary(
    id: j['id'] as String? ?? '',
    index: (j['index'] as num?)?.toInt() ?? 0,
    total: (j['total'] as num?)?.toInt() ?? 0,
    role: j['role'] as String? ?? '',
    modelId: j['model_id'] as String? ?? '',
    preview: j['preview'] as String? ?? '',
    descendantCount: (j['descendant_count'] as num?)?.toInt() ?? 1,
    tokenCount: (j['token_count'] as num?)?.toInt() ?? 0,
    wordCount: (j['word_count'] as num?)?.toInt() ?? 0,
    isActive: j['is_active'] as bool? ?? false,
    isCompared: j['is_compared'] as bool? ?? false,
  );
}

/// Projected inline side-by-side branch comparison frame from Rust.
final class BranchCompareFrame {
  const BranchCompareFrame({
    required this.parentKey,
    required this.activeIndex,
    required this.compareIndex,
    required this.siblings,
    required this.addedLines,
    required this.removedLines,
    required this.unchangedLines,
    required this.wordDelta,
  });

  static const BranchCompareFrame empty = BranchCompareFrame(
    parentKey: '',
    activeIndex: 0,
    compareIndex: 0,
    siblings: <BranchSiblingSummary>[],
    addedLines: 0,
    removedLines: 0,
    unchangedLines: 0,
    wordDelta: 0,
  );

  final String parentKey;
  final int activeIndex, compareIndex, addedLines, removedLines, unchangedLines;
  final int wordDelta;
  final List<BranchSiblingSummary> siblings;

  factory BranchCompareFrame.fromJson(_J j) => BranchCompareFrame(
    parentKey: j['parent_key'] as String? ?? '',
    activeIndex: (j['active_index'] as num?)?.toInt() ?? 0,
    compareIndex: (j['compare_index'] as num?)?.toInt() ?? 0,
    addedLines: (j['added_lines'] as num?)?.toInt() ?? 0,
    removedLines: (j['removed_lines'] as num?)?.toInt() ?? 0,
    unchangedLines: (j['unchanged_lines'] as num?)?.toInt() ?? 0,
    wordDelta: (j['word_delta'] as num?)?.toInt() ?? 0,
    siblings: <BranchSiblingSummary>[
      for (final raw in j['siblings'] as List<Object?>? ?? const <Object?>[])
        if (raw is Map<String, Object?>) BranchSiblingSummary.fromJson(raw),
    ],
  );
}

/// Projects inline DAG branch comparison metadata via Rust FFI.
BranchCompareFrame projectBranchCompare({
  required String parentKey,
  required int activeIndex,
  int? compareIndex,
  required List<BranchSiblingInput> siblings,
}) {
  final payload = jsonEncode(<String, Object?>{
    'parent_key': parentKey,
    'active_index': activeIndex,
    if (compareIndex != null) 'compare_index': compareIndex,
    'siblings': <Object?>[for (final s in siblings) s.toJson()],
  });
  final raw = projectBranchCompareJsonOrNull(payload);
  if (raw == null || raw.isEmpty) return BranchCompareFrame.empty;
  final decoded = jsonDecode(raw);
  return decoded is Map<String, Object?>
      ? BranchCompareFrame.fromJson(decoded)
      : BranchCompareFrame.empty;
}
