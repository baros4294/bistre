import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart' show EngineNodeAttachment;
import '../../../bridge/display_frame.dart'
    show
        DiffDisplayFrame,
        DiffLineKind,
        ProjectedDiffLine,
        ProjectedSplitDiffRow,
        projectDiffFrameOrNull;
import '../../../design/controls/bistre_action_row.dart';
import '../../../design/controls/focusable_horizontal_scroller.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'tool_diff_blocks.dart';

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

/// Projects unified diff text into a [DiffDisplayFrame] via Rust FFI, with a
/// minimal line-split fallback only when the native library is unavailable.
DiffDisplayFrame _projectDiffFrame(String diffText) {
  final native = projectDiffFrameOrNull(diffText);
  if (native != null) return native;
  final rawLines = diffText.split('\n');
  final lines = <ProjectedDiffLine>[
    for (final l in rawLines)
      ProjectedDiffLine(kind: _fallbackKind(l), text: l),
  ];
  final splitRows = <ProjectedSplitDiffRow>[
    for (final l in lines)
      ProjectedSplitDiffRow(
        left: l.text,
        right: l.kind == DiffLineKind.header || l.kind == DiffLineKind.hunk
            ? null
            : l.text,
        leftKind: l.kind,
        rightKind: l.kind,
        isHeader: l.kind == DiffLineKind.header || l.kind == DiffLineKind.hunk,
      ),
  ];
  var added = 0, removed = 0;
  for (final l in lines) {
    switch (l.kind) {
      case DiffLineKind.added:
        added++;
      case DiffLineKind.removed:
        removed++;
      case DiffLineKind.header ||
          DiffLineKind.hunk ||
          DiffLineKind.context ||
          DiffLineKind.unknown:
        break;
    }
  }
  return DiffDisplayFrame(
    added: added,
    removed: removed,
    lines: lines,
    splitRows: splitRows,
  );
}

DiffLineKind _fallbackKind(String line) {
  if (line.startsWith('@@')) return DiffLineKind.hunk;
  if (line.startsWith('+++') ||
      line.startsWith('---') ||
      line.startsWith('diff ') ||
      line.startsWith('index ')) {
    return DiffLineKind.header;
  }
  if (line.startsWith('+')) return DiffLineKind.added;
  if (line.startsWith('-')) return DiffLineKind.removed;
  return DiffLineKind.context;
}

/// Pairs a unified diff into side-by-side rows via Rust's diff projector.
List<SplitDiffRow> pairSplitDiffRows(String diffText) => <SplitDiffRow>[
  for (final r in _projectDiffFrame(diffText).splitRows)
    (left: r.left, right: r.right, header: r.isHeader),
];

/// Counts added (`+`) and removed (`-`) content lines in a unified diff via Rust.
({int added, int removed}) diffLineCounts(String diffText) {
  final frame = _projectDiffFrame(diffText);
  return (added: frame.added, removed: frame.removed);
}

/// Formats the new-file line span from unified diff hunk headers (e.g. `L120-128`),
/// or `null` when no hunk header is present.
String? diffLineRangeLabel(String? diffText) {
  if (diffText == null || diffText.isEmpty) return null;
  return _projectDiffFrame(diffText).lineRange;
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
final _diffFrameMemo = _TimelineMemoLru<DiffDisplayFrame>();
final _outputMemo = _TimelineMemoLru<Object?>();
final _allMemos = <_TimelineMemoLru<dynamic>>[
  _argsMemo,
  _diffFrameMemo,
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

/// Memoized Rust-projected [DiffDisplayFrame] keyed by `(callId, payloadHash)`.
DiffDisplayFrame memoizedDiffFrame(String callId, String diffText) =>
    _diffFrameMemo.resolve(callId, diffText, (s) {
      _debugDiffParseCount++;
      return _projectDiffFrame(s);
    });

List<String> memoizedDiffLines(String callId, String diffText) => <String>[
  for (final l in memoizedDiffFrame(callId, diffText).lines) l.text,
];

List<SplitDiffRow> memoizedSplitDiffRows(String callId, String diffText) =>
    <SplitDiffRow>[
      for (final r in memoizedDiffFrame(callId, diffText).splitRows)
        (left: r.left, right: r.right, header: r.isHeader),
    ];

({int added, int removed}) memoizedDiffLineCounts(
  String callId,
  String diffText,
) {
  final frame = memoizedDiffFrame(callId, diffText);
  return (added: frame.added, removed: frame.removed);
}

/// Borderless tabular `+N -M` diff stat readout shared by diff headers and file rails.
Widget buildDiffLineCountsBadge(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  ({int added, int removed}) counts,
) => bistreRow([
  for (final (n, k, col) in [
    (counts.added, L10nKey.toolDiffAdded, theme.statusOk),
    (counts.removed, L10nKey.toolDiffRemoved, theme.statusErr),
  ])
    if (n > 0)
      InkText.caption(
        l10n.t(k, {'count': n}),
        color: col,
        fontWeight: FontWeight.w600,
        tabularFigures: true,
      ),
], spacing: 6);

class ToolDiffViewer extends StatefulWidget {
  const ToolDiffViewer({
    super.key,
    required this.diffText,
    this.callId = '',
    this.filePath,
    this.maxHeight = 260,
    this.horizontalScroll = false,
    this.fillHeight = false,
    this.splitMode,
    this.showModeToggle = true,
    this.frameless = false,
    this.showLineCounts = true,
    this.showHeader = true,
    this.enableContextFolds = false,
    this.focusedHunkIndex,
    this.reduceMotionOverride = false,
  });

  final String diffText, callId;
  final String? filePath;
  final double maxHeight;
  final bool horizontalScroll,
      fillHeight,
      showModeToggle,
      frameless,
      showLineCounts,
      showHeader,
      enableContextFolds,
      reduceMotionOverride;
  final bool? splitMode;
  final int? focusedHunkIndex;

  @override
  State<ToolDiffViewer> createState() => _ToolDiffViewerState();
}

String? _extractDiffFilePath(List<ProjectedDiffLine> lines) {
  for (final l in lines) {
    if (l.kind != DiffLineKind.header) continue;
    final t = l.text.trim();
    if (t.startsWith('+++ ') || t.startsWith('--- ')) {
      var p = t.substring(4).trim();
      if (p == '/dev/null') continue;
      if (p.startsWith('a/') || p.startsWith('b/')) p = p.substring(2);
      if (p.isNotEmpty) return p;
    }
  }
  return null;
}

bool _isRedundantFileHeader(String text, DiffLineKind kind) =>
    kind == DiffLineKind.header &&
    (text.startsWith('--- ') ||
        text.startsWith('+++ ') ||
        text.startsWith('diff ') ||
        text.startsWith('index '));

class _ToolDiffViewerState extends State<ToolDiffViewer> {
  bool _split = false;
  final Set<String> _expandedFolds = <String>{};
  final Map<int, GlobalKey> _hunkKeys = <int, GlobalKey>{};

  @override
  void didUpdateWidget(covariant ToolDiffViewer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.callId != widget.callId ||
        oldWidget.diffText != widget.diffText) {
      _expandedFolds.clear();
      _hunkKeys.clear();
    }
    if (oldWidget.focusedHunkIndex != widget.focusedHunkIndex &&
        widget.focusedHunkIndex != null) {
      final targetIdx = widget.focusedHunkIndex!;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final ctx = _hunkKeys[targetIdx]?.currentContext;
        if (ctx == null) return;
        final reduce = BistreMotion.shouldReduceMotion(
          context,
          reduceMotionOverride: widget.reduceMotionOverride,
        );
        Scrollable.ensureVisible(
          ctx,
          alignment: 0.12,
          duration: reduce ? Duration.zero : BistreMotion.micro,
          curve: BistreMotion.easeOut,
        ).ignore();
      });
    }
  }

  void _toggleFold(String foldId) => setState(() {
    if (!_expandedFolds.remove(foldId)) _expandedFolds.add(foldId);
  });

  GlobalKey _keyForHunk(int idx) => _hunkKeys.putIfAbsent(idx, GlobalKey.new);

  void _copyText(String text) =>
      unawaited(Clipboard.setData(ClipboardData(text: text)));

  Widget _buildCardHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    bool split, {
    required String? filePath,
    required bool showSplitToggle,
  }) {
    final c = widget.showLineCounts
        ? memoizedDiffLineCounts(widget.callId, widget.diffText)
        : null;
    final hasCounts = c != null && (c.added > 0 || c.removed > 0);
    return DecoratedBox(
      key: const ValueKey('tool_diff_header'),
      decoration: BoxDecoration(
        color: widget.frameless
            ? theme.bgSurface.withValues(alpha: theme.isDark ? 0.50 : 0.42)
            : theme.bgSurface,
        border: Border(
          bottom: BorderSide(
            color: theme.reducedEffects
                ? theme.borderControl
                : theme.borderHairline,
          ),
        ),
      ),
      child:
          (widget.frameless
                  ? BistreSpacing.steb(16, 6, 12, 6)
                  : BistreSpacing.steb(10, 5, 8, 5))
              .pad(
                bistreRow(
                  [
                    bistreRow([
                      if (filePath != null && filePath.isNotEmpty) ...[
                        BistreUiIcon.document.glyph(12, theme.inkMuted),
                        InkText.caption(
                          filePath,
                          color: theme.inkPrimary,
                          fontWeight: FontWeight.w500,
                          singleLine: true,
                          textDirection: TextDirection.ltr,
                        ).flexible,
                      ],
                      if (hasCounts) buildDiffLineCountsBadge(theme, l10n, c),
                    ], spacing: 8).exp,
                    if (widget.diffText.isNotEmpty)
                      BistreCopyIconButton(
                        key: const ValueKey<String>('tool_diff_copy_button'),
                        dimension: 24,
                        size: 12,
                        color: theme.inkSecondary,
                        copiedColor: theme.statusOk,
                        deferChrome: true,
                        semanticsLabel: l10n.t(L10nKey.chatActionCopy),
                        copiedSemanticsLabel: l10n.t(L10nKey.chatActionCopied),
                        onCopy: () => _copyText(widget.diffText),
                      ),
                    if (showSplitToggle)
                      EngravedButton(
                        key: const ValueKey('tool_diff_mode_toggle'),
                        label: l10n.t(
                          split
                              ? L10nKey.toolDiffUnified
                              : L10nKey.toolDiffSplit,
                        ),
                        compact: true,
                        borderless: widget.frameless,
                        onPressed: () => setState(() => _split = !split),
                      ),
                  ],
                  spacing: 6,
                  max: true,
                ),
              ),
    );
  }

  Widget _buildDiffViewport(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    bool split,
    bool showSplitToggle,
    double rowExtent,
    double viewportWidth,
  ) {
    final frame = memoizedDiffFrame(widget.callId, widget.diffText);
    final explicitPath = widget.filePath?.trim() ?? '';
    final effectivePath = explicitPath.isNotEmpty
        ? explicitPath
        : _extractDiffFilePath(frame.lines);
    final showHeader =
        widget.showHeader &&
        !widget.fillHeight &&
        (showSplitToggle ||
            (effectivePath != null && effectivePath.isNotEmpty));
    final hideFileHeaders =
        (showHeader || !widget.showHeader) &&
        effectivePath != null &&
        effectivePath.isNotEmpty;
    final rawSplitRows = split
        ? (hideFileHeaders
              ? frame.splitRows
                    .where(
                      (r) =>
                          !(r.isHeader &&
                              _isRedundantFileHeader(r.left ?? '', r.leftKind)),
                    )
                    .toList(growable: false)
              : frame.splitRows)
        : const <ProjectedSplitDiffRow>[];
    final rawUnifiedLines = split
        ? const <ProjectedDiffLine>[]
        : (hideFileHeaders
              ? frame.lines
                    .where((l) => !_isRedundantFileHeader(l.text, l.kind))
                    .toList(growable: false)
              : frame.lines);
    final plan = split
        ? buildSplitDiffBlocks(
            rawSplitRows,
            enableContextFolds: widget.enableContextFolds,
          )
        : buildUnifiedDiffBlocks(
            rawUnifiedLines,
            enableContextFolds: widget.enableContextFolds,
          );
    final blocks = plan.blocks;
    final itemCount = blocks.length;
    final hPad = widget.frameless ? 0.0 : 6.0;
    final minLineWidth = math.max(0.0, viewportWidth - hPad * 2);
    final reduce = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    final listBody = !split && widget.horizontalScroll
        ? SingleChildScrollView(
            padding: widget.frameless ? BistreSpacing.symV(4) : EdgeInsets.zero,
            child: FocusableHorizontalScroller(
              fadeColor: theme.bgCanvas,
              padding: EdgeInsetsDirectional.all(hPad),
              borderRadius: widget.frameless
                  ? BorderRadius.zero
                  : BistreRadius.control,
              child: ConstrainedBox(
                constraints: BoxConstraints(minWidth: minLineWidth),
                child: IntrinsicWidth(
                  child: bistreColumn([
                    for (final b in blocks)
                      _buildBlock(
                        b,
                        theme,
                        l10n,
                        frame.lines,
                        rowExtent: rowExtent,
                        unwrapped: true,
                        reduce: reduce,
                      ),
                  ], max: true),
                ),
              ),
            ),
          )
        : ListView.builder(
            padding: BistreSpacing.symV(4),
            itemExtent: widget.enableContextFolds ? null : rowExtent,
            addAutomaticKeepAlives: false,
            addRepaintBoundaries: false,
            itemCount: itemCount,
            itemBuilder: (_, index) => _buildBlock(
              blocks[index],
              theme,
              l10n,
              frame.lines,
              rowExtent: rowExtent,
              unwrapped: false,
              reduce: reduce,
            ),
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
    final transitionedInner = RepaintBoundary(
      child: FolioSwitchTransition(
        transitionKey: 'diff_mode:$split',
        beginOpacity: 0.25,
        duration: BistreMotion.micro,
        reduceMotionOverride: widget.reduceMotionOverride,
        child: inner,
      ),
    );
    final viewportHeight = math.min(
      widget.maxHeight,
      itemCount * rowExtent + 8.0,
    );
    final cardBg = theme.isDark ? theme.bgCanvas : theme.bgElevated;
    final body = bistreColumn([
      if (showHeader)
        _buildCardHeader(
          theme,
          l10n,
          split,
          filePath: effectivePath,
          showSplitToggle: showSplitToggle,
        ),
      SizedBox(height: viewportHeight, child: transitionedInner),
    ]);
    if (widget.frameless) {
      final dividerColor = theme.reducedEffects
          ? theme.borderControl
          : theme.borderHairline;
      return DecoratedBox(
        decoration: BoxDecoration(
          color: theme.surfaceWash(
            theme.bgCanvas,
            darkAlpha: 0.65,
            lightAlpha: 0.55,
          ),
          border: Border(
            top: BorderSide(color: dividerColor),
            bottom: BorderSide(color: dividerColor),
          ),
        ),
        child: body,
      );
    }
    return bistrePanel(
      cardBg,
      radius: BistreRadius.control,
      border: theme.reducedEffects ? theme.borderControl : theme.borderHairline,
      child: ClipRRect(borderRadius: BistreRadius.control, child: body),
    );
  }

  Widget _buildBlock(
    DiffDisplayBlock block,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    List<ProjectedDiffLine> allLines, {
    required double rowExtent,
    required bool unwrapped,
    required bool reduce,
  }) => switch (block) {
    DiffUnifiedLineBlock() => _buildUnifiedLine(
      block,
      theme,
      l10n,
      allLines,
      unwrapped: unwrapped,
      reduce: reduce,
    ),
    DiffSplitRowBlock() => _buildSplitRow(
      block,
      theme,
      l10n,
      allLines,
      rowExtent: rowExtent,
      reduce: reduce,
    ),
    DiffContextFoldBlock() => DiffContextFoldSection(
      foldId: block.id,
      lineCount: block.lineCount,
      expanded: _expandedFolds.contains(block.id),
      reduceMotionOverride: widget.reduceMotionOverride,
      onToggle: () => _toggleFold(block.id),
      bodyBuilder: (_) => bistreColumn([
        for (final u in block.unifiedLines)
          _diffLine(
            u.line.text,
            u.line.kind,
            theme,
            lineNumber: u.lineNumber,
            unwrapped: unwrapped,
          ),
        for (final s in block.splitRows)
          _splitDiffRowView(
            s.row,
            theme,
            rowExtent: rowExtent,
            oldLine: s.oldLine,
            newLine: s.newLine,
          ),
      ], max: true),
    ),
  };

  Widget _buildUnifiedLine(
    DiffUnifiedLineBlock block,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    List<ProjectedDiffLine> allLines, {
    required bool unwrapped,
    required bool reduce,
  }) {
    final hunkIdx = block.hunkIndex;
    final focused = hunkIdx != null && hunkIdx == widget.focusedHunkIndex;
    final line = _diffLine(
      block.line.text,
      block.line.kind,
      theme,
      lineNumber: block.lineNumber,
      unwrapped: unwrapped,
      focusedHunk: focused,
      reduceMotion: reduce,
      hunkIndex: hunkIdx,
      onCopyHunk: hunkIdx == null
          ? null
          : () => _copyText(extractDiffHunkText(allLines, hunkIdx)),
      copyHunkLabel: l10n.t(L10nKey.chatActionCopy),
      copiedHunkLabel: l10n.t(L10nKey.chatActionCopied),
    );
    return hunkIdx == null
        ? line
        : KeyedSubtree(key: _keyForHunk(hunkIdx), child: line);
  }

  Widget _buildSplitRow(
    DiffSplitRowBlock block,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    List<ProjectedDiffLine> allLines, {
    required double rowExtent,
    required bool reduce,
  }) {
    final hunkIdx = block.hunkIndex;
    final focused = hunkIdx != null && hunkIdx == widget.focusedHunkIndex;
    final rowWidget = block.row.isHeader
        ? _diffLine(
            block.row.left ?? '',
            block.row.leftKind,
            theme,
            focusedHunk: focused,
            reduceMotion: reduce,
            hunkIndex: hunkIdx,
            onCopyHunk: hunkIdx == null
                ? null
                : () => _copyText(extractDiffHunkText(allLines, hunkIdx)),
            copyHunkLabel: l10n.t(L10nKey.chatActionCopy),
            copiedHunkLabel: l10n.t(L10nKey.chatActionCopied),
          )
        : _splitDiffRowView(
            block.row,
            theme,
            rowExtent: rowExtent,
            oldLine: block.oldLine,
            newLine: block.newLine,
          );
    return hunkIdx == null
        ? rowWidget
        : KeyedSubtree(key: _keyForHunk(hunkIdx), child: rowWidget);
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
          constraints.maxWidth.isFinite ? constraints.maxWidth : 0,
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

Widget _splitDiffRowView(
  ProjectedSplitDiffRow row,
  BistreThemeData theme, {
  required double rowExtent,
  int? oldLine,
  int? newLine,
}) {
  Widget cell(String? line, DiffLineKind kind, int? lineNumber) =>
      (line == null
              ? const SizedBox.shrink()
              : _diffLine(line, kind, theme, lineNumber: lineNumber))
          .exp;
  return SizedBox(
    height: rowExtent,
    child: bistreRow(
      [
        cell(row.left, row.leftKind, oldLine),
        SizedBox(width: 1, child: ColoredBox(color: theme.borderHairline)),
        cell(row.right, row.rightKind, newLine),
      ],
      max: true,
      crossAxisAlignment: CrossAxisAlignment.stretch,
    ),
  );
}

Widget _diffLine(
  String line,
  DiffLineKind kind,
  BistreThemeData theme, {
  int? lineNumber,
  bool unwrapped = false,
  bool focusedHunk = false,
  bool reduceMotion = false,
  int? hunkIndex,
  VoidCallback? onCopyHunk,
  String? copyHunkLabel,
  String? copiedHunkLabel,
}) {
  final pal = resolveDiffLinePalette(theme, kind, focusedHunk: focusedHunk);
  final codeStyle = BistreTypography.codeBlock(
    pal.codeColor,
    config: theme.typography,
  );
  final hasSign =
      (kind == DiffLineKind.added || kind == DiffLineKind.removed) &&
      line.isNotEmpty;
  final textWidget = Text.rich(
    hasSign
        ? TextSpan(
            children: <InlineSpan>[
              TextSpan(
                text: line.substring(0, 1),
                style: codeStyle.copyWith(
                  color: pal.signColor,
                  fontWeight: FontWeight.w700,
                ),
              ),
              TextSpan(text: line.substring(1), style: codeStyle),
            ],
          )
        : TextSpan(
            text: line,
            style: kind == DiffLineKind.hunk
                ? codeStyle.copyWith(
                    fontWeight: focusedHunk ? FontWeight.w600 : FontWeight.w500,
                    fontFeatures: const <FontFeature>[
                      FontFeature.tabularFigures(),
                    ],
                  )
                : codeStyle,
          ),
    maxLines: unwrapped ? null : 1,
    overflow: unwrapped ? TextOverflow.visible : TextOverflow.ellipsis,
    softWrap: !unwrapped,
  ).align(AlignmentDirectional.centerStart);

  final codeCell = BistreSpacing.steb(
    lineNumber != null ? 8 : (pal.stripe != null ? 9 : 11),
    2,
    10,
    2,
  ).pad(textWidget);
  final rowChild = bistreRow([
    if (lineNumber != null)
      SelectionContainer.disabled(
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: pal.gutterBg,
            border: BorderDirectional(end: BorderSide(color: pal.dividerColor)),
          ),
          child: SizedBox(
            width: 38,
            child: BistreSpacing.only(e: 7).pad(
              Text(
                '$lineNumber',
                textAlign: TextAlign.end,
                maxLines: 1,
                style: codeStyle.copyWith(
                  color: theme.reducedEffects
                      ? theme.inkSecondary
                      : theme.inkMuted,
                  fontSize: (codeStyle.fontSize ?? 13) - 1,
                  fontFeatures: const <FontFeature>[
                    FontFeature.tabularFigures(),
                  ],
                ),
              ).align(AlignmentDirectional.centerEnd),
            ),
          ),
        ),
      ),
    unwrapped ? codeCell : codeCell.exp,
    if (kind == DiffLineKind.hunk && onCopyHunk != null && hunkIndex != null)
      BistreSpacing.only(e: 6).pad(
        BistreCopyIconButton(
          key: ValueKey<String>('diff_copy_hunk_$hunkIndex'),
          size: 11,
          dimension: 20,
          color: pal.codeColor,
          copiedColor: theme.statusOk,
          deferChrome: true,
          semanticsLabel: copyHunkLabel ?? 'Copy',
          copiedSemanticsLabel: copiedHunkLabel ?? 'Copied',
          onCopy: onCopyHunk,
        ),
      ),
  ], max: !unwrapped);
  final decoration = BoxDecoration(
    color: pal.bg,
    border: kind == DiffLineKind.hunk
        ? BorderDirectional(
            top: BorderSide(color: pal.dividerColor),
            bottom: BorderSide(color: pal.dividerColor),
            start: pal.stripe != null
                ? BorderSide(color: pal.stripe!, width: pal.stripeWidth)
                : BorderSide.none,
          )
        : (pal.stripe != null
              ? BorderDirectional(
                  start: BorderSide(color: pal.stripe!, width: pal.stripeWidth),
                )
              : null),
  );
  if (kind == DiffLineKind.hunk && !reduceMotion) {
    return EaseDecoration(decoration: decoration, child: rowChild);
  }
  return DecoratedBox(decoration: decoration, child: rowChild);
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
