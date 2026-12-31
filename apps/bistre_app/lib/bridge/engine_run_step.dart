import 'package:flutter/foundation.dart' show immutable;

import 'wire_map_helpers.dart';

/// Immutable Dart mirror of Rust `bistre_protocol::RunStepRecord`.
@immutable
class EngineRunStep {
  const EngineRunStep({
    required this.id,
    required this.runId,
    required this.stepIndex,
    required this.kind,
    required this.toolName,
    required this.riskTier,
    required this.idempotencyKey,
    required this.status,
    required this.inputJson,
    required this.outputJson,
    required this.durationMs,
    required this.createdAtMs,
    this.completedAtMs,
  });

  final String id;
  final String runId;
  final int stepIndex;
  final String kind;
  final String toolName;
  final String riskTier;
  final String idempotencyKey;
  final String status;
  final String inputJson;
  final String outputJson;
  final int durationMs;
  final int createdAtMs;
  final int? completedAtMs;

  /// Whether this persisted step represents a tool invocation or result.
  bool get isToolStep => kind == 'tool_call' || kind == 'tool_result';

  /// Canonical tool call identifier matching live `ToolExecutionUpdatedEvent.callId`.
  ///
  /// Rust tool steps use `"{run_id}:tool:{call_id}"` as `idempotency_key`; falls
  /// back to [id] when the key does not follow that format.
  String get callId {
    const marker = ':tool:';
    final idx = idempotencyKey.indexOf(marker);
    if (idx >= 0) {
      final suffix = idempotencyKey.substring(idx + marker.length).trim();
      if (suffix.isNotEmpty) return suffix;
    }
    return id;
  }

  static EngineRunStep fromWireMap(Map<String, Object?> m) => EngineRunStep(
    id: wireStr(m['id']),
    runId: wireStr(m['run_id']),
    stepIndex: wireInt(m['step_index']),
    kind: wireStr(m['kind'], 'unknown'),
    toolName: wireStr(m['tool_name']),
    riskTier: wireStr(m['risk_tier'], 'tier0_read_only'),
    idempotencyKey: wireStr(m['idempotency_key']),
    status: wireStr(m['status'], 'running'),
    inputJson: wireStr(m['input_json']),
    outputJson: wireStr(m['output_json']),
    durationMs: wireInt(m['duration_ms']),
    createdAtMs: wireInt(m['created_at_ms']),
    completedAtMs: wireOptInt(m['completed_at_ms']),
  );

  @override
  bool operator ==(Object other) =>
      other is EngineRunStep &&
      other.id == id &&
      other.runId == runId &&
      other.stepIndex == stepIndex &&
      other.kind == kind &&
      other.toolName == toolName &&
      other.riskTier == riskTier &&
      other.idempotencyKey == idempotencyKey &&
      other.status == status &&
      other.inputJson == inputJson &&
      other.outputJson == outputJson &&
      other.durationMs == durationMs &&
      other.createdAtMs == createdAtMs &&
      other.completedAtMs == completedAtMs;

  @override
  int get hashCode => Object.hash(
    id,
    runId,
    stepIndex,
    kind,
    toolName,
    riskTier,
    idempotencyKey,
    status,
    inputJson,
    outputJson,
    durationMs,
    createdAtMs,
    completedAtMs,
  );
}

/// Decodes `list_run_steps` JSON entries ordered by `stepIndex` then `createdAtMs`.
List<EngineRunStep> decodeEngineRunSteps(List<Object?> raw) {
  final steps = <EngineRunStep>[
    for (final item in raw)
      if (item is Map<String, Object?>) EngineRunStep.fromWireMap(item),
  ];
  steps.sort((a, b) {
    final byIndex = a.stepIndex.compareTo(b.stepIndex);
    return byIndex != 0 ? byIndex : a.createdAtMs.compareTo(b.createdAtMs);
  });
  return List<EngineRunStep>.unmodifiable(steps);
}
