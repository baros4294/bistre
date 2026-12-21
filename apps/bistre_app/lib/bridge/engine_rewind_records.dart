import 'dart:convert';

import 'api.dart' as frb;
import 'engine_settings_record.dart';

/// Which state domains a rewind restores.
enum EngineRewindMode {
  codeAndConversation('code_and_conversation'),
  codeOnly('code_only'),
  conversationOnly('conversation_only');

  const EngineRewindMode(this.wire);

  final String wire;
}

/// Disk operation a rewind will perform for one file.
enum EngineRewindFileAction {
  restore,
  delete,
  recreate;

  static EngineRewindFileAction parse(String raw) => switch (raw) {
    'delete' => EngineRewindFileAction.delete,
    'recreate' => EngineRewindFileAction.recreate,
    _ => EngineRewindFileAction.restore,
  };
}

/// Target scope for `preview_rewind` and `execute_rewind`.
final class EngineRewindTarget {
  const EngineRewindTarget.turn(this.nodeId) : checkpointId = null;
  const EngineRewindTarget.checkpoint(this.checkpointId) : nodeId = null;

  final String? nodeId;
  final String? checkpointId;

  Map<String, Object?> toJson() => nodeId != null
      ? <String, Object?>{'kind': 'turn', 'node_id': nodeId}
      : <String, Object?>{'kind': 'checkpoint', 'checkpoint_id': checkpointId};
}

/// Diff preview and conflict status for one workspace file affected by a rewind.
class EngineRewindFilePreview {
  const EngineRewindFilePreview({
    required this.filePath,
    required this.action,
    required this.diffText,
    required this.isBinary,
    required this.hasExternalConflict,
    required this.currentBlake3,
    required this.expectedBlake3,
    required this.targetBlake3,
    required this.checkpointIds,
  });

  final String filePath;
  final EngineRewindFileAction action;
  final String diffText;
  final bool isBinary;
  final bool hasExternalConflict;
  final String currentBlake3;
  final String expectedBlake3;
  final String targetBlake3;
  final List<String> checkpointIds;

  static EngineRewindFilePreview fromJson(Map<String, Object?> m) =>
      EngineRewindFilePreview(
        filePath: jsonStr(m, 'file_path'),
        action: EngineRewindFileAction.parse(jsonStr(m, 'action')),
        diffText: jsonStr(m, 'diff_text'),
        isBinary: jsonBool(m, 'is_binary'),
        hasExternalConflict: jsonBool(m, 'has_external_conflict'),
        currentBlake3: jsonStr(m, 'current_blake3'),
        expectedBlake3: jsonStr(m, 'expected_blake3'),
        targetBlake3: jsonStr(m, 'target_blake3'),
        checkpointIds: jsonStrList(m, 'checkpoint_ids'),
      );
}

/// Complete preview payload returned before any disk or conversation mutation occurs.
class EngineRewindPreview {
  const EngineRewindPreview({
    required this.threadId,
    required this.files,
    required this.totalCheckpoints,
    required this.hasConflicts,
    required this.activeRunBlocking,
  });

  final String threadId;
  final List<EngineRewindFilePreview> files;
  final int totalCheckpoints;
  final bool hasConflicts;
  final bool activeRunBlocking;

  static EngineRewindPreview fromJson(Map<String, Object?> m) {
    final rawFiles = m['files'];
    final files = <EngineRewindFilePreview>[
      if (rawFiles is List<Object?>)
        for (final item in rawFiles)
          if (item is Map<String, Object?>)
            EngineRewindFilePreview.fromJson(item),
    ];
    return EngineRewindPreview(
      threadId: jsonStr(m, 'thread_id'),
      files: files,
      totalCheckpoints: jsonInt(m, 'total_checkpoints'),
      hasConflicts: jsonBool(m, 'has_conflicts'),
      activeRunBlocking: jsonBool(m, 'active_run_blocking'),
    );
  }
}

/// Summary returned after executing a turn or checkpoint rewind.
class EngineRewindResult {
  const EngineRewindResult({
    required this.restoredFiles,
    required this.skippedFiles,
    required this.safetyCheckpointIds,
    required this.conversationRewound,
  });

  final List<String> restoredFiles;
  final List<String> skippedFiles;
  final List<String> safetyCheckpointIds;
  final bool conversationRewound;

  static EngineRewindResult fromJson(Map<String, Object?> m) =>
      EngineRewindResult(
        restoredFiles: jsonStrList(m, 'restored_files'),
        skippedFiles: jsonStrList(m, 'skipped_files'),
        safetyCheckpointIds: jsonStrList(m, 'safety_checkpoint_ids'),
        conversationRewound: jsonBool(m, 'conversation_rewound'),
      );
}

/// Mixin implementing workspace turn and checkpoint rewind RPCs on [FrbBistreEngineGateway].
mixin FrbRewindRpcMixin {
  Future<T> _rewindObj<T>(
    String method,
    List<Object?> params,
    T Function(Map<String, Object?>) parse,
  ) async {
    final raw = await frb.rpcCall(
      method: method,
      paramsJson: jsonEncode(params),
    );
    return parse(jsonDecode(raw)! as Map<String, Object?>);
  }

  Future<EngineRewindPreview> previewRewind({
    required String threadId,
    required String workspaceRoot,
    required EngineRewindTarget target,
  }) => _rewindObj('preview_rewind', [
    threadId,
    workspaceRoot,
    target.toJson(),
  ], EngineRewindPreview.fromJson);

  Future<EngineRewindResult> executeRewind({
    required String threadId,
    required String workspaceRoot,
    required EngineRewindTarget target,
    required EngineRewindMode mode,
    List<String> overwriteConflictPaths = const <String>[],
    List<String> skipPaths = const <String>[],
  }) => _rewindObj('execute_rewind', [
    threadId,
    workspaceRoot,
    target.toJson(),
    mode.wire,
    overwriteConflictPaths,
    skipPaths,
  ], EngineRewindResult.fromJson);
}
