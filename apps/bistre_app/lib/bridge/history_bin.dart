import 'dart:typed_data';

import 'bin_reader.dart';
import 'engine_harness_records.dart';
import 'engine_thread_records.dart';
import 'engine_todo_context_records.dart';

const List<String> _kNodeRoles = <String>[
  'system',
  'user',
  'assistant',
  'tool',
];
const List<String> _kMentionKinds = <String>[
  'file',
  'diff',
  'memory',
  'thread',
  'mcp',
];

String readNodeRole(BinReader r) => r.readTagOr(_kNodeRoles, 'unknown');

String readThreadMode(BinReader r) => r.readU8() == 1 ? 'plan' : 'act';

String readMentionKindBin(BinReader r) =>
    r.readTagOr(_kMentionKinds, 'unknown');

/// Reads a single `ThreadSummary` from an active [BinReader].
EngineThread readThreadSummary(BinReader r) => EngineThread(
  id: r.readString(),
  workspaceId: r.readString(),
  title: r.readString(),
  mode: readThreadMode(r),
  topic: r.readString(),
  assistantId: r.readString(),
  isPinned: r.readBool(),
  activeHeadNodeId: r.readOptString(),
  providerIdOverride: r.readOptString(),
  modelIdOverride: r.readOptString(),
  systemPromptOverride: r.readOptString(),
  temperatureMilli: r.readOptU32(),
  maxOutputTokens: r.readOptU32(),
  topPMilli: r.readOptU32(),
  createdAtMs: r.readI64(),
  updatedAtMs: r.readI64(),
);

/// Decodes a single binary `ThreadSummary` payload produced by Rust `encode_thread_summary`.
EngineThread decodeThreadBin(Uint8List bytes) =>
    decodeBinFull(bytes, readThreadSummary);

/// Reads a length-prefixed `ThreadSummary` list from an active [BinReader].
List<EngineThread> readThreadSummaries(BinReader r) =>
    r.readList(readThreadSummary);

/// Decodes a binary `list_threads` payload produced by Rust `encode_thread_summaries`.
List<EngineThread> decodeThreadsBin(Uint8List bytes) =>
    decodeBinList(bytes, readThreadSummary);

EngineTreeOutlineNode _readTreeOutlineNode(BinReader r) =>
    EngineTreeOutlineNode(
      id: r.readString(),
      parentId: r.readOptString(),
      role: readNodeRole(r),
      preview: r.readString(),
      createdAtMs: r.readI64(),
    );

/// Reads a length-prefixed `TreeOutlineNode` list from an active [BinReader].
List<EngineTreeOutlineNode> readTreeOutline(BinReader r) =>
    r.readList(_readTreeOutlineNode);

/// Decodes a binary `list_tree_outline` payload produced by Rust `encode_tree_outline`.
List<EngineTreeOutlineNode> decodeTreeOutlineBin(Uint8List bytes) =>
    decodeBinList(bytes, _readTreeOutlineNode);

EngineNodeAttachment _readProjectedAttachment(BinReader r) =>
    EngineNodeAttachment(
      name: r.readString(),
      mimeType: r.readString(),
      sizeBytes: r.readU64(),
      blobRelPath: r.readString(),
    );

EngineContextChip _readTaggedContextChip(BinReader r) => EngineContextChip(
  kind: readMentionKindBin(r),
  target: r.readString(),
  label: r.readString(),
  truncated: r.readBool(),
);

EngineContextChip _readStringContextChip(BinReader r) => EngineContextChip(
  kind: r.readString(),
  target: r.readString(),
  label: r.readString(),
  truncated: r.readBool(),
);

List<EngineContextChip> readContextChipsBin(
  BinReader r, {
  bool tagKind = true,
}) => r.readList(tagKind ? _readTaggedContextChip : _readStringContextChip);

/// Reads a single UI-projected node from an active [BinReader].
EngineNode readProjectedNode(BinReader r, {bool tagEnums = true}) => EngineNode(
  id: r.readString(),
  threadId: r.readString(),
  parentId: r.readOptString(),
  role: tagEnums ? readNodeRole(r) : r.readString(),
  content: r.readString(),
  providerMetaJson: r.readOptString(),
  createdAtMs: r.readI64(),
  attachments: r.readList(_readProjectedAttachment),
  contextChips: readContextChipsBin(r, tagKind: tagEnums),
  interrupted: r.readBool(),
  truncated: r.readBool(),
);

/// Decodes a single binary UI-projected node produced by Rust `encode_projected_node`.
EngineNode decodeProjectedNodeBin(Uint8List bytes) =>
    decodeBinFull(bytes, readProjectedNode);

/// Reads a length-prefixed UI-projected node list from an active [BinReader].
List<EngineNode> readProjectedNodes(BinReader r) =>
    r.readList(readProjectedNode);

/// Decodes a binary projected node-list payload produced by Rust `encode_projected_nodes`.
List<EngineNode> decodeProjectedNodesBin(Uint8List bytes) =>
    decodeBinList(bytes, readProjectedNode);
