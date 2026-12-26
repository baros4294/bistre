import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart' show EngineNodeAttachment;
import '../../../design/controls/focusable_horizontal_scroller.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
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

  ToolActivityEntry _copy({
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

  /// This row with capped payload fields (the timeline keeps bounded copies).
  ToolActivityEntry copyWithPayloads({
    String? argumentsJson,
    String? outputText,
    String? diffText,
  }) => _copy(
    argumentsJson: argumentsJson,
    outputText: outputText,
    diffText: diffText,
  );

  ToolActivityEntry withStatus(String next) => _copy(status: next);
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
  final rows = <SplitDiffRow>[], removed = <String>[], added = <String>[];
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
    const hdr = ['@@', '+++', '---', 'diff ', 'index '];
    if (hdr.any(line.startsWith)) {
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
  var added = 0, removed = 0;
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
  int? minStart, maxEnd;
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

/// Bounded 64-entry LRU cache keyed by `(callId, payloadHash, length)`.
final class _TimelineMemoLru<V> {
  static const int maxEntries = 64;
  final _map = <(String, int, int), ({String raw, V value})>{};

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

final _argsMemo = _TimelineMemoLru<Map<String, Object?>>();
final _diffLinesMemo = _TimelineMemoLru<List<String>>();
final _splitDiffMemo = _TimelineMemoLru<List<SplitDiffRow>>();
final _diffCountsMemo = _TimelineMemoLru<({int added, int removed})>();
final _outputMemo = _TimelineMemoLru<Object?>();
final _allMemos = <_TimelineMemoLru<dynamic>>[
  _argsMemo,
  _diffLinesMemo,
  _splitDiffMemo,
  _diffCountsMemo,
  _outputMemo,
];

int _debugDiffParseCount = 0, _debugArgsDecodeCount = 0;

@visibleForTesting
int get debugDiffParseCount => _debugDiffParseCount;

@visibleForTesting
int get debugArgsDecodeCount => _debugArgsDecodeCount;

@visibleForTesting
int get debugTimelineMemoEntries =>
    _allMemos.fold(0, (sum, m) => sum + m.length);

/// Clears bounded timeline JSON/diff memoization caches (called on OS memory pressure).
void clearTimelineMemoCaches() {
  for (final m in _allMemos) {
    m.clear();
  }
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
    this.horizontalScroll = false,
    this.fillHeight = false,
    this.splitMode,
    this.showModeToggle = true,
  });

  final String diffText, callId;
  final double maxHeight;
  final bool horizontalScroll, fillHeight, showModeToggle;
  final bool? splitMode;

  @override
  State<ToolDiffViewer> createState() => _ToolDiffViewerState();
}

class _ToolDiffViewerState extends State<ToolDiffViewer> {
  bool _split = false;

  Widget _buildCardHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    bool split,
  ) {
    final c = memoizedDiffLineCounts(widget.callId, widget.diffText);
    return DecoratedBox(
      key: const ValueKey('tool_diff_header'),
      decoration: BoxDecoration(
        color: theme.bgSurface,
        border: Border(bottom: BorderSide(color: theme.borderHairline)),
      ),
      child: BistreSpacing.steb(10, 4, 6, 4).pad(
        bistreRow(
          [
            bistreRow([
              for (final (n, k, col) in [
                (c.added, L10nKey.toolDiffAdded, theme.statusOk),
                (c.removed, L10nKey.toolDiffRemoved, theme.statusErr),
              ])
                if (n > 0)
                  InkText.caption(
                    l10n.t(k, {'count': n}),
                    color: col,
                    tabularFigures: true,
                  ),
            ], spacing: 6).exp,
            EngravedButton(
              key: const ValueKey('tool_diff_mode_toggle'),
              label: l10n.t(
                split ? L10nKey.toolDiffUnified : L10nKey.toolDiffSplit,
              ),
              compact: true,
              onPressed: () => setState(() => _split = !split),
            ),
          ],
          spacing: 8,
          max: true,
        ),
      ),
    );
  }

  Widget _buildDiffViewport(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    bool split,
    bool showHeader,
    double rowExtent,
  ) {
    final splitRows = split
        ? memoizedSplitDiffRows(widget.callId, widget.diffText)
        : const <SplitDiffRow>[];
    final unifiedLines = split
        ? const <String>[]
        : memoizedDiffLines(widget.callId, widget.diffText);
    final itemCount = split ? splitRows.length : unifiedLines.length;
    final listBody = !split && widget.horizontalScroll
        ? SingleChildScrollView(
            child: FocusableHorizontalScroller(
              fadeColor: theme.bgCanvas,
              padding: const EdgeInsetsDirectional.all(8),
              borderRadius: BistreRadius.control,
              child: IntrinsicWidth(
                child: bistreColumn([
                  for (final line in unifiedLines)
                    _diffLine(line, theme, unwrapped: true),
                ], max: true),
              ),
            ),
          )
        : ListView.builder(
            padding: const EdgeInsetsDirectional.all(8),
            itemExtent: rowExtent,
            addAutomaticKeepAlives: false,
            addRepaintBoundaries: false,
            itemCount: itemCount,
            itemBuilder: (_, index) {
              if (!split) return _diffLine(unifiedLines[index], theme);
              final row = splitRows[index];
              return row.header
                  ? _diffLine(row.left ?? '', theme)
                  : _splitDiffRowView(row, theme);
            },
          );
    final inner = Directionality(
      textDirection: TextDirection.ltr,
      child: split && widget.fillHeight
          ? bistreColumn([
              _splitDiffColumnHeader(theme, l10n),
              listBody.exp,
            ], max: true)
          : listBody,
    );
    if (widget.fillHeight) {
      return ColoredBox(color: theme.bgCanvas, child: inner).exp;
    }
    final viewportHeight = math.min(
      widget.maxHeight,
      itemCount * rowExtent + 16.0,
    );
    return bistrePanel(
      theme.bgSurface.withValues(alpha: theme.isDark ? 0.55 : 0.42),
      radius: BistreRadius.control,
      border: theme.borderHairline,
      child: ClipRRect(
        borderRadius: BistreRadius.control,
        child: bistreColumn([
          if (showHeader) _buildCardHeader(theme, l10n, split),
          SizedBox(height: viewportHeight, child: inner),
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final scale = textScaleOf(context);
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
        final split = canSplit && (widget.splitMode ?? _split);
        final body = _buildDiffViewport(
          theme,
          l10n,
          split,
          canSplit && widget.showModeToggle && !widget.fillHeight,
          rowExtent,
        );
        return widget.fillHeight ? bistreColumn([body], max: true) : body;
      },
    );
  }
}

Widget _splitDiffColumnHeader(
  BistreThemeData theme,
  BistreLocalizationController l10n,
) {
  final pad = BistreSpacing.xy(10, 6);
  return DecoratedBox(
    decoration: BoxDecoration(
      color: theme.bgElevated,
      border: Border(bottom: BorderSide(color: theme.borderHairline)),
    ),
    child: IntrinsicHeight(
      child: bistreRow(
        [
          pad.pad(InkText.caption(l10n.t(L10nKey.toolDiffOriginal))).exp,
          SizedBox(width: 1, child: ColoredBox(color: theme.borderHairline)),
          pad.pad(InkText.caption(l10n.t(L10nKey.toolDiffModified))).exp,
        ],
        max: true,
        crossAxisAlignment: CrossAxisAlignment.stretch,
      ),
    ),
  );
}

Widget _splitDiffRowView(SplitDiffRow row, BistreThemeData theme) {
  Widget cell(String? line) =>
      (line == null ? const SizedBox.shrink() : _diffLine(line, theme)).exp;
  return bistreRow(
    [
      cell(row.left),
      SizedBox(width: 1, child: ColoredBox(color: theme.borderHairline)),
      cell(row.right),
    ],
    max: true,
    crossAxisAlignment: CrossAxisAlignment.stretch,
  );
}

Widget _diffLine(String line, BistreThemeData theme, {bool unwrapped = false}) {
  final isAdd = line.startsWith('+') && !line.startsWith('+++');
  final isDel = line.startsWith('-') && !line.startsWith('---');
  final isHunk = line.startsWith('@@');
  final (bg, fg, stripe) = isAdd
      ? (theme.statusOk.withValues(alpha: 0.12), theme.statusOk, theme.statusOk)
      : isDel
      ? (
          theme.statusErr.withValues(alpha: 0.12),
          theme.statusErr,
          theme.statusErr,
        )
      : isHunk
      ? (
          theme.accentBrass.withValues(alpha: theme.isDark ? 0.10 : 0.06),
          theme.accentBrass,
          theme.accentBrass.withValues(alpha: 0.45),
        )
      : (theme.bgCanvas.withValues(alpha: 0), theme.inkSecondary, null);
  return DecoratedBox(
    decoration: BoxDecoration(
      color: bg,
      border: stripe != null
          ? BorderDirectional(start: BorderSide(color: stripe, width: 2.5))
          : null,
    ),
    child: BistreSpacing.steb(stripe != null ? 8 : 10, 1.5, 8, 1.5).pad(
      InkText(
        line,
        role: InkTextRole.codeBlock,
        color: fg,
        singleLine: !unwrapped,
        softWrap: unwrapped ? false : null,
      ).align(AlignmentDirectional.centerStart),
    ),
  );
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
