import 'engine_catalog_rpc.dart';
import 'engine_settings_record.dart';
import 'record_bin.dart';

enum EngineRewindMode {
  codeAndConversation('code_and_conversation'),
  codeOnly('code_only'),
  conversationOnly('conversation_only');

  const EngineRewindMode(this.wire);
  final String wire;
}

enum EngineRewindFileAction {
  restore,
  delete,
  recreate;

  static EngineRewindFileAction parse(String raw) => switch (raw) {
    'delete' => delete,
    'recreate' => recreate,
    _ => restore,
  };
}

final class EngineRewindTarget {
  const EngineRewindTarget.turn(this.nodeId) : checkpointId = null;
  const EngineRewindTarget.checkpoint(this.checkpointId) : nodeId = null;

  final String? nodeId, checkpointId;

  Map<String, Object?> toWireMap() => nodeId != null
      ? {'kind': 'turn', 'node_id': nodeId}
      : {'kind': 'checkpoint', 'checkpoint_id': checkpointId};
}

class EngineRewindFilePreview {
  const EngineRewindFilePreview({
    required this.filePath,
    required this.action,
    required this.diffText,
    this.isBinary = false,
    this.hasExternalConflict = false,
  });

  final String filePath, diffText;
  final EngineRewindFileAction action;
  final bool isBinary, hasExternalConflict;
}

class EngineRewindPreview {
  const EngineRewindPreview({
    this.files = const [],
    this.activeRunBlocking = false,
  });

  final List<EngineRewindFilePreview> files;
  final bool activeRunBlocking;
}

class EngineRewindResult {
  const EngineRewindResult({
    this.restoredFiles = const [],
    this.conversationRewound = false,
  });

  final List<String> restoredFiles;
  final bool conversationRewound;
}

abstract interface class EngineRewindGateway {
  Future<EngineRewindPreview> previewRewind({
    required String threadId,
    required String workspaceRoot,
    required EngineRewindTarget target,
  });
  Future<String?> getCheckpointDiff({
    required String workspaceRoot,
    required String checkpointId,
  });
  Future<EngineRewindResult> executeRewind({
    required String threadId,
    required String workspaceRoot,
    required EngineRewindTarget target,
    required EngineRewindMode mode,
    List<String> overwriteConflictPaths = const <String>[],
    List<String> skipPaths = const <String>[],
  });
}

mixin FrbRewindRpcMixin {
  Future<String> rewindCheckpoint({
    required String workspaceRoot,
    required String checkpointId,
  }) => frbRpcStr('rewind_checkpoint', [workspaceRoot, checkpointId]);

  Future<EngineRewindPreview> previewRewind({
    required String threadId,
    required String workspaceRoot,
    required EngineRewindTarget target,
  }) => frbRpcBin('preview_rewind', decodeRewindPreviewBin, [
    threadId,
    workspaceRoot,
    target.toWireMap(),
  ]);
  Future<String?> getCheckpointDiff({
    required String workspaceRoot,
    required String checkpointId,
  }) => frbRpcOptStr('get_checkpoint_diff', [workspaceRoot, checkpointId]);

  Future<EngineRewindResult> executeRewind({
    required String threadId,
    required String workspaceRoot,
    required EngineRewindTarget target,
    required EngineRewindMode mode,
    List<String> overwriteConflictPaths = const [],
    List<String> skipPaths = const [],
  }) => frbRpcBin('execute_rewind', decodeRewindResultBin, [
    threadId,
    workspaceRoot,
    target.toWireMap(),
    mode.wire,
    overwriteConflictPaths,
    skipPaths,
  ]);
}
