import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/display_frame.dart'
    show DiffLineKind, ProjectedDiffLine, ProjectedSplitDiffRow;
import '../../../design/controls/bistre_action_row.dart';
import '../../../design/controls/focusable_horizontal_scroller.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'tool_diff_blocks.dart';
import 'tool_timeline_model.dart';

export 'tool_timeline_model.dart';

part 'tool_diff_rows.dart';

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
    final t = l.kind == DiffLineKind.header ? l.text.trim() : '';
    if (!t.startsWith('+++ ') && !t.startsWith('--- ')) continue;
    var p = t.substring(4).trim();
    if (p.startsWith('a/') || p.startsWith('b/')) p = p.substring(2);
    if (p.isNotEmpty && p != '/dev/null') return p;
  }
  return null;
}

bool _isRedundantFileHeader(String text, DiffLineKind kind) =>
    kind == DiffLineKind.header &&
    const ['--- ', '+++ ', 'diff ', 'index '].any(text.startsWith);

int _maxDiffLineNumber(List<DiffDisplayBlock> blocks) {
  var maxLine = 1;
  for (final b in blocks) {
    switch (b) {
      case DiffUnifiedLineBlock(:final lineNumber):
        if (lineNumber != null && lineNumber > maxLine) maxLine = lineNumber;
      case DiffSplitRowBlock(:final oldLine, :final newLine):
        if (oldLine != null && oldLine > maxLine) maxLine = oldLine;
        if (newLine != null && newLine > maxLine) maxLine = newLine;
      case DiffContextFoldBlock(:final unifiedLines, :final splitRows):
        for (final u in unifiedLines) {
          if (u.lineNumber != null && u.lineNumber! > maxLine) {
            maxLine = u.lineNumber!;
          }
        }
        for (final s in splitRows) {
          if (s.oldLine != null && s.oldLine! > maxLine) maxLine = s.oldLine!;
          if (s.newLine != null && s.newLine! > maxLine) maxLine = s.newLine!;
        }
    }
  }
  return maxLine;
}

double _measureCompactDiffGutterWidth(
  BistreThemeData theme,
  TextScaler textScaler,
  int maxLineNumber,
) {
  final digits = math.max(1, maxLineNumber.toString().length);
  final codeStyle = BistreTypography.codeBlock(
    theme.inkMuted,
    config: theme.typography,
  );
  final style = codeStyle.copyWith(
    fontSize: (codeStyle.fontSize ?? 13) - 1,
    fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
  );
  final probe = TextPainter(
    text: TextSpan(text: '0' * digits, style: style),
    textDirection: TextDirection.ltr,
    textScaler: textScaler,
    maxLines: 1,
  );
  try {
    probe.layout();
    // Matches `StreamingCodeMetrics.gutterPadL` (6) + `gutterPadR` (7) + 1 px divider.
    return 6.0 + probe.width.ceilToDouble() + 7.0 + 1.0;
  } finally {
    probe.dispose();
  }
}

typedef _DiffCtx = ({
  BistreThemeData t,
  BistreLocalizationController l,
  double rowExtent,
  double gutterW,
  bool reduce,
});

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
      _scrollFocusedHunkIntoView(widget.focusedHunkIndex!);
    }
  }

  void _scrollFocusedHunkIntoView(int targetIdx) {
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

  void _toggleFold(String foldId) => setState(() {
    if (!_expandedFolds.remove(foldId)) _expandedFolds.add(foldId);
  });

  void _copyText(String text) =>
      unawaited(Clipboard.setData(ClipboardData(text: text)));

  Widget _wrapHunkKey(int? hunkIdx, Widget child) => hunkIdx == null
      ? child
      : KeyedSubtree(
          key: _hunkKeys.putIfAbsent(hunkIdx, GlobalKey.new),
          child: child,
        );

  DiffBlocksPlan _buildPlan(
    List<ProjectedDiffLine> lines,
    List<ProjectedSplitDiffRow> splitRows, {
    required bool split,
    required bool hideFileHeaders,
  }) => split
      ? buildSplitDiffBlocks([
          for (final r in splitRows)
            if (!hideFileHeaders ||
                !(r.isHeader &&
                    _isRedundantFileHeader(r.left ?? '', r.leftKind)))
              r,
        ], enableContextFolds: widget.enableContextFolds)
      : buildUnifiedDiffBlocks([
          for (final l in lines)
            if (!hideFileHeaders || !_isRedundantFileHeader(l.text, l.kind)) l,
        ], enableContextFolds: widget.enableContextFolds);

  Widget _buildBlock(
    _DiffCtx d,
    DiffDisplayBlock block,
    List<ProjectedDiffLine> allLines, {
    required bool unwrapped,
  }) {
    Widget diffLine(
      String text,
      DiffLineKind kind, {
      int? lineNumber,
      int? hunkIdx,
      bool unwrap = false,
    }) => _wrapHunkKey(
      hunkIdx,
      _buildDiffLineRow(
        d.t,
        d.l,
        line: text,
        kind: kind,
        lineNumber: lineNumber,
        gutterWidth: d.gutterW,
        rowExtent: unwrap ? null : d.rowExtent,
        unwrapped: unwrap,
        focusedHunk: hunkIdx != null && hunkIdx == widget.focusedHunkIndex,
        reduceMotion: d.reduce,
        hunkIndex: hunkIdx,
        onCopyHunk: hunkIdx == null
            ? null
            : () => _copyText(extractDiffHunkText(allLines, hunkIdx)),
      ),
    );
    Widget splitRow(ProjectedSplitDiffRow r, int? o, int? n) =>
        _buildSplitDiffRow(
          d.t,
          d.l,
          r,
          d.rowExtent,
          gutterWidth: d.gutterW,
          oldLine: o,
          newLine: n,
        );
    return switch (block) {
      DiffUnifiedLineBlock() => diffLine(
        block.line.text,
        block.line.kind,
        lineNumber: block.lineNumber,
        hunkIdx: block.hunkIndex,
        unwrap: unwrapped,
      ),
      DiffSplitRowBlock() =>
        block.row.isHeader
            ? diffLine(
                block.row.left ?? '',
                block.row.leftKind,
                hunkIdx: block.hunkIndex,
              )
            : _wrapHunkKey(
                block.hunkIndex,
                splitRow(block.row, block.oldLine, block.newLine),
              ),
      DiffContextFoldBlock() => DiffContextFoldSection(
        foldId: block.id,
        lineCount: block.lineCount,
        expanded: _expandedFolds.contains(block.id),
        reduceMotionOverride: widget.reduceMotionOverride,
        onToggle: () => _toggleFold(block.id),
        bodyBuilder: (_) => bistreColumn([
          for (final u in block.unifiedLines)
            diffLine(
              u.line.text,
              u.line.kind,
              lineNumber: u.lineNumber,
              unwrap: unwrapped,
            ),
          for (final s in block.splitRows)
            splitRow(s.row, s.oldLine, s.newLine),
        ], max: true),
      ),
    };
  }

  Widget _buildScrollBody(
    _DiffCtx d,
    List<DiffDisplayBlock> blocks,
    List<ProjectedDiffLine> allLines, {
    required bool split,
    required double viewportWidth,
  }) {
    Widget item(DiffDisplayBlock b, {required bool unwrap}) =>
        _buildBlock(d, b, allLines, unwrapped: unwrap);
    if (!split && widget.horizontalScroll) {
      final maxLen = allLines.fold(0, (m, l) => math.max(m, l.text.length));
      final charW =
          (d.t.typography.baseFontSizePx - 1).clamp(11.0, 24.0) *
          textScaleOf(context);
      final contentW = math.max(
        math.max(0.0, viewportWidth),
        (maxLen * charW + d.gutterW + 48.0).ceilToDouble(),
      );
      return SingleChildScrollView(
        padding: EdgeInsets.zero,
        child: FocusableHorizontalScroller(
          fadeColor: d.t.bgCanvas,
          padding: EdgeInsetsDirectional.zero,
          borderRadius: widget.frameless
              ? BorderRadius.zero
              : BistreRadius.control,
          child: SizedBox(
            width: contentW,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [for (final b in blocks) item(b, unwrap: true)],
            ),
          ),
        ),
      );
    }
    return ListView.builder(
      padding: EdgeInsets.zero,
      itemExtent: widget.enableContextFolds ? null : d.rowExtent,
      addAutomaticKeepAlives: false,
      addRepaintBoundaries: false,
      itemCount: blocks.length,
      itemBuilder: (_, index) => item(blocks[index], unwrap: false),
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
    final hasPath = effectivePath != null && effectivePath.isNotEmpty;
    final showHeader =
        widget.showHeader && !widget.fillHeight && (showSplitToggle || hasPath);
    final blocks = _buildPlan(
      frame.lines,
      frame.splitRows,
      split: split,
      hideFileHeaders: (showHeader || !widget.showHeader) && hasPath,
    ).blocks;
    final maxLine = _maxDiffLineNumber(blocks);
    final d = (
      t: theme,
      l: l10n,
      rowExtent: rowExtent,
      gutterW: _measureCompactDiffGutterWidth(
        theme,
        MediaQuery.textScalerOf(context),
        maxLine,
      ),
      reduce: BistreMotion.shouldReduceMotion(
        context,
        reduceMotionOverride: widget.reduceMotionOverride,
      ),
    );
    final listBody = _buildScrollBody(
      d,
      blocks,
      frame.lines,
      split: split,
      viewportWidth: viewportWidth,
    );
    final inner = Directionality(
      textDirection: TextDirection.ltr,
      child: split && widget.fillHeight
          ? bistreColumn([
              _buildSplitDiffColumnHeader(theme, l10n),
              listBody.exp,
            ], max: true)
          : listBody,
    );
    if (widget.fillHeight) {
      return ColoredBox(color: theme.bgCanvas, child: inner).exp;
    }
    final viewportHeight = math.min(
      widget.maxHeight,
      blocks.length * rowExtent,
    );
    final body = bistreColumn([
      if (showHeader)
        _buildDiffCardHeader(
          theme,
          l10n,
          filePath: effectivePath,
          counts: widget.showLineCounts
              ? (added: frame.added, removed: frame.removed)
              : null,
          frameless: widget.frameless,
          split: split,
          showSplitToggle: showSplitToggle,
          onCopyDiff: widget.diffText.isNotEmpty
              ? () => _copyText(widget.diffText)
              : null,
          onToggleSplit: () => setState(() => _split = !split),
        ),
      SizedBox(
        height: viewportHeight,
        child: RepaintBoundary(child: inner),
      ),
    ]);
    final borderColor = _diffDivider(theme);
    if (widget.frameless) {
      return FolioSurface(
        backgroundColor: theme.surfaceWash(
          theme.bgCanvas,
          darkAlpha: 0.65,
          lightAlpha: 0.55,
        ),
        bordered: false,
        padding: EdgeInsetsDirectional.zero,
        borderRadius: 0,
        child: body,
      );
    }
    return ClipRRect(
      borderRadius: BistreRadius.control,
      child: DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: BoxDecoration(
          borderRadius: BistreRadius.control,
          border: Border.all(color: borderColor),
        ),
        child: ColoredBox(
          color: theme.isDark ? theme.bgCanvas : theme.bgElevated,
          child: body,
        ),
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
          constraints.maxWidth.isFinite ? constraints.maxWidth : 0,
        );
        return widget.fillHeight ? bistreColumn([body], max: true) : body;
      },
    );
  }
}
