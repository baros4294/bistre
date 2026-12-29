import 'dart:convert';

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../../../bridge/bistre_engine.dart' show EngineNodeAttachment;
import '../../../bridge/display_frame.dart'
    show
        DiffDisplayFrame,
        DiffLineKind,
        ProjectedDiffLine,
        ProjectedSplitDiffRow,
        projectDiffFrameOrNull;
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../platform/host_memory.dart' show BoundedByteLruCache;

/// Immutable representation of a workspace or MCP tool activity row inside a run.
class ToolActivityEntry {
  const ToolActivityEntry({
    required this.id,
    required this.toolName,
    required this.summary,
    required this.status,
    this.argumentsJson = '',
    this.riskTier = 'tier0_read_only',
    this.outputText = '',
    this.diffText,
    this.checkpointId,
    this.durationMs = 0,
    this.threadId = '',
    this.runId = '',
    this.allowlistPrefix,
    this.attachments = const <EngineNodeAttachment>[],
  });

  final String id, toolName, summary, status, argumentsJson;
  final String riskTier, outputText, threadId, runId;
  final String? diffText, checkpointId;
  final int durationMs;

  /// Verified direct-argv shell command prefix eligible for local workspace allowlisting.
  final String? allowlistPrefix;
  final List<EngineNodeAttachment> attachments;

  /// This row with capped payload fields (the timeline keeps bounded copies).
  ToolActivityEntry copyWithPayloads({
    String? status,
    String? argumentsJson,
    String? outputText,
    String? diffText,
  }) => ToolActivityEntry(
    id: id,
    toolName: toolName,
    summary: summary,
    status: status ?? this.status,
    argumentsJson: argumentsJson ?? this.argumentsJson,
    riskTier: riskTier,
    outputText: outputText ?? this.outputText,
    diffText: diffText ?? this.diffText,
    checkpointId: checkpointId,
    durationMs: durationMs,
    threadId: threadId,
    runId: runId,
    allowlistPrefix: allowlistPrefix,
    attachments: attachments,
  );

  ToolActivityEntry withStatus(String next) => copyWithPayloads(status: next);
}

/// The row name of a step's thinking in a checklist (never a tool's name: tools are
/// `snake_case` verbs or `mcp__` names).
const String kThinkingRow = 'thinking';

/// Effective width (logical px / text scale) from which wide layouts offer the Split diff toggle.
const double kSplitDiffMinWidth = BistreBreakpoints.splitDiffMin;

/// One side-by-side diff row: `left` is the old line (context or removal), `right` the new line
/// (context or addition); file and hunk headers span both columns.
typedef SplitDiffRow = ({String? left, String? right, bool header});

DiffLineKind _fallbackKind(String line) {
  if (line.startsWith('@@')) return DiffLineKind.hunk;
  if (line.startsWith('+++') ||
      line.startsWith('---') ||
      line.startsWith('diff ') ||
      line.startsWith('index ')) {
    return DiffLineKind.header;
  }
  return line.startsWith('+')
      ? DiffLineKind.added
      : line.startsWith('-')
      ? DiffLineKind.removed
      : DiffLineKind.context;
}

/// Projects unified diff text into a [DiffDisplayFrame] via Rust FFI, with a
/// single-pass line-split fallback when the native library is unavailable.
DiffDisplayFrame projectDiffFrame(String diffText) {
  final native = projectDiffFrameOrNull(diffText);
  if (native != null) return native;
  final lines = <ProjectedDiffLine>[];
  final splitRows = <ProjectedSplitDiffRow>[];
  var added = 0, removed = 0;
  for (final raw in diffText.split('\n')) {
    final kind = _fallbackKind(raw);
    final isHeader = kind == DiffLineKind.header || kind == DiffLineKind.hunk;
    if (kind == DiffLineKind.added) added++;
    if (kind == DiffLineKind.removed) removed++;
    lines.add(ProjectedDiffLine(kind: kind, text: raw));
    splitRows.add(
      ProjectedSplitDiffRow(
        left: raw,
        right: isHeader ? null : raw,
        leftKind: kind,
        rightKind: kind,
        isHeader: isHeader,
      ),
    );
  }
  return DiffDisplayFrame(
    added: added,
    removed: removed,
    lines: lines,
    splitRows: splitRows,
  );
}

/// Pairs a unified diff into side-by-side rows via Rust's diff projector.
List<SplitDiffRow> pairSplitDiffRows(String diffText) => <SplitDiffRow>[
  for (final r in projectDiffFrame(diffText).splitRows)
    (left: r.left, right: r.right, header: r.isHeader),
];

/// Formats the new-file line span from unified diff hunk headers (for example `L120-128`),
/// or `null` when no hunk header is present.
String? diffLineRangeLabel(String? diffText) =>
    (diffText == null || diffText.isEmpty)
    ? null
    : projectDiffFrame(diffText).lineRange;

/// Bounded LRU cache keyed by `(callId, payloadHash, length)` backed by
/// [BoundedByteLruCache] and registered with `IdleMemoryManager`.
final class _TimelineMemoLru<V> {
  _TimelineMemoLru({
    required String name,
    required int maxEntries,
    required int maxBytes,
    int Function(String raw, V value)? estimateBytes,
  }) : _estimateBytes = estimateBytes,
       _cache =
           BoundedByteLruCache<(String, int, int), ({String raw, V value})>(
             name: name,
             maxEntries: maxEntries,
             maxBytes: maxBytes,
           );

  final int Function(String raw, V value)? _estimateBytes;
  final BoundedByteLruCache<(String, int, int), ({String raw, V value})> _cache;

  int get length => _cache.length;
  int get currentBytes => _cache.currentBytes;
  void clear() => _cache.clear();

  V resolve(String callId, String raw, V Function(String) compute) {
    final key = (callId, raw.hashCode, raw.length);
    final hit = _cache.get(key);
    if (hit != null && hit.raw == raw) return hit.value;
    final value = compute(raw);
    final bytes = _estimateBytes?.call(raw, value) ?? (raw.length * 2 + 128);
    _cache.put(key, (raw: raw, value: value), bytes: bytes);
    return value;
  }
}

final _argsMemo = _TimelineMemoLru<Map<String, Object?>>(
  name: 'timeline_args_memo',
  maxEntries: 32,
  maxBytes: 64 * 1024,
);
final _diffFrameMemo = _TimelineMemoLru<DiffDisplayFrame>(
  name: 'timeline_diff_memo',
  maxEntries: 32,
  maxBytes: 128 * 1024,
  estimateBytes: (raw, frame) =>
      raw.length * 2 +
      128 +
      frame.lines.length * 48 +
      frame.splitRows.length * 64,
);
final _outputMemo = _TimelineMemoLru<Object?>(
  name: 'timeline_output_memo',
  maxEntries: 32,
  maxBytes: 64 * 1024,
);

int _debugDiffParseCount = 0;
int _debugArgsDecodeCount = 0;

@visibleForTesting
int get debugDiffParseCount => _debugDiffParseCount;

@visibleForTesting
int get debugArgsDecodeCount => _debugArgsDecodeCount;

@visibleForTesting
int get debugTimelineMemoEntries =>
    _argsMemo.length + _diffFrameMemo.length + _outputMemo.length;

@visibleForTesting
int get debugTimelineMemoBytes =>
    _argsMemo.currentBytes +
    _diffFrameMemo.currentBytes +
    _outputMemo.currentBytes;

/// Clears bounded timeline JSON/diff memoization caches (called on OS memory pressure).
void clearTimelineMemoCaches() {
  _argsMemo.clear();
  _diffFrameMemo.clear();
  _outputMemo.clear();
  _debugDiffParseCount = _debugArgsDecodeCount = 0;
}

/// Memoized JSON decode of tool call `argumentsJson` keyed by `(callId, payloadHash)`.
Map<String, Object?> memoizedDecodeToolArgs(String callId, String raw) {
  if (raw.trim().isEmpty) return const <String, Object?>{};
  return _argsMemo.resolve(callId, raw, (s) {
    _debugArgsDecodeCount++;
    try {
      final v = jsonDecode(s);
      return v is Map<String, Object?> ? v : const <String, Object?>{};
    } on FormatException {
      return const <String, Object?>{};
    }
  });
}

/// Memoizes parsed structured tool output (for example web search hits) keyed by `(callId, payloadHash)`.
V memoizedToolOutput<V>(String callId, String raw, V Function(String) parse) {
  if (raw.isEmpty) return parse(raw);
  return _outputMemo.resolve(callId, raw, (s) => parse(s)) as V;
}

/// Memoized Rust-projected [DiffDisplayFrame] keyed by `(callId, payloadHash)`.
DiffDisplayFrame memoizedDiffFrame(String callId, String diffText) =>
    _diffFrameMemo.resolve(callId, diffText, (s) {
      _debugDiffParseCount++;
      return projectDiffFrame(s);
    });

({int added, int removed}) memoizedDiffLineCounts(
  String callId,
  String diffText,
) {
  final frame = memoizedDiffFrame(callId, diffText);
  return (added: frame.added, removed: frame.removed);
}

/// Returns the semantic icon representing a workspace or MCP tool name.
BistreUiIcon toolIconFor(String toolName) {
  final t = toolName.toLowerCase();
  if (t.startsWith('mcp')) return BistreUiIcon.mcpPlug;
  return switch (t) {
    'read_file' || 'read' || 'view' || 'history_open' => BistreUiIcon.document,
    'edit_file' ||
    'write_file' ||
    'edit' ||
    'write' ||
    'fs_write' ||
    'fs_multi_edit' ||
    'fs_move' => BistreUiIcon.edit,
    'fs_delete' => BistreUiIcon.trash,
    'fs_list' => BistreUiIcon.folder,
    'agent_delegate' => BistreUiIcon.branchTree,
    'grep' ||
    'glob' ||
    'search' ||
    'find' ||
    'history_search' => BistreUiIcon.search,
    'web_fetch' || 'web_search' || 'fetch' => BistreUiIcon.globe,
    'memory' || 'remember' => BistreUiIcon.memory,
    kThinkingRow => BistreUiIcon.think,
    _ => BistreUiIcon.terminal,
  };
}
