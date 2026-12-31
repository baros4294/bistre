/// One `@` context mention token requested for Rust-side resolution.
class EngineContextMentionRequest {
  const EngineContextMentionRequest({required this.kind, this.target = ''});

  final String kind;
  final String target;

  Map<String, Object?> toWireMap() => <String, Object?>{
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

  final String kind, target, label, content;
  final bool truncated, ok;
  final String? errorDetail;

  Map<String, Object?> toWireMap() => <String, Object?>{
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

  final List<EngineResolvedContextItem> items;
}

/// Structured proof-of-done evidence link attached to a DAG-anchored todo item.
class EngineTodoProofLink {
  const EngineTodoProofLink({
    required this.kind,
    required this.target,
    this.label,
  });

  factory EngineTodoProofLink.fromJson(Map<String, Object?> json) =>
      EngineTodoProofLink(
        kind: (json['kind'] as String?) ?? 'note',
        target: (json['target'] as String?) ?? '',
        label: json['label'] as String?,
      );

  final String kind, target;
  final String? label;

  String get displayLabel =>
      (label != null && label!.trim().isNotEmpty) ? label!.trim() : target;

  Map<String, Object?> toWireMap() => <String, Object?>{
    'kind': kind,
    'target': target,
    if (label != null) 'label': label,
  };
}

/// Canonical DAG-anchored todo item returned by todo RPCs.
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

  factory EngineTodoItemRecord.fromJson(Map<String, Object?> json) {
    final rawLinks = json['proof_links'];
    final links = rawLinks is List<Object?>
        ? List<EngineTodoProofLink>.unmodifiable([
            for (final entry in rawLinks)
              if (entry is Map<Object?, Object?>)
                EngineTodoProofLink.fromJson(entry.cast<String, Object?>()),
          ])
        : const <EngineTodoProofLink>[];
    return EngineTodoItemRecord(
      id: (json['id'] as String?) ?? '',
      threadId: (json['thread_id'] as String?) ?? '',
      title: (json['title'] as String?) ?? '',
      details: (json['details'] as String?) ?? '',
      status: (json['status'] as String?) ?? 'pending',
      priority: (json['priority'] as num?)?.toInt() ?? 0,
      position: (json['position'] as num?)?.toInt() ?? 0,
      createdAtNodeId: json['created_at_node_id'] as String?,
      completedAtNodeId: json['completed_at_node_id'] as String?,
      proofLinks: links,
      createdAtMs: (json['created_at_ms'] as num?)?.toInt() ?? 0,
      updatedAtMs: (json['updated_at_ms'] as num?)?.toInt() ?? 0,
    );
  }

  final String id, threadId, title, details, status;
  final int priority, position, createdAtMs, updatedAtMs;
  final String? createdAtNodeId, completedAtNodeId;
  final List<EngineTodoProofLink> proofLinks;

  bool get isCompleted => status == 'completed';
  bool get isInProgress => status == 'in_progress';
  bool get isCancelled => status == 'cancelled';
  bool get isPending => status == 'pending';

  EngineTodoItemRecord copyWith({
    String? id,
    String? threadId,
    String? title,
    String? details,
    String? status,
    int? priority,
    int? position,
    String? createdAtNodeId,
    String? completedAtNodeId,
    bool clearCompletedAtNodeId = false,
    List<EngineTodoProofLink>? proofLinks,
    int? createdAtMs,
    int? updatedAtMs,
  }) => EngineTodoItemRecord(
    id: id ?? this.id,
    threadId: threadId ?? this.threadId,
    title: title ?? this.title,
    details: details ?? this.details,
    status: status ?? this.status,
    priority: priority ?? this.priority,
    position: position ?? this.position,
    createdAtNodeId: createdAtNodeId ?? this.createdAtNodeId,
    completedAtNodeId: clearCompletedAtNodeId
        ? null
        : (completedAtNodeId ?? this.completedAtNodeId),
    proofLinks: proofLinks ?? this.proofLinks,
    createdAtMs: createdAtMs ?? this.createdAtMs,
    updatedAtMs: updatedAtMs ?? this.updatedAtMs,
  );
}
