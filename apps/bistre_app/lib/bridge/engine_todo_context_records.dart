import 'engine_settings_record.dart';

/// One `@` context mention token requested for Rust-side resolution.
class EngineContextMentionRequest {
  const EngineContextMentionRequest({required this.kind, this.target = ''});

  final String kind;
  final String target;

  Map<String, Object?> toJson() => <String, Object?>{
    'kind': kind,
    'target': target,
  };

  @override
  bool operator ==(Object other) =>
      other is EngineContextMentionRequest &&
      other.kind == kind &&
      other.target == target;

  @override
  int get hashCode => Object.hash(kind, target);
}

/// One resolved `@` context payload returned by `resolve_context_mentions`.
class EngineResolvedContextItem {
  const EngineResolvedContextItem({
    required this.kind,
    required this.target,
    required this.label,
    required this.content,
    this.truncated = false,
    this.ok = true,
    this.errorDetail,
  });

  EngineResolvedContextItem.fromJson(Map<String, Object?> m)
    : kind = jsonStr(m, 'kind', 'unknown'),
      target = jsonStr(m, 'target'),
      label = jsonStr(m, 'label'),
      content = jsonStr(m, 'content'),
      truncated = jsonBool(m, 'truncated'),
      ok = jsonBool(m, 'ok'),
      errorDetail = m['error_detail'] as String?;

  final String kind, target, label, content;
  final bool truncated, ok;
  final String? errorDetail;

  Map<String, Object?> toJson() => <String, Object?>{
    'kind': kind,
    'target': target,
    'label': label,
    'content': content,
    'truncated': truncated,
    'ok': ok,
    if (errorDetail != null) 'error_detail': errorDetail,
  };
}

/// Compact UI chip descriptor projected from a structured context attachment.
class EngineContextChip {
  const EngineContextChip({
    required this.kind,
    this.target = '',
    required this.label,
    this.truncated = false,
  });

  EngineContextChip.fromJson(Map<String, Object?> m)
    : kind = jsonStr(m, 'kind', 'unknown'),
      target = jsonStr(m, 'target'),
      label = jsonStr(m, 'label'),
      truncated = jsonBool(m, 'truncated');

  final String kind, target, label;
  final bool truncated;

  String get displayLabel => label.trim().isNotEmpty
      ? label.trim()
      : (target.trim().isEmpty ? '@$kind' : '@$kind:${target.trim()}');

  @override
  bool operator ==(Object other) =>
      other is EngineContextChip &&
      other.kind == kind &&
      other.target == target &&
      other.label == label &&
      other.truncated == truncated;

  @override
  int get hashCode => Object.hash(kind, target, label, truncated);
}

/// Batch resolution response for one composer turn.
class EngineResolveContextResponse {
  const EngineResolveContextResponse({this.items = const []});

  EngineResolveContextResponse.fromJson(Map<String, Object?> m)
    : items = jsonMapList(m['items'], EngineResolvedContextItem.fromJson);

  final List<EngineResolvedContextItem> items;
}

/// Structured proof-of-done evidence link attached to a DAG-anchored todo item.
class EngineTodoProofLink {
  const EngineTodoProofLink({
    required this.kind,
    required this.target,
    this.label,
  });

  EngineTodoProofLink.fromJson(Map<String, Object?> m)
    : kind = jsonStr(m, 'kind', 'note'),
      target = jsonStr(m, 'target'),
      label = m['label'] as String?;

  final String kind, target;
  final String? label;

  String get displayLabel =>
      (label != null && label!.trim().isNotEmpty) ? label!.trim() : target;
}

/// Canonical DAG-anchored todo item returned by `list_todos_for_branch`.
class EngineTodoItemRecord {
  const EngineTodoItemRecord({
    required this.id,
    required this.threadId,
    required this.title,
    this.details = '',
    this.status = 'pending',
    this.priority = 0,
    this.position = 0,
    this.createdAtNodeId,
    this.completedAtNodeId,
    this.proofLinks = const <EngineTodoProofLink>[],
    this.createdAtMs = 0,
    this.updatedAtMs = 0,
  });

  EngineTodoItemRecord.fromJson(Map<String, Object?> m)
    : id = jsonStr(m, 'id'),
      threadId = jsonStr(m, 'thread_id'),
      title = jsonStr(m, 'title'),
      details = jsonStr(m, 'details'),
      status = jsonStr(m, 'status', 'pending'),
      priority = jsonInt(m, 'priority'),
      position = jsonInt(m, 'position'),
      createdAtNodeId = m['created_at_node_id'] as String?,
      completedAtNodeId = m['completed_at_node_id'] as String?,
      proofLinks = jsonMapList(m['proof_links'], EngineTodoProofLink.fromJson),
      createdAtMs = jsonInt(m, 'created_at_ms'),
      updatedAtMs = jsonInt(m, 'updated_at_ms');

  final String id, threadId, title, details, status;
  final int priority, position, createdAtMs, updatedAtMs;
  final String? createdAtNodeId, completedAtNodeId;
  final List<EngineTodoProofLink> proofLinks;

  bool get isCompleted => status == 'completed';
  bool get isInProgress => status == 'in_progress';
  bool get isCancelled => status == 'cancelled';
  bool get isPending => status == 'pending';
}
