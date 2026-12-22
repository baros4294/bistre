import 'dart:convert';

import 'api.dart' as frb;
import 'engine_settings_record.dart';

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

  Map<String, Object?> toJson() => nodeId != null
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

  static EngineRewindFilePreview fromJson(Map<String, Object?> m) =>
      EngineRewindFilePreview(
        filePath: jsonStr(m, 'file_path'),
        action: EngineRewindFileAction.parse(jsonStr(m, 'action')),
        diffText: jsonStr(m, 'diff_text'),
        isBinary: jsonBool(m, 'is_binary'),
        hasExternalConflict: jsonBool(m, 'has_external_conflict'),
      );
}

class EngineRewindPreview {
  const EngineRewindPreview({
    this.files = const [],
    this.activeRunBlocking = false,
  });

  final List<EngineRewindFilePreview> files;
  final bool activeRunBlocking;

  static EngineRewindPreview fromJson(Map<String, Object?> m) =>
      EngineRewindPreview(
        files: [
          if (m['files'] case final List<Object?> raw)
            for (final item in raw)
              if (item is Map<String, Object?>)
                EngineRewindFilePreview.fromJson(item),
        ],
        activeRunBlocking: jsonBool(m, 'active_run_blocking'),
      );
}

class EngineRewindResult {
  const EngineRewindResult({
    this.restoredFiles = const [],
    this.conversationRewound = false,
  });

  final List<String> restoredFiles;
  final bool conversationRewound;

  static EngineRewindResult fromJson(Map<String, Object?> m) =>
      EngineRewindResult(
        restoredFiles: jsonStrList(m, 'restored_files'),
        conversationRewound: jsonBool(m, 'conversation_rewound'),
      );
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
  Future<Object?> _rewindRaw(String method, List<Object?> params) async =>
      jsonDecode(
        await frb.rpcCall(method: method, paramsJson: jsonEncode(params)),
      );

  Future<T> _rewindObj<T>(
    String method,
    List<Object?> params,
    T Function(Map<String, Object?>) parse,
  ) async => parse((await _rewindRaw(method, params))! as Map<String, Object?>);

  Future<String> rewindCheckpoint({
    required String workspaceRoot,
    required String checkpointId,
  }) async =>
      (await _rewindRaw('rewind_checkpoint', [workspaceRoot, checkpointId]))!
          as String;

  Future<EngineRewindPreview> previewRewind({
    required String threadId,
    required String workspaceRoot,
    required EngineRewindTarget target,
  }) => _rewindObj('preview_rewind', [
    threadId,
    workspaceRoot,
    target.toJson(),
  ], EngineRewindPreview.fromJson);

  Future<String?> getCheckpointDiff({
    required String workspaceRoot,
    required String checkpointId,
  }) async =>
      (await _rewindRaw('get_checkpoint_diff', [workspaceRoot, checkpointId]))
          as String?;

  Future<EngineRewindResult> executeRewind({
    required String threadId,
    required String workspaceRoot,
    required EngineRewindTarget target,
    required EngineRewindMode mode,
    List<String> overwriteConflictPaths = const [],
    List<String> skipPaths = const [],
  }) => _rewindObj('execute_rewind', [
    threadId,
    workspaceRoot,
    target.toJson(),
    mode.wire,
    overwriteConflictPaths,
    skipPaths,
  ], EngineRewindResult.fromJson);
}
