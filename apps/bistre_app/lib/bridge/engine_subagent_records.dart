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

/// Isolated subagent control, transcript forensics, worktree lifecycle, and scoped approval RPCs.
abstract interface class EngineSubagentGateway {
  Future<bool> respondToolApprovalScoped({
    required String threadId,
    required String runId,
    required String callId,
    required String decision,
    String? feedback,
    bool saveAllowlist = false,
  });
  Future<EngineSubagentTranscriptSlice> listSubagentTranscript({
    required String subRunId,
    int? cursor,
    String mode = 'index',
    (int, int)? stepRange,
    int? maxChars,
  });
  Future<EngineSubagentControlResult> controlSubagent(
    EngineSubagentControlRequest request,
  );
  Future<EngineWorktreePreviewResult> previewSubagentWorktree(String subRunId);
  Future<EngineWorktreeConflictResult> applySubagentWorktree(String subRunId);
  Future<EngineWorktreeConflictResult> discardSubagentWorktree(String subRunId);
  Future<String> getSubagentConflictDiff(String subRunId);
  Future<int> gcSubagentWorktrees();
}

/// FFI JSON-RPC implementations for subagent, worktree, and skill-state methods.
mixin FrbSubagentRpcMixin {
  static const _worktree = EngineWorktreeConflictResult.fromJson;
  static const _ctrl = EngineSubagentControlResult.fromJson;
  static const _prev = EngineWorktreePreviewResult.fromJson;
  static const _skill = EngineSkillStateEntry.fromJson;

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

  Future<EngineSubagentTranscriptSlice> listSubagentTranscript({
    required String subRunId,
    int? cursor,
    String mode = 'index',
    (int, int)? stepRange,
    int? maxChars,
  }) => frbRpcObj(
    'list_subagent_transcript',
    EngineSubagentTranscriptSlice.fromJson,
    [
      subRunId,
      cursor,
      mode,
      stepRange == null ? null : [stepRange.$1, stepRange.$2],
      maxChars,
    ],
  );

  Future<EngineSubagentControlResult> controlSubagent(
    EngineSubagentControlRequest req,
  ) => frbRpcObj('control_subagent', _ctrl, [req.toJson()]);

  Future<EngineWorktreePreviewResult> previewSubagentWorktree(String id) =>
      frbRpcObj('preview_subagent_worktree', _prev, [id]);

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
    [for (final a in attachments) a.toJson()],
    [for (final c in contextItems) c.toJson()],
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

  Future<EngineWorktreeConflictResult> applySubagentWorktree(String id) =>
      frbRpcObj('apply_subagent_worktree', _worktree, [id]);

  Future<EngineWorktreeConflictResult> discardSubagentWorktree(String id) =>
      frbRpcObj('discard_subagent_worktree', _worktree, [id]);

  Future<String> getSubagentConflictDiff(String id) async =>
      await frbRpcJson('get_subagent_conflict_diff', [id]) as String? ?? '';

  Future<int> gcSubagentWorktrees() => frbRpcInt('gc_subagent_worktrees');

  Future<List<EngineSkillStateEntry>> listSkillsState({String? threadId}) =>
      frbRpcList('list_skills_state', _skill, [threadId]);

  Future<EngineSkillStateEntry> setSkillEnabled({
    required String slug,
    required bool enabled,
    String? threadId,
  }) => frbRpcObj('set_skill_enabled', _skill, [slug, enabled, threadId]);
}

/// Compact metadata row returned by `list_subagent_transcript(mode: "index")`
/// or `control_subagent(action: "inspect", mode: "index")`.
class EngineSubagentTranscriptIndexRow {
  const EngineSubagentTranscriptIndexRow({
    required this.step,
    required this.eventType,
    this.toolName,
    required this.status,
    required this.charLen,
    required this.errorFlag,
    this.targetSummary,
  });

  final int step, charLen;
  final String eventType, status;
  final String? toolName, targetSummary;
  final bool errorFlag;

  static EngineSubagentTranscriptIndexRow fromJson(Map<String, Object?> m) =>
      EngineSubagentTranscriptIndexRow(
        step: jsonInt(m, 'step'),
        eventType: jsonStr(m, 'event_type'),
        toolName: m['tool_name'] as String?,
        status: jsonStr(m, 'status'),
        charLen: jsonInt(m, 'char_len'),
        errorFlag: jsonBool(m, 'error_flag'),
        targetSummary: m['target_summary'] as String?,
      );
}

/// Bounded isolated subagent transcript entry returned in `slice` mode.
class EngineSubagentTranscriptEntry {
  const EngineSubagentTranscriptEntry({
    required this.id,
    required this.step,
    required this.role,
    required this.content,
    this.toolName,
    required this.status,
    required this.createdAtMs,
    required this.truncated,
  });

  final String id, role, content, status;
  final String? toolName;
  final int step, createdAtMs;
  final bool truncated;

  static EngineSubagentTranscriptEntry fromJson(Map<String, Object?> m) =>
      EngineSubagentTranscriptEntry(
        id: jsonStr(m, 'id'),
        step: jsonInt(m, 'step'),
        role: jsonStr(m, 'role', 'assistant'),
        content: jsonStr(m, 'content'),
        toolName: m['tool_name'] as String?,
        status: jsonStr(m, 'status'),
        createdAtMs: jsonInt(m, 'created_at_ms'),
        truncated: jsonBool(m, 'truncated'),
      );
}

/// Two-stage bounded response for `list_subagent_transcript` and `inspect`.
class EngineSubagentTranscriptSlice {
  const EngineSubagentTranscriptSlice({
    required this.subRunId,
    required this.mode,
    required this.totalEntries,
    this.nextCursor,
    this.indexRows = const <EngineSubagentTranscriptIndexRow>[],
    this.entries = const <EngineSubagentTranscriptEntry>[],
  });

  final String subRunId, mode;
  final int totalEntries;
  final int? nextCursor;
  final List<EngineSubagentTranscriptIndexRow> indexRows;
  final List<EngineSubagentTranscriptEntry> entries;

  static EngineSubagentTranscriptSlice fromJson(Map<String, Object?> m) =>
      EngineSubagentTranscriptSlice(
        subRunId: jsonStr(m, 'sub_run_id'),
        mode: jsonStr(m, 'mode', 'index'),
        totalEntries: jsonInt(m, 'total_entries'),
        nextCursor: jsonOptInt(m, 'next_cursor'),
        indexRows: jsonMapList(
          m['index_rows'],
          EngineSubagentTranscriptIndexRow.fromJson,
        ),
        entries: jsonMapList(
          m['entries'],
          EngineSubagentTranscriptEntry.fromJson,
        ),
      );
}

/// Dual-actor control request (`stop`, `continue`, `steer`, `inspect`).
class EngineSubagentControlRequest {
  const EngineSubagentControlRequest({
    required this.subRunId,
    required this.action,
    this.message,
    this.interrupt = false,
    this.mode = 'index',
    this.stepRange,
    this.maxChars,
  });

  final String subRunId, action, mode;
  final String? message;
  final bool interrupt;
  final (int, int)? stepRange;
  final int? maxChars;

  Map<String, Object?> toJson() => <String, Object?>{
    'sub_run_id': subRunId,
    'action': action,
    'message': message,
    'interrupt': interrupt,
    'mode': mode,
    'step_range': stepRange == null ? null : [stepRange!.$1, stepRange!.$2],
    'max_chars': maxChars,
  };
}

/// Result of a `control_subagent` RPC invocation.
class EngineSubagentControlResult {
  const EngineSubagentControlResult({
    required this.subRunId,
    required this.action,
    required this.ok,
    required this.status,
    this.heldBy,
    this.stopReason,
    this.mailboxSeq,
    required this.message,
    this.inspect,
  });

  final String subRunId, action, status, message;
  final bool ok;
  final String? heldBy, stopReason;
  final int? mailboxSeq;
  final EngineSubagentTranscriptSlice? inspect;

  static EngineSubagentControlResult fromJson(Map<String, Object?> m) =>
      EngineSubagentControlResult(
        subRunId: jsonStr(m, 'sub_run_id'),
        action: jsonStr(m, 'action'),
        ok: jsonBool(m, 'ok'),
        status: jsonStr(m, 'status', 'failed'),
        heldBy: m['held_by'] as String?,
        stopReason: m['stop_reason'] as String?,
        mailboxSeq: jsonOptInt(m, 'mailbox_seq'),
        message: jsonStr(m, 'message'),
        inspect: m['inspect'] is Map<String, Object?>
            ? EngineSubagentTranscriptSlice.fromJson(
                m['inspect']! as Map<String, Object?>,
              )
            : null,
      );
}

/// Structured read-only diff preview of a preserved subagent worktree.
class EngineWorktreePreviewResult {
  const EngineWorktreePreviewResult({
    required this.subRunId,
    required this.status,
    required this.unifiedDiff,
    this.filesChanged = const <String>[],
    this.worktreePath,
  });

  final String subRunId, status, unifiedDiff;
  final List<String> filesChanged;
  final String? worktreePath;

  static EngineWorktreePreviewResult fromJson(Map<String, Object?> m) =>
      EngineWorktreePreviewResult(
        subRunId: jsonStr(m, 'sub_run_id'),
        status: jsonStr(m, 'status', 'review_pending'),
        unifiedDiff: jsonStr(m, 'unified_diff'),
        filesChanged: jsonStrList(m, 'files_changed'),
        worktreePath: m['worktree_path'] as String?,
      );
}

/// Result of applying or discarding a subagent worktree patch.
class EngineWorktreeConflictResult {
  const EngineWorktreeConflictResult({
    required this.subRunId,
    required this.status,
    required this.applied,
    required this.discarded,
    this.unifiedDiff,
    required this.message,
  });

  final String subRunId, status, message;
  final bool applied, discarded;
  final String? unifiedDiff;

  static EngineWorktreeConflictResult fromJson(Map<String, Object?> m) =>
      EngineWorktreeConflictResult(
        subRunId: jsonStr(m, 'sub_run_id'),
        status: jsonStr(m, 'status', 'failed'),
        applied: jsonBool(m, 'applied'),
        discarded: jsonBool(m, 'discarded'),
        unifiedDiff: m['unified_diff'] as String?,
        message: jsonStr(m, 'message'),
      );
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

  static EngineSkillStateEntry fromJson(Map<String, Object?> m) =>
      EngineSkillStateEntry(
        slug: jsonStr(m, 'slug'),
        name: jsonStr(m, 'name'),
        description: jsonStr(m, 'description'),
        source: jsonStr(m, 'source'),
        enabledGlobal: jsonBool(m, 'enabled_global', true),
        enabledThread: m['enabled_thread'] as bool?,
        effectiveEnabled: jsonBool(m, 'effective_enabled', true),
        loaded: jsonBool(m, 'loaded'),
        notSent: jsonBool(m, 'not_sent'),
        readOnly: jsonBool(m, 'read_only'),
        disableModelInvocation: jsonBool(m, 'disable_model_invocation'),
      );
}
