import 'engine_catalog_rpc.dart' show frbRpcBin;
import 'engine_harness_records.dart' show EngineAttachmentInput;
import 'engine_records.dart' show EngineResolvedContextItem;
import 'engine_settings_record.dart';
import 'engine_thread_records.dart' show EngineSteeringMessage;
import 'record_bin.dart';

String normalizeApprovalDecision(String raw) =>
    switch (raw.trim().toLowerCase()) {
      'approve_once' || 'once' || 'allow' => 'approve_once',
      'approve_for_thread' ||
      'thread' ||
      'chat' ||
      'allow_chat' => 'approve_for_thread',
      'stop' => 'stop',
      _ => 'deny',
    };

/// Scoped tool approval RPCs.
abstract interface class EngineSubagentGateway {
  Future<bool> respondToolApprovalScoped({
    required String threadId,
    required String runId,
    required String callId,
    required String decision,
    String? feedback,
    bool saveAllowlist = false,
  });
}

/// FFI RPC implementations for scoped approval, steering, and skill-state methods.
mixin FrbSubagentRpcMixin {
  Future<bool> respondToolApprovalScoped({
    required String threadId,
    required String runId,
    required String callId,
    required String decision,
    String? feedback,
    bool saveAllowlist = false,
  }) => frbRpcBool('respond_tool_approval_scoped', [
    threadId,
    runId,
    callId,
    <String, Object?>{
      'decision': normalizeApprovalDecision(decision),
      'feedback': ?feedback,
      'save_allowlist': saveAllowlist,
    },
  ]);

  Future<EngineSteeringMessage> enqueueSteering({
    required String threadId,
    required String content,
    String lane = 'steer',
    List<EngineAttachmentInput> attachments = const <EngineAttachmentInput>[],
    List<EngineResolvedContextItem> contextItems =
        const <EngineResolvedContextItem>[],
  }) => frbRpcBin('enqueue_steering', decodeSteeringMessageBin, [
    threadId,
    content,
    lane,
    [for (final a in attachments) a.toWireMap()],
    [for (final c in contextItems) c.toWireMap()],
  ]);

  Future<List<EngineSteeringMessage>> listPendingSteering(String id) =>
      frbRpcBin('list_pending_steering', decodeSteeringMessagesBin, [id]);

  Future<void> deleteSteering(String id) => frbRpcJson('delete_steering', [id]);

  Future<EngineSteeringMessage?> promoteSteering(String id) =>
      frbRpcBin('promote_steering', decodeOptSteeringMessageBin, [id]);

  Future<EngineSteeringMessage?> takeSteeringMessage(
    String threadId, {
    String? steeringId,
  }) => frbRpcBin('take_steering_message', decodeOptSteeringMessageBin, [
    threadId,
    steeringId,
  ]);

  Future<List<EngineSkillStateEntry>> listSkillsState({String? threadId}) =>
      frbRpcBin('list_skills_state', decodeSkillStateEntriesBin, [threadId]);

  Future<EngineSkillStateEntry> setSkillEnabled({
    required String slug,
    required bool enabled,
    String? threadId,
  }) => frbRpcBin('set_skill_enabled', decodeSkillStateEntryBin, [
    slug,
    enabled,
    threadId,
  ]);
}

/// Unified skill enablement and runtime state entry (`agentskills.io`).
class EngineSkillStateEntry {
  const EngineSkillStateEntry({
    required this.slug,
    required this.name,
    required this.description,
    required this.source,
    required this.enabledGlobal,
    this.enabledThread,
    required this.effectiveEnabled,
    required this.loaded,
    required this.notSent,
    required this.readOnly,
    required this.disableModelInvocation,
  });

  final String slug, name, description, source;
  final bool enabledGlobal,
      effectiveEnabled,
      loaded,
      notSent,
      readOnly,
      disableModelInvocation;
  final bool? enabledThread;
}
