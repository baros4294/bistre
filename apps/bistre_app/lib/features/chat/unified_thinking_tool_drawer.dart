import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../design/bistre_icons.dart';
import '../../design/bistre_theme.dart';
import '../../design/disclosure_reveal.dart';
import '../../design/ink_primitives.dart';
import '../../design/press_feedback.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import 'markdown_folio_view.dart';
import 'plain_preview.dart';
import 'tool_timeline_view.dart';
import 'turn_timeline.dart';

/// Unified Thinking + Tool activity drawer (Parchment v2.6.0 parity).
///
/// Combines all reasoning traces (`Thought #N`) and tool calls of one assistant turn into a
/// single collapsible container with:
/// - Compact live peek (`minHeight: 72`) when collapsed while streaming
/// - Automatic open when any tool is `awaiting_approval`
/// - Quiet folding of consecutive completed read-only tools (`Read N`, `Fetched N`, `Searched N`)
/// - Tail-window cap (`12` steps live, `24` completed) with `Show all`
/// - Bounded 6-line scrollable tool output preview + diff/Rewind + inline 4-level approvals
class UnifiedThinkingToolDrawer extends StatefulWidget {
  const UnifiedThinkingToolDrawer({
    super.key,
    required this.steps,
    this.liveThinking = '',
    this.totalDurationMs = 0,
    this.isStreaming = false,
    this.hasSignature = false,
    this.autoCollapse = true,
    this.renderMath = true,
    this.foldCodeBlocks = false,
    this.reduceMotionOverride = false,
    required this.onCopyCode,
    this.onQuoteThinking,
    this.onApproveOnce,
    this.onApproveChat,
    this.onDeny,
    this.onStop,
    this.onRewindCheckpoint,
  });

  final List<TurnTimelineStep> steps;
  final String liveThinking;
  final int totalDurationMs;
  final bool isStreaming;
  final bool hasSignature;
  final bool autoCollapse;
  final bool renderMath;
  final bool foldCodeBlocks;
  final bool reduceMotionOverride;
  final ValueChanged<String> onCopyCode;
  final ValueChanged<String>? onQuoteThinking;
  final ValueChanged<String>? onApproveOnce;
  final ValueChanged<String>? onApproveChat;
  final ValueChanged<String>? onDeny;
  final ValueChanged<String>? onStop;
  final ValueChanged<String>? onRewindCheckpoint;

  @override
  State<UnifiedThinkingToolDrawer> createState() =>
      _UnifiedThinkingToolDrawerState();
}

class _UnifiedThinkingToolDrawerState extends State<UnifiedThinkingToolDrawer> {
  late bool _expanded = widget.isStreaming
      ? false
      : !widget.autoCollapse &&
            (widget.steps.isNotEmpty || widget.liveThinking.trim().isNotEmpty);
  bool _userToggled = false;
  bool _showAllSteps = false;

  bool get _hasPendingApproval => widget.steps.any(
    (s) => s is ToolTimelineStep && s.entry.status == 'awaiting_approval',
  );

  @override
  void didUpdateWidget(covariant UnifiedThinkingToolDrawer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isStreaming &&
        !widget.isStreaming &&
        widget.autoCollapse &&
        !_userToggled) {
      _expanded = false;
    } else if (!widget.isStreaming &&
        oldWidget.autoCollapse != widget.autoCollapse &&
        !_userToggled) {
      _expanded = !widget.autoCollapse;
    }
  }

  List<TurnTimelineStep> _allSteps() {
    final cleanLive = widget.liveThinking.trim();
    if (cleanLive.isEmpty) return widget.steps;
    final thoughtCount =
        widget.steps.whereType<ThoughtTimelineStep>().length + 1;
    return <TurnTimelineStep>[
      ...widget.steps,
      ThoughtTimelineStep(
        id: 'live:thought:$thoughtCount',
        index: thoughtCount,
        text: cleanLive,
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final all = _allSteps();
    if (all.isEmpty) return const SizedBox.shrink();

    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final effectiveOpen = _expanded || _hasPendingApproval;
    final toolCount = all.whereType<ToolTimelineStep>().length;
    final hasTools = toolCount > 0;

    final durLabel = _formatDuration(widget.totalDurationMs, l10n);
    final headerLabel = widget.isStreaming
        ? (hasTools
              ? l10n.t(L10nKey.chatPeekWorkedForSteps, <String, Object?>{
                  'duration': durLabel,
                  'count': all.length,
                })
              : l10n.t(L10nKey.chatThinkingLabel))
        : (hasTools
              ? l10n.t(L10nKey.chatPeekWorkedForSteps, <String, Object?>{
                  'duration': durLabel,
                  'count': all.length,
                })
              : (widget.totalDurationMs > 0
                    ? l10n.t(L10nKey.chatThinkingSeconds, <String, Object?>{
                        'seconds': (widget.totalDurationMs / 1000.0)
                            .ceil()
                            .clamp(1, 86400),
                      })
                    : l10n.t(L10nKey.chatThinkingLabel)));

    final peek = widget.isStreaming && !effectiveOpen
        ? extractLatestAgentPeek(
            steps: widget.steps,
            liveThinking: widget.liveThinking,
          )
        : null;

    return Padding(
      padding: const EdgeInsetsDirectional.only(bottom: BistreSpacing.s8),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: theme.bgSurface.withValues(alpha: 0.72),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: _hasPendingApproval
                ? theme.accentWax.withValues(alpha: 0.65)
                : theme.borderHairline,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            _buildHeader(theme, l10n, headerLabel, hasTools, effectiveOpen),
            if (peek != null &&
                (peek.headline.isNotEmpty || peek.preview.isNotEmpty))
              _buildCollapsedLivePeek(theme, peek),
            DisclosureReveal(
              open: effectiveOpen,
              child: Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(12, 0, 12, 10),
                child: _buildExpandedBody(theme, l10n, all),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    String label,
    bool hasTools,
    bool open,
  ) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: PressFeedback(
        pressScale: kRowPressScale,
        hoverScale: 1,
        child: Semantics(
          button: true,
          toggled: open,
          label: label,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => setState(() {
              _userToggled = true;
              _expanded = !open;
            }),
            child: Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(12, 8, 10, 8),
              child: Row(
                children: [
                  AnimatedRotation(
                    turns: open ? 0.25 : 0.0,
                    duration: BistreMotion.overlayDuration(
                      context,
                      reduceMotionOverride: widget.reduceMotionOverride,
                    ),
                    child: BistreIcon(
                      BistreUiIcon.chevronEnd,
                      size: 13,
                      color: theme.inkMuted,
                    ),
                  ),
                  const SizedBox(width: 6),
                  if (widget.isStreaming)
                    Padding(
                      padding: const EdgeInsetsDirectional.only(end: 6),
                      child: SizedBox.square(
                        dimension: 7,
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: _hasPendingApproval
                                ? theme.accentWax
                                : theme.accentBrass,
                            shape: BoxShape.circle,
                          ),
                        ),
                      ),
                    )
                  else
                    Padding(
                      padding: const EdgeInsetsDirectional.only(end: 6),
                      child: BistreIcon(
                        hasTools
                            ? BistreUiIcon.sliders
                            : BistreUiIcon.assistant,
                        size: 13,
                        color: theme.accentBrass,
                      ),
                    ),
                  Expanded(
                    child: InkText(
                      label,
                      role: InkTextRole.captionMeta,
                      color: theme.inkSecondary,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (widget.hasSignature) ...[
                    const SizedBox(width: 6),
                    BistreIcon(
                      BistreUiIcon.shield,
                      size: 12,
                      color: theme.inkMuted,
                    ),
                    const SizedBox(width: 3),
                    InkText(
                      l10n.t(L10nKey.chatPeekSignatureVerified),
                      role: InkTextRole.captionMeta,
                      color: theme.inkMuted,
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildCollapsedLivePeek(
    BistreThemeData theme,
    LiveAgentPeekInfo peek,
  ) {
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 72),
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(14, 0, 14, 10),
        child: DecoratedBox(
          decoration: BoxDecoration(
            border: BorderDirectional(
              start: BorderSide(
                color: theme.accentBrass.withValues(alpha: 0.45),
                width: 2,
              ),
            ),
          ),
          child: Padding(
            padding: const EdgeInsetsDirectional.only(start: 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (peek.isToolActive && peek.headline.isNotEmpty)
                  InkText(
                    peek.headline,
                    role: InkTextRole.labelStrong,
                    color: theme.inkPrimary,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                if (peek.preview.isNotEmpty) ...[
                  if (peek.isToolActive) const SizedBox(height: 4),
                  if (!peek.isToolActive)
                    MarkdownFolioView(
                      markdown: peek.preview,
                      onCopyCode: widget.onCopyCode,
                      renderMath: widget.renderMath,
                      foldCodeBlocks: true,
                    )
                  else
                    InkText(
                      peek.preview,
                      role: InkTextRole.captionMeta,
                      color: theme.inkMuted,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                    ),
                ] else if (!peek.isToolActive && peek.headline.isNotEmpty)
                  InkText(
                    peek.headline,
                    role: InkTextRole.bodyCompact,
                    color: theme.inkSecondary,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildExpandedBody(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    List<TurnTimelineStep> all,
  ) {
    final cap = widget.isStreaming ? 12 : 24;
    final hiddenCount = !_showAllSteps && all.length > cap
        ? all.length - cap
        : 0;
    final visible = hiddenCount > 0 ? all.sublist(hiddenCount) : all;

    // Group consecutive completed read-only tools into quiet pills.
    final rendered = <Widget>[];
    if (hiddenCount > 0) {
      rendered.add(
        Padding(
          padding: const EdgeInsetsDirectional.only(bottom: 8),
          child: Row(
            children: [
              Expanded(
                child: InkText(
                  l10n.t(L10nKey.chatPeekHiddenSteps, <String, Object?>{
                    'count': hiddenCount,
                  }),
                  role: InkTextRole.captionMeta,
                  color: theme.inkMuted,
                ),
              ),
              EngravedButton(
                label: l10n.t(L10nKey.chatPeekShowAllSteps),
                compact: true,
                onPressed: () => setState(() => _showAllSteps = true),
              ),
            ],
          ),
        ),
      );
    }

    var i = 0;
    while (i < visible.length) {
      final step = visible[i];
      if (step is ThoughtTimelineStep) {
        rendered.add(
          _ThoughtStepBlock(
            key: ValueKey<String>(step.id),
            step: step,
            renderMath: widget.renderMath,
            foldCodeBlocks: widget.foldCodeBlocks,
            onCopyCode: widget.onCopyCode,
            onQuote: widget.onQuoteThinking,
          ),
        );
        i++;
        continue;
      }

      // Collect consecutive completed foldable read-only tools.
      final toolStep = step as ToolTimelineStep;
      if (_isQuietReadOnly(toolStep.entry)) {
        final group = <ToolActivityEntry>[toolStep.entry];
        var j = i + 1;
        while (j < visible.length &&
            visible[j] is ToolTimelineStep &&
            _isQuietReadOnly((visible[j] as ToolTimelineStep).entry)) {
          group.add((visible[j] as ToolTimelineStep).entry);
          j++;
        }
        if (group.length >= 2) {
          rendered.add(
            _QuietToolGroup(
              key: ValueKey<String>('quiet:${group.first.id}:${group.length}'),
              entries: group,
              reduceMotionOverride: widget.reduceMotionOverride,
              onCopyCode: widget.onCopyCode,
            ),
          );
          i = j;
          continue;
        }
      }

      rendered.add(
        _ToolStepCard(
          key: ValueKey<String>(toolStep.entry.id),
          entry: toolStep.entry,
          reduceMotionOverride: widget.reduceMotionOverride,
          onApproveOnce: widget.onApproveOnce,
          onApproveChat: widget.onApproveChat,
          onDeny: widget.onDeny,
          onStop: widget.onStop,
          onRewindCheckpoint: widget.onRewindCheckpoint,
        ),
      );
      i++;
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        const FolioDivider(),
        const SizedBox(height: 8),
        for (var k = 0; k < rendered.length; k++) ...[
          if (k > 0) const SizedBox(height: 8),
          rendered[k],
        ],
      ],
    );
  }

  static bool _isQuietReadOnly(ToolActivityEntry e) =>
      e.status == 'completed' &&
      kFoldableReadOnlyTools.contains(e.toolName) &&
      (e.diffText == null || e.diffText!.isEmpty) &&
      e.checkpointId == null;

  static String _formatDuration(int ms, BistreLocalizationController l10n) {
    if (ms <= 0) {
      return l10n.t(L10nKey.usageUnitSeconds, const <String, Object?>{
        'value': '0',
      });
    }
    final secs = (ms / 1000.0).toStringAsFixed(ms < 10000 ? 1 : 0);
    return l10n.t(L10nKey.usageUnitSeconds, <String, Object?>{'value': secs});
  }
}

class _ThoughtStepBlock extends StatelessWidget {
  const _ThoughtStepBlock({
    super.key,
    required this.step,
    required this.renderMath,
    required this.foldCodeBlocks,
    required this.onCopyCode,
    this.onQuote,
  });

  final ThoughtTimelineStep step;
  final bool renderMath;
  final bool foldCodeBlocks;
  final ValueChanged<String> onCopyCode;
  final ValueChanged<String>? onQuote;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        border: BorderDirectional(
          start: BorderSide(
            color: theme.accentBrass.withValues(alpha: 0.4),
            width: 2,
          ),
        ),
      ),
      child: Padding(
        padding: const EdgeInsetsDirectional.only(start: 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: InkText(
                    l10n.t(L10nKey.chatPeekThoughtStep, <String, Object?>{
                      'index': step.index,
                    }),
                    role: InkTextRole.captionMeta,
                    color: theme.inkMuted,
                  ),
                ),
                if (onQuote != null)
                  BistreIconButton(
                    icon: BistreUiIcon.reply,
                    size: 12,
                    dimension: 24,
                    semanticsLabel: l10n.t(L10nKey.chatActionReply),
                    onPressed: () => onQuote!(step.text),
                  ),
              ],
            ),
            const SizedBox(height: 4),
            MarkdownFolioView(
              markdown: step.text,
              onCopyCode: onCopyCode,
              renderMath: renderMath,
              foldCodeBlocks: foldCodeBlocks,
            ),
          ],
        ),
      ),
    );
  }
}

class _QuietToolGroup extends StatefulWidget {
  const _QuietToolGroup({
    super.key,
    required this.entries,
    required this.reduceMotionOverride,
    required this.onCopyCode,
  });

  final List<ToolActivityEntry> entries;
  final bool reduceMotionOverride;
  final ValueChanged<String> onCopyCode;

  @override
  State<_QuietToolGroup> createState() => _QuietToolGroupState();
}

class _QuietToolGroupState extends State<_QuietToolGroup> {
  bool _open = false;

  String _groupLabel(BistreLocalizationController l10n) {
    final names = widget.entries.map((e) => e.toolName).toSet();
    final count = widget.entries.length;
    final key = names.length == 1
        ? switch (names.first) {
            'read' => L10nKey.chatPeekQuietReadCount,
            'web_fetch' => L10nKey.chatPeekQuietFetchCount,
            'web_search' ||
            'grep' ||
            'history_search' => L10nKey.chatPeekQuietSearchCount,
            'glob' => L10nKey.chatPeekQuietListCount,
            _ => L10nKey.chatPeekQuietGroupCount,
          }
        : L10nKey.chatPeekQuietGroupCount;
    return l10n.t(key, <String, Object?>{'count': count});
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final label = _groupLabel(l10n);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.bgElevated.withValues(alpha: 0.7),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: theme.borderHairline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => setState(() => _open = !_open),
              child: Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(10, 6, 10, 6),
                child: Row(
                  children: [
                    BistreIcon(
                      _open
                          ? BistreUiIcon.chevronDown
                          : BistreUiIcon.chevronEnd,
                      size: 12,
                      color: theme.inkMuted,
                    ),
                    const SizedBox(width: 6),
                    BistreIcon(
                      BistreUiIcon.check,
                      size: 12,
                      color: theme.statusOk,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: InkText(
                        label,
                        role: InkTextRole.captionMeta,
                        color: theme.inkSecondary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          DisclosureReveal(
            open: _open,
            child: Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(10, 0, 10, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var i = 0; i < widget.entries.length; i++) ...[
                    if (i > 0) const SizedBox(height: 6),
                    _ToolStepCard(
                      key: ValueKey<String>(widget.entries[i].id),
                      entry: widget.entries[i],
                      reduceMotionOverride: widget.reduceMotionOverride,
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ToolStepCard extends StatefulWidget {
  const _ToolStepCard({
    super.key,
    required this.entry,
    required this.reduceMotionOverride,
    this.onApproveOnce,
    this.onApproveChat,
    this.onDeny,
    this.onStop,
    this.onRewindCheckpoint,
  });

  final ToolActivityEntry entry;
  final bool reduceMotionOverride;
  final ValueChanged<String>? onApproveOnce;
  final ValueChanged<String>? onApproveChat;
  final ValueChanged<String>? onDeny;
  final ValueChanged<String>? onStop;
  final ValueChanged<String>? onRewindCheckpoint;

  @override
  State<_ToolStepCard> createState() => _ToolStepCardState();
}

class _ToolStepCardState extends State<_ToolStepCard> {
  bool _outputExpanded = false;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final e = widget.entry;
    final awaiting = e.status == 'awaiting_approval';
    final failed = e.status == 'failed';
    final running = e.status == 'running';
    final statusIcon = switch (e.status) {
      'completed' => BistreUiIcon.check,
      'failed' => BistreUiIcon.info,
      'awaiting_approval' => BistreUiIcon.shield,
      _ => BistreUiIcon.awake,
    };
    final statusColor = switch (e.status) {
      'completed' => theme.statusOk,
      'failed' => theme.statusErr,
      'awaiting_approval' => theme.accentWax,
      _ => theme.accentBrass,
    };
    final cleanOutput = e.outputText.trim();
    final hasOutput = cleanOutput.isNotEmpty;
    final hasDiff = e.diffText != null && e.diffText!.trim().isNotEmpty;
    final args = _decodeArgsMap(e.argumentsJson);
    final fullShellCmd = _fullShellCommand(e, args);
    final summaryText = _enrichedSummary(e, args);
    final diffCounts = hasDiff ? diffLineCounts(e.diffText!) : null;
    final canExpand = hasOutput || hasDiff || fullShellCmd.isNotEmpty;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.bgElevated,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: awaiting
              ? theme.accentWax.withValues(alpha: 0.65)
              : failed
              ? theme.statusErr.withValues(alpha: 0.45)
              : theme.borderHairline,
        ),
      ),
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(10, 7, 10, 7),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            MouseRegion(
              cursor: canExpand ? SystemMouseCursors.click : MouseCursor.defer,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: canExpand
                    ? () => setState(() => _outputExpanded = !_outputExpanded)
                    : null,
                child: Row(
                  children: [
                    BistreIcon(statusIcon, size: 12, color: statusColor),
                    const SizedBox(width: 6),
                    Expanded(
                      child: InkText(
                        summaryText,
                        role: InkTextRole.captionMeta,
                        color: theme.inkPrimary,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (diffCounts != null &&
                        (diffCounts.added > 0 || diffCounts.removed > 0)) ...[
                      const SizedBox(width: 6),
                      _diffCountBadges(theme, l10n, diffCounts),
                    ],
                    if (e.durationMs > 0) ...[
                      const SizedBox(width: 6),
                      InkText(
                        l10n.t(L10nKey.usageUnitSeconds, <String, Object?>{
                          'value': (e.durationMs / 1000.0).toStringAsFixed(1),
                        }),
                        role: InkTextRole.captionMeta,
                        color: theme.inkMuted,
                      ),
                    ],
                    if (e.checkpointId case final cpId?
                        when widget.onRewindCheckpoint != null) ...[
                      const SizedBox(width: 6),
                      EngravedButton(
                        label: l10n.t(L10nKey.toolRewind),
                        compact: true,
                        onPressed: () => widget.onRewindCheckpoint!(cpId),
                      ),
                    ],
                    if (canExpand && (!running || fullShellCmd.isNotEmpty)) ...[
                      const SizedBox(width: 4),
                      BistreIcon(
                        _outputExpanded
                            ? BistreUiIcon.chevronDown
                            : BistreUiIcon.chevronEnd,
                        size: 11,
                        color: theme.inkMuted,
                      ),
                    ],
                  ],
                ),
              ),
            ),
            if (awaiting) ...[
              const SizedBox(height: 8),
              if (fullShellCmd.isNotEmpty) ...[
                _shellCommandBox(theme, l10n, fullShellCmd),
                const SizedBox(height: 8),
              ] else if (hasOutput) ...[
                _boundedMonoPreview(theme, clipText(cleanOutput, 1200)),
                const SizedBox(height: 8),
              ],
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  if (widget.onApproveOnce != null)
                    EngravedButton(
                      label: l10n.t(L10nKey.toolApproveOnce),
                      primary: true,
                      compact: true,
                      onPressed: () => widget.onApproveOnce!(e.id),
                    ),
                  if (widget.onApproveChat != null)
                    EngravedButton(
                      label: l10n.t(L10nKey.toolApproveChat),
                      compact: true,
                      onPressed: () => widget.onApproveChat!(e.id),
                    ),
                  if (widget.onDeny != null)
                    EngravedButton(
                      label: l10n.t(L10nKey.toolDeny),
                      compact: true,
                      onPressed: () => widget.onDeny!(e.id),
                    ),
                  if (widget.onStop != null)
                    EngravedButton(
                      label: l10n.t(L10nKey.toolStop),
                      compact: true,
                      onPressed: () => widget.onStop!(e.id),
                    ),
                ],
              ),
            ] else if (_outputExpanded && canExpand) ...[
              const SizedBox(height: 6),
              if (fullShellCmd.isNotEmpty) ...[
                _shellCommandBox(theme, l10n, fullShellCmd),
                if (hasDiff || hasOutput) const SizedBox(height: 6),
              ],
              if (hasDiff)
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 280),
                  child: SingleChildScrollView(
                    child: ToolDiffViewer(diffText: e.diffText!.trim()),
                  ),
                )
              else if (hasOutput)
                _boundedMonoPreview(theme, clipText(cleanOutput, 2400)),
            ],
          ],
        ),
      ),
    );
  }

  Widget _diffCountBadges(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    ({int added, int removed}) counts,
  ) {
    final baseStyle = BistreTypography.captionMeta(
      theme.inkMuted,
      config: theme.typography,
    ).copyWith(fontFeatures: const <FontFeature>[FontFeature.tabularFigures()]);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (counts.added > 0)
          Text(
            l10n.t(L10nKey.toolDiffAdded, <String, Object?>{
              'count': counts.added,
            }),
            style: baseStyle.copyWith(color: theme.statusOk),
          ),
        if (counts.added > 0 && counts.removed > 0) const SizedBox(width: 4),
        if (counts.removed > 0)
          Text(
            l10n.t(L10nKey.toolDiffRemoved, <String, Object?>{
              'count': counts.removed,
            }),
            style: baseStyle.copyWith(color: theme.statusErr),
          ),
      ],
    );
  }

  Widget _shellCommandBox(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    String command,
  ) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.bgSurface,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: theme.borderHairline),
      ),
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(8, 6, 4, 6),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Directionality(
                textDirection: TextDirection.ltr,
                child: Text(
                  command,
                  softWrap: true,
                  style: BistreTypography.codeBlock(
                    theme.inkPrimary,
                    config: theme.typography,
                  ),
                ),
              ),
            ),
            const SizedBox(width: 4),
            BistreIconButton(
              icon: BistreUiIcon.copy,
              size: 12,
              dimension: 26,
              semanticsLabel: l10n.t(L10nKey.toolCopyCommand),
              onPressed: () =>
                  unawaited(Clipboard.setData(ClipboardData(text: command))),
            ),
          ],
        ),
      ),
    );
  }

  Widget _boundedMonoPreview(BistreThemeData theme, String text) {
    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 132),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: theme.bgSurface,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: theme.borderHairline),
        ),
        child: SingleChildScrollView(
          padding: const EdgeInsetsDirectional.all(8),
          child: Text(
            text,
            style: BistreTypography.codeBlock(
              theme.inkSecondary,
              config: theme.typography,
            ),
          ),
        ),
      ),
    );
  }
}

final RegExp _lineRangeInSummaryRe = RegExp(r'\bL\d+(?:-\d+|\+)?\b');

Map<String, Object?> _decodeArgsMap(String raw) {
  if (raw.isEmpty) return const <String, Object?>{};
  try {
    final decoded = jsonDecode(raw);
    return decoded is Map<String, Object?>
        ? decoded
        : const <String, Object?>{};
  } on FormatException {
    return const <String, Object?>{};
  }
}

String _fullShellCommand(ToolActivityEntry e, Map<String, Object?> args) {
  if (e.toolName != 'shell') return '';
  final cmd = args['command'];
  return cmd is String ? cmd.trim() : '';
}

String _enrichedSummary(ToolActivityEntry e, Map<String, Object?> args) {
  final base = e.summary;
  if (_lineRangeInSummaryRe.hasMatch(base)) return base;
  if (e.toolName == 'read') {
    final start =
        (args['start_line'] as num?)?.toInt() ??
        (args['offset'] as num?)?.toInt();
    final end = (args['end_line'] as num?)?.toInt();
    final limit = (args['limit'] as num?)?.toInt();
    if (start != null && end != null && end >= start) {
      final tag = start == end ? 'L$start' : 'L$start-$end';
      return '$base $tag';
    }
    if (start != null && limit != null && limit > 0) {
      final computedEnd = start + limit - 1;
      final tag = start == computedEnd ? 'L$start' : 'L$start-$computedEnd';
      return '$base $tag';
    }
    if (start != null) return '$base L$start+';
  }
  if (e.toolName == 'edit' ||
      e.toolName == 'fs_multi_edit' ||
      e.toolName == 'fs_write') {
    final range = diffLineRangeLabel(e.diffText);
    if (range != null) return '$base $range';
  }
  return base;
}
