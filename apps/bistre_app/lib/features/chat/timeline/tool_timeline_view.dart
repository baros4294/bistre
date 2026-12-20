import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart' show EngineNodeAttachment;
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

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
    this.attachments = const <EngineNodeAttachment>[],
  });

  final String id;
  final String toolName;
  final String summary;

  /// One of: `running`, `completed`, `failed`, `awaiting_approval`.
  final String status;
  final String argumentsJson;
  final String riskTier;
  final String outputText;
  final String? diffText;
  final String? checkpointId;
  final int durationMs;

  /// The chat and run that own this call; approvals are answered to exactly this run.
  final String threadId;
  final String runId;

  /// Attachments produced by this tool call (e.g. workspace images returned by `read`).
  final List<EngineNodeAttachment> attachments;

  /// This row with its output replaced (the timeline keeps a capped copy).
  ToolActivityEntry copyWithOutput(String output) => ToolActivityEntry(
    id: id,
    toolName: toolName,
    summary: summary,
    status: status,
    argumentsJson: argumentsJson,
    riskTier: riskTier,
    outputText: output,
    diffText: diffText,
    checkpointId: checkpointId,
    durationMs: durationMs,
    threadId: threadId,
    runId: runId,
    attachments: attachments,
  );

  ToolActivityEntry withStatus(String next) => ToolActivityEntry(
    id: id,
    toolName: toolName,
    summary: summary,
    status: next,
    argumentsJson: argumentsJson,
    riskTier: riskTier,
    outputText: outputText,
    diffText: diffText,
    checkpointId: checkpointId,
    durationMs: durationMs,
    threadId: threadId,
    runId: runId,
    attachments: attachments,
  );
}

/// The row name of a step's thinking in a checklist (never a tool's name: tools are
/// `snake_case` verbs or `mcp__` names).
const String kThinkingRow = 'thinking';

/// Effective width (logical px ÷ text scale) from which wide layouts offer the Split diff toggle.
const double kSplitDiffMinWidth = BistreBreakpoints.splitDiffMin;

/// One side-by-side diff row: `left` is the old line (context or removal), `right` the new line
/// (context or addition); file and hunk headers span both columns.
typedef SplitDiffRow = ({String? left, String? right, bool header});

/// Pairs a unified diff into side-by-side rows: each run of removals is aligned with the run of
/// additions that follows it, and context lines appear on both sides. Every source line appears
/// exactly once (context lines once per side).
List<SplitDiffRow> pairSplitDiffRows(String diffText) {
  final rows = <SplitDiffRow>[];
  final removed = <String>[];
  final added = <String>[];
  void flush() {
    final n = removed.length > added.length ? removed.length : added.length;
    for (var i = 0; i < n; i++) {
      rows.add((
        left: i < removed.length ? removed[i] : null,
        right: i < added.length ? added[i] : null,
        header: false,
      ));
    }
    removed.clear();
    added.clear();
  }

  for (final line in diffText.split('\n')) {
    final isHeader =
        line.startsWith('@@') ||
        line.startsWith('+++') ||
        line.startsWith('---') ||
        line.startsWith('diff ') ||
        line.startsWith('index ');
    if (isHeader) {
      flush();
      rows.add((left: line, right: null, header: true));
    } else if (line.startsWith('-')) {
      if (added.isNotEmpty) flush();
      removed.add(line);
    } else if (line.startsWith('+')) {
      added.add(line);
    } else {
      flush();
      rows.add((left: line, right: line, header: false));
    }
  }
  flush();
  return rows;
}

/// Counts added (`+`) and removed (`-`) content lines in a unified diff,
/// ignoring file header markers (`+++` and `---`).
({int added, int removed}) diffLineCounts(String diffText) {
  var added = 0;
  var removed = 0;
  for (final line in diffText.split('\n')) {
    if (line.startsWith('+') && !line.startsWith('+++')) {
      added++;
    } else if (line.startsWith('-') && !line.startsWith('---')) {
      removed++;
    }
  }
  return (added: added, removed: removed);
}

final RegExp _hunkHeaderRe = RegExp(r'^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@');

/// Formats the new-file line span from unified diff hunk headers (e.g. `L120-128`),
/// or `null` when no hunk header is present.
String? diffLineRangeLabel(String? diffText) {
  if (diffText == null || diffText.isEmpty) return null;
  int? minStart;
  int? maxEnd;
  for (final line in diffText.split('\n')) {
    final m = _hunkHeaderRe.firstMatch(line);
    if (m == null) continue;
    final start = int.tryParse(m.group(1) ?? '');
    if (start == null) continue;
    final count = int.tryParse(m.group(2) ?? '') ?? 1;
    final end = count <= 1 ? start : start + count - 1;
    if (minStart == null || start < minStart) minStart = start;
    if (maxEnd == null || end > maxEnd) maxEnd = end;
  }
  if (minStart == null || maxEnd == null) return null;
  return minStart == maxEnd ? 'L$minStart' : 'L$minStart-$maxEnd';
}

/// Bounded 64-entry LRU cache keyed by `(callId, payloadHash, length)` (`A-099`).
final class _TimelineMemoLru<V> {
  static const int maxEntries = 64;
  final Map<(String, int, int), ({String raw, V value})> _map =
      <(String, int, int), ({String raw, V value})>{};

  int get length => _map.length;
  void clear() => _map.clear();

  V resolve(String callId, String raw, V Function(String) compute) {
    final key = (callId, raw.hashCode, raw.length);
    final hit = _map.remove(key);
    if (hit != null && hit.raw == raw) {
      _map[key] = hit;
      return hit.value;
    }
    final value = compute(raw);
    if (_map.length >= maxEntries) _map.remove(_map.keys.first);
    _map[key] = (raw: raw, value: value);
    return value;
  }
}

final _TimelineMemoLru<Map<String, Object?>> _argsMemo =
    _TimelineMemoLru<Map<String, Object?>>();
final _TimelineMemoLru<List<String>> _diffLinesMemo =
    _TimelineMemoLru<List<String>>();
final _TimelineMemoLru<List<SplitDiffRow>> _splitDiffMemo =
    _TimelineMemoLru<List<SplitDiffRow>>();
final _TimelineMemoLru<({int added, int removed})> _diffCountsMemo =
    _TimelineMemoLru<({int added, int removed})>();
final _TimelineMemoLru<Object?> _outputMemo = _TimelineMemoLru<Object?>();

int _debugDiffParseCount = 0;

@visibleForTesting
int get debugDiffParseCount => _debugDiffParseCount;

@visibleForTesting
int get debugTimelineMemoEntries =>
    _argsMemo.length +
    _diffLinesMemo.length +
    _splitDiffMemo.length +
    _diffCountsMemo.length +
    _outputMemo.length;

/// Clears bounded timeline JSON/diff memoization caches (called on OS memory pressure).
void clearTimelineMemoCaches() {
  _argsMemo.clear();
  _diffLinesMemo.clear();
  _splitDiffMemo.clear();
  _diffCountsMemo.clear();
  _outputMemo.clear();
  _debugDiffParseCount = 0;
}

/// Memoized JSON decode of tool call `argumentsJson` keyed by `(callId, payloadHash)`.
Map<String, Object?> memoizedDecodeToolArgs(String callId, String raw) {
  if (raw.trim().isEmpty) return const <String, Object?>{};
  return _argsMemo.resolve(callId, raw, (s) {
    try {
      final v = jsonDecode(s);
      return v is Map<String, Object?> ? v : const <String, Object?>{};
    } on FormatException {
      return const <String, Object?>{};
    }
  });
}

/// Memoizes parsed structured tool output (e.g. web search hits) keyed by `(callId, payloadHash)`.
V memoizedToolOutput<V>(String callId, String raw, V Function(String) parse) {
  if (raw.isEmpty) return parse(raw);
  return _outputMemo.resolve(callId, raw, (s) => parse(s)) as V;
}

List<String> memoizedDiffLines(String callId, String diffText) =>
    _diffLinesMemo.resolve(callId, diffText, (s) {
      _debugDiffParseCount++;
      return s.split('\n');
    });

List<SplitDiffRow> memoizedSplitDiffRows(String callId, String diffText) =>
    _splitDiffMemo.resolve(callId, diffText, (s) {
      _debugDiffParseCount++;
      return pairSplitDiffRows(s);
    });

({int added, int removed}) memoizedDiffLineCounts(
  String callId,
  String diffText,
) => _diffCountsMemo.resolve(callId, diffText, diffLineCounts);

class ToolDiffViewer extends StatefulWidget {
  const ToolDiffViewer({
    super.key,
    required this.diffText,
    this.callId = '',
    this.maxHeight = 260,
  });

  final String diffText;
  final String callId;
  final double maxHeight;

  @override
  State<ToolDiffViewer> createState() => _ToolDiffViewerState();
}

class _ToolDiffViewerState extends State<ToolDiffViewer> {
  bool _split = false;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final scale = MediaQuery.textScalerOf(context).scale(1);
    final rowExtent = math.max(
      22.0,
      (((theme.typography.baseFontSizePx - 1).clamp(11.0, 24.0) * 1.55) *
                  scale +
              6.0)
          .ceilToDouble(),
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final canSplit = constraints.maxWidth / scale >= kSplitDiffMinWidth;
        final split = canSplit && _split;
        final splitRows = split
            ? memoizedSplitDiffRows(widget.callId, widget.diffText)
            : const <SplitDiffRow>[];
        final unifiedLines = split
            ? const <String>[]
            : memoizedDiffLines(widget.callId, widget.diffText);
        final itemCount = split ? splitRows.length : unifiedLines.length;
        final viewportHeight = math.min(
          widget.maxHeight,
          itemCount * rowExtent + 16.0,
        );
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (canSplit)
              Align(
                alignment: AlignmentDirectional.centerEnd,
                child: Padding(
                  padding: const EdgeInsetsDirectional.only(bottom: 6),
                  child: EngravedButton(
                    label: split
                        ? l10n.t(L10nKey.toolDiffUnified)
                        : l10n.t(L10nKey.toolDiffSplit),
                    compact: true,
                    onPressed: () => setState(() => _split = !split),
                  ),
                ),
              ),
            SizedBox(
              height: viewportHeight,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: theme.bgCanvas,
                  borderRadius: BistreRadius.control,
                  border: Border.all(color: theme.borderHairline),
                ),
                // Diffs are source code: always left-to-right, even in RTL chats.
                child: Directionality(
                  textDirection: TextDirection.ltr,
                  child: ListView.builder(
                    padding: const EdgeInsetsDirectional.all(8),
                    itemExtent: rowExtent,
                    addAutomaticKeepAlives: false,
                    addRepaintBoundaries: false,
                    itemCount: itemCount,
                    itemBuilder: (_, index) {
                      if (split) {
                        final row = splitRows[index];
                        return row.header
                            ? _DiffLine(line: row.left ?? '', theme: theme)
                            : _SplitDiffRowView(row: row, theme: theme);
                      }
                      return _DiffLine(line: unifiedLines[index], theme: theme);
                    },
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _SplitDiffRowView extends StatelessWidget {
  const _SplitDiffRowView({required this.row, required this.theme});

  final SplitDiffRow row;
  final BistreThemeData theme;

  @override
  Widget build(BuildContext context) {
    Widget cell(String? line) => Expanded(
      child: line == null
          ? const SizedBox.shrink()
          : _DiffLine(line: line, theme: theme),
    );
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        cell(row.left),
        SizedBox(width: 1, child: ColoredBox(color: theme.borderHairline)),
        cell(row.right),
      ],
    );
  }
}

class _DiffLine extends StatelessWidget {
  const _DiffLine({required this.line, required this.theme});

  final String line;
  final BistreThemeData theme;

  @override
  Widget build(BuildContext context) {
    final isAdd = line.startsWith('+') && !line.startsWith('+++');
    final isDel = line.startsWith('-') && !line.startsWith('---');
    final isHunk = line.startsWith('@@');

    final bg = isAdd
        ? theme.statusOk.withValues(alpha: 0.12)
        : isDel
        ? theme.statusErr.withValues(alpha: 0.12)
        : null;
    final fg = isAdd
        ? theme.statusOk
        : isDel
        ? theme.statusErr
        : isHunk
        ? theme.accentBrass
        : theme.inkSecondary;

    return ColoredBox(
      color: bg ?? theme.bgCanvas.withValues(alpha: 0),
      child: Padding(
        padding: const EdgeInsetsDirectional.symmetric(
          horizontal: 6,
          vertical: 1,
        ),
        child: Align(
          alignment: AlignmentDirectional.centerStart,
          child: InkText(
            line,
            role: InkTextRole.codeBlock,
            color: fg,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ),
    );
  }
}

/// Each tool's own icon, so a row says what kind of work it was at a glance.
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
