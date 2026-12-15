import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart' show EngineNodeAttachment;
import '../../../design/controls/bistre_haptics.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../feed/plain_preview.dart';
import '../feed/sent_picture_thumb.dart';
import '../markdown/markdown_folio_view.dart';
import 'activity_timeline_helpers.dart';
import 'tool_timeline_view.dart';
import 'turn_timeline.dart';

part 'activity_timeline_rows.dart';

/// Borderless Thinking + Tool activity timeline (ADR-0022).
///
/// - Thoughts-only turns render directly as one collapsible `Thought Xs` row (zero `#N`).
/// - Tool turns render one flush consequence-ranked header (`edit > run > tool > explore`)
///   and a 1 px start-edge vertical guide rail when expanded, with zero nested card boxes.
/// - Plain localized tool names everywhere, clickable `Search web` URL dropdown, direct
///   clickable `Fetch web` rows, match-count pills on `Glob`/`Grep`, live diffs on pending
///   edit approvals, 1-click BLAKE3 `Rewind`, and inline `ToolResultImages` thumbnails.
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
    this.liveStatusWidget,
    this.peekFadeColor,
    required this.onCopyCode,
    this.onQuoteThinking,
    this.onApproveOnce,
    this.onApproveChat,
    this.onDeny,
    this.onStop,
    this.onRewindCheckpoint,
    this.onOpenLink,
    this.onOpenAttachment,
    this.attachmentPathResolver,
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
  final Widget? liveStatusWidget;
  final Color? peekFadeColor;
  final ValueChanged<String> onCopyCode;
  final ValueChanged<String>? onQuoteThinking;
  final ValueChanged<String>? onApproveOnce;
  final ValueChanged<String>? onApproveChat;
  final ValueChanged<String>? onDeny;
  final ValueChanged<String>? onStop;
  final ValueChanged<String>? onRewindCheckpoint;
  final ValueChanged<String>? onOpenLink;
  final ValueChanged<EngineNodeAttachment>? onOpenAttachment;
  final String Function(EngineNodeAttachment)? attachmentPathResolver;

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

  List<EngineNodeAttachment> _toolImages(List<TurnTimelineStep> all) {
    final imgs = <EngineNodeAttachment>[];
    for (final s in all) {
      if (s is ToolTimelineStep) {
        for (final att in s.entry.attachments) {
          if (att.mimeType.startsWith('image/')) imgs.add(att);
        }
      }
    }
    return imgs;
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
    final images = _toolImages(all);

    final headerLabel = consequenceHeaderLabel(
      steps: all,
      totalDurationMs: widget.totalDurationMs,
      isStreaming: widget.isStreaming,
      l10n: l10n,
    );
    final trailingParts = <String>[
      if (!effectiveOpen && toolCount >= 2)
        l10n.t(L10nKey.chatActivityActionsCount, <String, Object?>{
          'count': toolCount,
        }),
      if (hasTools && widget.totalDurationMs >= 100)
        l10n.formatDuration(widget.totalDurationMs, subSecondDecimals: true),
    ];
    final durLabel = l10n.joinMeta(trailingParts);

    final peek = widget.isStreaming && !effectiveOpen
        ? extractLatestAgentPeek(
            steps: widget.steps,
            liveThinking: widget.liveThinking,
          )
        : null;

    // Thoughts-only turns expand straight into the merged thought prose without a nested
    // Thought sub-row.
    final Widget body = hasTools
        ? _buildExpandedToolRail(theme, l10n, all)
        : _buildDirectThoughtBody(theme, l10n, all);

    return Padding(
      padding: const EdgeInsetsDirectional.only(bottom: BistreSpacing.s8),
      child: DecoratedBox(
        decoration: _hasPendingApproval
            ? BoxDecoration(
                border: BorderDirectional(
                  start: BorderSide(color: theme.accentWax, width: 2),
                ),
              )
            : const BoxDecoration(),
        child: Padding(
          padding: _hasPendingApproval
              ? const EdgeInsetsDirectional.only(start: 8)
              : EdgeInsetsDirectional.zero,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              _buildTriggerRow(
                theme: theme,
                l10n: l10n,
                label: headerLabel,
                durationLabel: durLabel,
                open: effectiveOpen,
              ),
              if (images.isNotEmpty)
                Padding(
                  padding: const EdgeInsetsDirectional.only(
                    start: 18,
                    top: 6,
                    bottom: 4,
                  ),
                  child: ToolResultImages(
                    images: images,
                    pathResolver: widget.attachmentPathResolver,
                    onOpen: widget.onOpenAttachment,
                  ),
                ),
              if (peek != null &&
                  (peek.headline.isNotEmpty || peek.preview.isNotEmpty))
                _buildCollapsedLivePeek(theme, l10n, peek),
              DisclosureReveal(
                open: effectiveOpen,
                reduceMotionOverride: widget.reduceMotionOverride,
                child: Padding(
                  padding: const EdgeInsetsDirectional.only(
                    start: 6,
                    top: 4,
                    bottom: 4,
                  ),
                  child: body,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTriggerRow({
    required BistreThemeData theme,
    required BistreLocalizationController l10n,
    required String label,
    required String durationLabel,
    required bool open,
  }) {
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    void toggle() => setState(() {
      _userToggled = true;
      _expanded = !open;
    });
    return _ActivityRowTap(
      semanticsLabel: label,
      toggled: open,
      onPressed: _hasPendingApproval ? null : toggle,
      child: PressFeedback(
        pressScale: kRowPressScale,
        hoverScale: 1,
        child: Padding(
          padding: const EdgeInsetsDirectional.symmetric(vertical: 4),
          child: Row(
            children: [
              AnimatedRotation(
                turns: open ? (isRtl ? -0.25 : 0.25) : 0.0,
                curve: BistreMotion.easeOut,
                duration: BistreMotion.overlayDuration(
                  context,
                  reduceMotionOverride: widget.reduceMotionOverride,
                ),
                child: BistreIcon(
                  BistreUiIcon.chevronEnd,
                  size: 12,
                  color: theme.inkMuted,
                ),
              ),
              const SizedBox(width: 6),
              if (widget.isStreaming)
                Padding(
                  padding: const EdgeInsetsDirectional.only(end: 6),
                  child: SizedBox.square(
                    dimension: 6,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: _hasPendingApproval
                            ? theme.accentWax
                            : theme.accentBrass,
                        shape: BoxShape.circle,
                      ),
                    ),
                  ),
                ),
              Flexible(
                flex: 2,
                child: InkText(
                  label,
                  role: InkTextRole.captionMeta,
                  color: theme.inkSecondary,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (widget.isStreaming && widget.liveStatusWidget != null) ...[
                const SizedBox(width: 8),
                Flexible(child: widget.liveStatusWidget!),
              ] else if (durationLabel.isNotEmpty) ...[
                const SizedBox(width: 8),
                Flexible(
                  child: InkText(
                    durationLabel,
                    role: InkTextRole.captionMeta,
                    color: theme.inkMuted,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
              if (widget.hasSignature) ...[
                const SizedBox(width: 6),
                BistreIcon(
                  BistreUiIcon.shield,
                  size: 11,
                  color: theme.inkMuted,
                ),
                const SizedBox(width: 3),
                Flexible(
                  child: InkText(
                    l10n.t(L10nKey.chatPeekSignatureVerified),
                    role: InkTextRole.captionMeta,
                    color: theme.inkMuted,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildCollapsedLivePeek(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    LiveAgentPeekInfo peek,
  ) {
    final headline = peek.activeToolName != null
        ? humanToolName(peek.activeToolName!, l10n)
        : peek.headline;
    final bodyMarkdown = peek.preview.isNotEmpty
        ? peek.preview
        : (!peek.isToolActive ? headline : '');
    final fadeBase = widget.peekFadeColor ?? theme.bgCanvas;
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(6, 4, 0, 4),
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: BorderDirectional(
            start: BorderSide(
              color: theme.accentBrass.withValues(alpha: 0.45),
              width: 1.5,
            ),
          ),
        ),
        child: Padding(
          padding: const EdgeInsetsDirectional.only(start: 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (peek.isToolActive && headline.isNotEmpty)
                Padding(
                  padding: const EdgeInsetsDirectional.only(bottom: 4),
                  child: InkText(
                    headline,
                    role: InkTextRole.captionMeta,
                    color: theme.inkPrimary,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              if (bodyMarkdown.isNotEmpty)
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 128),
                  child: ClipRect(
                    child: Stack(
                      children: [
                        SingleChildScrollView(
                          reverse: true,
                          physics: const NeverScrollableScrollPhysics(),
                          child: MarkdownFolioView(
                            markdown: bodyMarkdown,
                            onCopyCode: widget.onCopyCode,
                            renderMath: widget.renderMath,
                            foldCodeBlocks: true,
                            compact: true,
                            isStreaming: true,
                          ),
                        ),
                        Positioned.fill(
                          child: IgnorePointer(
                            child: CustomPaint(
                              painter: _TopPeekFadePainter(fadeBase),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildDirectThoughtBody(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    List<TurnTimelineStep> all,
  ) {
    final merged = all
        .whereType<ThoughtTimelineStep>()
        .map((t) => t.text.trim())
        .where((t) => t.isNotEmpty)
        .join('\n\n');
    final railInset = isPhoneWidth(context) ? 8.0 : 12.0;
    final showBottomCollapse = merged.length > 600;
    return DecoratedBox(
      decoration: BoxDecoration(
        border: BorderDirectional(
          start: BorderSide(color: theme.borderHairline),
        ),
      ),
      child: Padding(
        padding: EdgeInsetsDirectional.only(start: railInset),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            MarkdownFolioView(
              markdown: merged,
              onCopyCode: widget.onCopyCode,
              renderMath: widget.renderMath,
              foldCodeBlocks: widget.foldCodeBlocks,
              compact: true,
              isStreaming: widget.isStreaming,
            ),
            if (widget.onQuoteThinking != null || showBottomCollapse)
              Padding(
                padding: const EdgeInsetsDirectional.only(top: 4),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    if (showBottomCollapse)
                      EngravedButton(
                        label: l10n.t(L10nKey.chatCollapse),
                        compact: true,
                        onPressed: () => setState(() {
                          _userToggled = true;
                          _expanded = false;
                        }),
                      ),
                    if (widget.onQuoteThinking != null) ...[
                      if (showBottomCollapse) const SizedBox(width: 6),
                      BistreIconButton(
                        icon: BistreUiIcon.reply,
                        size: 12,
                        dimension: 26,
                        semanticsLabel: l10n.t(L10nKey.chatActionReply),
                        onPressed: () => widget.onQuoteThinking!(merged),
                      ),
                    ],
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildExpandedToolRail(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    List<TurnTimelineStep> all,
  ) {
    final cap = widget.isStreaming ? 12 : 24;
    final hiddenCount = !_showAllSteps && all.length > cap
        ? all.length - cap
        : 0;
    final visible = hiddenCount > 0 ? all.sublist(hiddenCount) : all;

    final rows = <Widget>[];
    if (hiddenCount > 0) {
      rows.add(
        Row(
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
      );
    }

    var i = 0;
    while (i < visible.length) {
      final step = visible[i];
      // Merge adjacent ThoughtTimelineSteps into one collapsible `Thought Xs` row (no #N).
      if (step is ThoughtTimelineStep) {
        final texts = <String>[];
        var durMs = 0;
        var j = i;
        while (j < visible.length && visible[j] is ThoughtTimelineStep) {
          final t = visible[j] as ThoughtTimelineStep;
          if (t.text.trim().isNotEmpty) texts.add(t.text.trim());
          durMs += t.durationMs;
          j++;
        }
        if (texts.isNotEmpty) {
          rows.add(
            _CollapsibleThoughtRow(
              key: ValueKey<String>(step.id),
              text: texts.join('\n\n'),
              durationMs: durMs,
              initiallyOpen: !widget.autoCollapse,
              renderMath: widget.renderMath,
              foldCodeBlocks: widget.foldCodeBlocks,
              onCopyCode: widget.onCopyCode,
              onQuote: widget.onQuoteThinking,
            ),
          );
        }
        i = j;
        continue;
      }

      final toolStep = step as ToolTimelineStep;
      final lower = toolStep.entry.toolName.toLowerCase();

      // Group 2+ consecutive completed Reads into one expandable row.
      if (isReadTool(lower) && toolStep.entry.status == 'completed') {
        final group = <ToolActivityEntry>[toolStep.entry];
        var j = i + 1;
        while (j < visible.length &&
            visible[j] is ToolTimelineStep &&
            isReadTool((visible[j] as ToolTimelineStep).entry.toolName) &&
            (visible[j] as ToolTimelineStep).entry.status == 'completed') {
          group.add((visible[j] as ToolTimelineStep).entry);
          j++;
        }
        if (group.length >= 2) {
          rows.add(
            _GroupedActionRow(
              key: ValueKey<String>('reads:${group.first.id}:${group.length}'),
              icon: BistreUiIcon.document,
              label: l10n.t(L10nKey.chatPeekQuietReadCount, <String, Object?>{
                'count': group.length,
              }),
              entries: group,
              onOpenLink: widget.onOpenLink,
              onRewindCheckpoint: widget.onRewindCheckpoint,
            ),
          );
          i = j;
          continue;
        }
      }

      // Group 2+ consecutive completed skill loads into one expandable row.
      if (lower == 'skill_load' && toolStep.entry.status == 'completed') {
        final group = <ToolActivityEntry>[toolStep.entry];
        var j = i + 1;
        while (j < visible.length &&
            visible[j] is ToolTimelineStep &&
            (visible[j] as ToolTimelineStep).entry.toolName.toLowerCase() ==
                'skill_load' &&
            (visible[j] as ToolTimelineStep).entry.status == 'completed') {
          group.add((visible[j] as ToolTimelineStep).entry);
          j++;
        }
        if (group.length >= 2) {
          rows.add(
            _GroupedActionRow(
              key: ValueKey<String>('skills:${group.first.id}:${group.length}'),
              icon: BistreUiIcon.bookOpen,
              label: l10n.t(
                L10nKey.toolNameLoadedSkillsCount,
                <String, Object?>{'count': group.length},
              ),
              entries: group,
              onOpenLink: widget.onOpenLink,
              onRewindCheckpoint: widget.onRewindCheckpoint,
            ),
          );
          i = j;
          continue;
        }
      }

      rows.add(
        _ToolTimelineRow(
          key: ValueKey<String>(toolStep.entry.id),
          entry: toolStep.entry,
          onApproveOnce: widget.onApproveOnce,
          onApproveChat: widget.onApproveChat,
          onDeny: widget.onDeny,
          onStop: widget.onStop,
          onRewindCheckpoint: widget.onRewindCheckpoint,
          onOpenLink: widget.onOpenLink,
        ),
      );
      i++;
    }

    final railInset = isPhoneWidth(context) ? 8.0 : 12.0;
    return DecoratedBox(
      decoration: BoxDecoration(
        border: BorderDirectional(
          start: BorderSide(color: theme.borderHairline),
        ),
      ),
      child: Padding(
        padding: EdgeInsetsDirectional.only(start: railInset),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            for (var k = 0; k < rows.length; k++) ...[
              if (k > 0) const SizedBox(height: 6),
              rows[k],
            ],
            if (rows.length > 4 && !_hasPendingApproval)
              Padding(
                padding: const EdgeInsetsDirectional.only(top: 6),
                child: Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: EngravedButton(
                    label: l10n.t(L10nKey.chatCollapse),
                    compact: true,
                    onPressed: () => setState(() {
                      _userToggled = true;
                      _expanded = false;
                    }),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Zero-`saveLayer` top gradient fade over the live Markdown peek viewport.
class _TopPeekFadePainter extends CustomPainter {
  const _TopPeekFadePainter(this.baseColor);

  final Color baseColor;

  @override
  void paint(Canvas canvas, Size size) {
    final fadeHeight = size.height < 28 ? size.height * 0.4 : 24.0;
    final rect = Rect.fromLTWH(0, 0, size.width, fadeHeight);
    final paint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: <Color>[baseColor, baseColor.withValues(alpha: 0)],
      ).createShader(rect);
    canvas.drawRect(rect, paint);
  }

  @override
  bool shouldRepaint(_TopPeekFadePainter oldDelegate) =>
      oldDelegate.baseColor != baseColor;
}

/// Clickable strip of images returned by tool calls (e.g. `read` on a workspace image).
@visibleForTesting
class ToolResultImages extends StatelessWidget {
  const ToolResultImages({
    super.key,
    required this.images,
    this.pathResolver,
    this.onOpen,
  });

  final List<EngineNodeAttachment> images;
  final String Function(EngineNodeAttachment)? pathResolver;
  final ValueChanged<EngineNodeAttachment>? onOpen;

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: BistreSpacing.s8,
      runSpacing: BistreSpacing.s8,
      children: [
        for (final img in images)
          SentPictureThumb(
            path: pathResolver != null ? pathResolver!(img) : img.blobRelPath,
            name: img.name,
            onOpen: () => onOpen?.call(img),
          ),
      ],
    );
  }
}
