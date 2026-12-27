import 'dart:typed_data';

import 'bin_reader.dart';
import 'engine_harness_records.dart';
import 'engine_thread_records.dart';
import 'engine_todo_context_records.dart';

String readNodeRole(BinReader r) => switch (r.readU8()) {
  0 => 'system',
  1 => 'user',
  2 => 'assistant',
  3 => 'tool',
  _ => 'unknown',
};

String readThreadMode(BinReader r) => switch (r.readU8()) {
  1 => 'plan',
  _ => 'act',
};

String _readMentionKind(BinReader r) => switch (r.readU8()) {
  0 => 'file',
  1 => 'diff',
  2 => 'memory',
  3 => 'thread',
  4 => 'mcp',
  _ => 'unknown',
};

/// Reads a single `ThreadSummary` from an active [BinReader].
EngineThread readThreadSummary(BinReader r) {
  final id = r.readString();
  final workspaceId = r.readString();
  final title = r.readString();
  final mode = readThreadMode(r);
  final topic = r.readString();
  final assistantId = r.readString();
  final isPinned = r.readBool();
  final activeHeadNodeId = r.readOptString();
  final providerIdOverride = r.readOptString();
  final modelIdOverride = r.readOptString();
  final systemPromptOverride = r.readOptString();
  final temperatureMilli = r.readOptU32();
  final maxOutputTokens = r.readOptU32();
  final topPMilli = r.readOptU32();
  final createdAtMs = r.readI64();
  final updatedAtMs = r.readI64();
  return EngineThread(
    id: id,
    workspaceId: workspaceId,
    title: title,
    mode: mode,
    topic: topic,
    assistantId: assistantId,
    isPinned: isPinned,
    activeHeadNodeId: activeHeadNodeId,
    providerIdOverride: providerIdOverride,
    modelIdOverride: modelIdOverride,
    systemPromptOverride: systemPromptOverride,
    temperatureMilli: temperatureMilli,
    maxOutputTokens: maxOutputTokens,
    topPMilli: topPMilli,
    createdAtMs: createdAtMs,
    updatedAtMs: updatedAtMs,
  );
}

/// Decodes a single binary `ThreadSummary` payload produced by Rust `encode_thread_summary`.
EngineThread decodeThreadBin(Uint8List bytes) {
  final r = BinReader(bytes);
  final thread = readThreadSummary(r);
  r.finish();
  return thread;
}

/// Reads a length-prefixed `ThreadSummary` list from an active [BinReader].
List<EngineThread> readThreadSummaries(BinReader r) {
  final count = r.readLen();
  if (count == 0) return const <EngineThread>[];
  return List<EngineThread>.generate(
    count,
    (_) => readThreadSummary(r),
    growable: false,
  );
}

/// Decodes a binary `list_threads` payload produced by Rust `encode_thread_summaries`.
List<EngineThread> decodeThreadsBin(Uint8List bytes) {
  final r = BinReader(bytes);
  final threads = readThreadSummaries(r);
  r.finish();
  return threads;
}

/// Reads a length-prefixed `TreeOutlineNode` list from an active [BinReader].
List<EngineTreeOutlineNode> readTreeOutline(BinReader r) {
  final count = r.readLen();
  if (count == 0) return const <EngineTreeOutlineNode>[];
  return List<EngineTreeOutlineNode>.generate(count, (_) {
    final id = r.readString();
    final parentId = r.readOptString();
    final role = readNodeRole(r);
    final preview = r.readString();
    final createdAtMs = r.readI64();
    return EngineTreeOutlineNode(
      id: id,
      parentId: parentId,
      role: role,
      preview: preview,
      createdAtMs: createdAtMs,
    );
  }, growable: false);
}

/// Decodes a binary `list_tree_outline` payload produced by Rust `encode_tree_outline`.
List<EngineTreeOutlineNode> decodeTreeOutlineBin(Uint8List bytes) {
  final r = BinReader(bytes);
  final nodes = readTreeOutline(r);
  r.finish();
  return nodes;
}

List<EngineNodeAttachment> _readProjectedAttachments(BinReader r) {
  final count = r.readLen();
  if (count == 0) return const <EngineNodeAttachment>[];
  return List<EngineNodeAttachment>.generate(count, (_) {
    final name = r.readString();
    final mimeType = r.readString();
    final sizeBytes = r.readU64();
    final blobRelPath = r.readString();
    return EngineNodeAttachment(
      name: name,
      mimeType: mimeType,
      sizeBytes: sizeBytes,
      blobRelPath: blobRelPath,
    );
  }, growable: false);
}

List<EngineContextChip> _readProjectedContextChips(BinReader r) {
  final count = r.readLen();
  if (count == 0) return const <EngineContextChip>[];
  return List<EngineContextChip>.generate(count, (_) {
    final kind = _readMentionKind(r);
    final target = r.readString();
    final label = r.readString();
    final truncated = r.readBool();
    return EngineContextChip(
      kind: kind,
      target: target,
      label: label,
      truncated: truncated,
    );
  }, growable: false);
}

/// Reads a single UI-projected node from an active [BinReader].
EngineNode readProjectedNode(BinReader r) {
  final id = r.readString();
  final threadId = r.readString();
  final parentId = r.readOptString();
  final role = readNodeRole(r);
  final content = r.readString();
  final providerMetaJson = r.readOptString();
  final createdAtMs = r.readI64();
  final attachments = _readProjectedAttachments(r);
  final contextChips = _readProjectedContextChips(r);
  final interrupted = r.readBool();
  final truncated = r.readBool();
  return EngineNode(
    id: id,
    threadId: threadId,
    parentId: parentId,
    role: role,
    content: content,
    providerMetaJson: providerMetaJson,
    createdAtMs: createdAtMs,
    attachments: attachments,
    contextChips: contextChips,
    interrupted: interrupted,
    truncated: truncated,
  );
}

/// Decodes a single binary UI-projected node produced by Rust `encode_projected_node`.
EngineNode decodeProjectedNodeBin(Uint8List bytes) {
  final r = BinReader(bytes);
  final node = readProjectedNode(r);
  r.finish();
  return node;
}

/// Reads a length-prefixed UI-projected node list from an active [BinReader].
List<EngineNode> readProjectedNodes(BinReader r) {
  final count = r.readLen();
  if (count == 0) return const <EngineNode>[];
  return List<EngineNode>.generate(
    count,
    (_) => readProjectedNode(r),
    growable: false,
  );
}

/// Decodes a binary projected node-list payload produced by Rust `encode_projected_nodes`.
List<EngineNode> decodeProjectedNodesBin(Uint8List bytes) {
  final r = BinReader(bytes);
  final nodes = readProjectedNodes(r);
  r.finish();
  return nodes;
}
