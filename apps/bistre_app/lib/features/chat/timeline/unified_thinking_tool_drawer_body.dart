import 'package:flutter/widgets.dart';

import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../feed/streaming_frame_scheduler.dart' show LiveTextRope;
import '../markdown/markdown_folio_view.dart';
import 'activity_timeline_helpers.dart';
import 'activity_timeline_rows.dart';
import 'disclosure_activity_rows.dart' show TopPeekFadePainter;
import 'live_hairline_rule.dart';
import 'tool_approval_preview.dart' show ToolApprovalRiskLevel;
import 'tool_timeline_view.dart' show ToolActivityEntry, toolIconFor;
import 'turn_timeline.dart';
import 'unified_thinking_tool_drawer.dart';

/// Pure-core grouped representation of expanded timeline steps.
sealed class DrawerStepGroup {
  const DrawerStepGroup();
}

final class DrawerThoughtGroup extends DrawerStepGroup {
  const DrawerThoughtGroup(this.id, this.text, this.durationMs);
  final String id, text;
  final int durationMs;
}

final class DrawerToolBatchGroup extends DrawerStepGroup {
  const DrawerToolBatchGroup(this.isReads, this.entries);
  final bool isReads;
  final List<ToolActivityEntry> entries;
}

final class DrawerSingleToolStep extends DrawerStepGroup {
  const DrawerSingleToolStep(this.entry);
  final ToolActivityEntry entry;
}

bool _isSkillLoad(String name) => name.toLowerCase() == 'skill_load';

/// Pure-core projection that caps visible steps and merges consecutive thought
/// steps and completed read/skill batches into [DrawerStepGroup] items.
({int hiddenCount, List<DrawerStepGroup> groups}) projectDrawerSteps(
  List<TurnTimelineStep> all, {
  required bool isStreaming,
  required bool showAllSteps,
}) {
  final cap = isStreaming ? 12 : 24;
  final hidden = !showAllSteps && all.length > cap ? all.length - cap : 0;
  final visible = hidden > 0 ? all.sublist(hidden) : all;
  final groups = <DrawerStepGroup>[];
  for (var i = 0; i < visible.length;) {
    final step = visible[i];
    if (step is ThoughtTimelineStep) {
      final texts = <String>[];
      var durMs = 0, j = i;
      for (; j < visible.length && visible[j] is ThoughtTimelineStep; j++) {
        final t = visible[j] as ThoughtTimelineStep;
        final clean = t.text.trim();
        if (clean.isNotEmpty) texts.add(clean);
        durMs += t.durationMs;
      }
      if (texts.isNotEmpty) {
        groups.add(DrawerThoughtGroup(step.id, texts.join('\n\n'), durMs));
      }
      i = j;
      continue;
    }
    final readGroup = takeCompletedToolGroup(visible, i, isReadTool);
    if (readGroup.length >= 2) {
      groups.add(DrawerToolBatchGroup(true, readGroup));
      i += readGroup.length;
      continue;
    }
    final skillGroup = takeCompletedToolGroup(visible, i, _isSkillLoad);
    if (skillGroup.length >= 2) {
      groups.add(DrawerToolBatchGroup(false, skillGroup));
      i += skillGroup.length;
      continue;
    }
    groups.add(DrawerSingleToolStep((step as ToolTimelineStep).entry));
    i++;
  }
  return (hiddenCount: hidden, groups: groups);
}

Widget _peekScrollPane(Widget markdownView, Color fadeBase, double maxHeight) =>
    ClipRect(
      child: Stack(
        children: [
          SingleChildScrollView(
            reverse: true,
            physics: const NeverScrollableScrollPhysics(),
            child: markdownView,
          ),
          Positioned.fill(
            child: IgnorePointer(
              child: CustomPaint(painter: TopPeekFadePainter(fadeBase)),
            ),
          ),
        ],
      ),
    ).constrain(maxHeight: maxHeight);

/// Collapsed live preview rendered while the drawer is streaming and closed.
Widget buildDrawerCollapsedLivePeek(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  LiveAgentPeekInfo peek,
  Widget Function(String bodyMarkdown) markdownBuilder, {
  required bool isLiveToolCard,
  Color? peekFadeColor,
}) {
  final headline = peek.headline.trim();
  final body = peek.preview.isNotEmpty
      ? peek.preview
      : (!peek.isToolActive ? headline : '');
  if (headline.isEmpty && body.isEmpty) return const SizedBox.shrink();
  final fadeBase = isLiveToolCard
      ? (theme.isDark ? theme.bgSurface : theme.bgElevated)
      : (peekFadeColor ?? theme.bgCanvas);
  final rule = theme.reducedEffects
      ? theme.borderControl
      : theme.borderHairline;
  final toolCard = peek.isToolActive && isLiveToolCard;
  final pane = body.isEmpty
      ? null
      : _peekScrollPane(markdownBuilder(body), fadeBase, toolCard ? 120 : 128);
  final content = bistreColumn([
    if (toolCard && headline.isNotEmpty)
      bistreRow(
        [
          toolIconFor(peek.activeToolName ?? '').glyph(13, theme.accentBrass),
          InkText(
            headline,
            role: InkTextRole.codeBlock,
            color: theme.inkSecondary,
            singleLine: true,
            textDirection: TextDirection.ltr,
          ).exp,
        ],
        spacing: 8,
        max: true,
      )
    else if (peek.isToolActive && headline.isNotEmpty)
      BistreSpacing.only(b: 4).pad(
        InkText.caption(headline, color: theme.inkPrimary, singleLine: true),
      ),
    if (pane != null) toolCard ? BistreSpacing.only(t: 6).pad(pane) : pane,
  ], start: true);
  return toolCard
      ? DecoratedBox(
          decoration: BoxDecoration(
            border: Border(top: BorderSide(color: rule)),
          ),
          child: BistreSpacing.only(t: 7).pad(content),
        )
      : BistreSpacing.steb(6, 4, 0, 4).pad(
          DecoratedBox(
            decoration: BoxDecoration(
              border: BorderDirectional(start: BorderSide(color: rule)),
            ),
            child: BistreSpacing.only(s: 10).pad(content),
          ),
        );
}

/// Expanded body for thoughts-only turns.
Widget buildDrawerDirectThoughtBody(
  UnifiedThinkingToolDrawer widget,
  BistreLocalizationController l10n,
  List<TurnTimelineStep> Function() resolveAllSteps,
  VoidCallback onCollapse,
) {
  final rope = widget.liveThinkingRope;
  final useRope =
      widget.isStreaming &&
      rope != null &&
      widget.liveThinkingStreamId != null &&
      !widget.steps.any(
        (s) => s is ThoughtTimelineStep && s.text.trim().isNotEmpty,
      );
  final merged = useRope
      ? ''
      : resolveAllSteps()
            .whereType<ThoughtTimelineStep>()
            .map((t) => t.text.trim())
            .where((t) => t.isNotEmpty)
            .join('\n\n');
  final showCollapse = (useRope ? rope.length : merged.length) > 600;
  return BistreSpacing.only(t: 4).pad(
    bistreColumn([
      MarkdownFolioView(
        markdown: merged,
        streamRope: useRope ? rope : null,
        streamId: useRope ? (widget.liveThinkingStreamId!, 'thinking') : null,
        streamVersion: useRope ? widget.liveThinkingVersion : 0,
        onCopyCode: widget.onCopyCode,
        onOpenLink: widget.onOpenLink,
        renderMath: widget.renderMath,
        foldCodeBlocks: widget.foldCodeBlocks,
        compact: true,
        isStreaming: widget.isStreaming,
      ),
      if (widget.onQuoteThinking != null || showCollapse)
        BistreSpacing.only(t: 4).pad(
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            spacing: 6,
            children: [
              if (showCollapse)
                EngravedButton(
                  label: l10n.t(L10nKey.chatCollapse),
                  compact: true,
                  borderless: true,
                  onPressed: onCollapse,
                ),
              if (widget.onQuoteThinking case final onQuote?)
                BistreIconButton(
                  icon: BistreUiIcon.reply,
                  size: 12,
                  dimension: 26,
                  semanticsLabel: l10n.t(L10nKey.chatActionReply),
                  onPressed: () => onQuote(useRope ? rope.text.trim() : merged),
                ),
            ],
          ),
        ),
    ]),
  );
}

/// Expanded tool and thought activity rail rendered inside [UnifiedThinkingToolDrawer].
Widget buildDrawerExpandedToolRail(
  BuildContext context,
  UnifiedThinkingToolDrawer widget,
  BistreThemeData theme,
  BistreLocalizationController l10n,
  List<TurnTimelineStep> allSteps, {
  LiveTextRope? liveRope,
  required bool showAllSteps,
  required bool hasPendingApproval,
  required bool isLiveToolCard,
  required VoidCallback onShowAllSteps,
  required VoidCallback onCollapse,
}) {
  final projected = projectDrawerSteps(
    allSteps,
    isStreaming: widget.isStreaming,
    showAllSteps: showAllSteps,
  );
  var assignedActiveApproval = false;
  final rows = <Widget>[
    if (projected.hiddenCount > 0)
      bistreRow([
        InkText.caption(
          l10n.t(L10nKey.chatPeekHiddenSteps, {'count': projected.hiddenCount}),
        ).exp,
        EngravedButton(
          label: l10n.t(L10nKey.chatPeekShowAllSteps),
          compact: true,
          borderless: true,
          onPressed: onShowAllSteps,
        ),
      ], max: true),
  ];
  for (final group in projected.groups) {
    switch (group) {
      case DrawerThoughtGroup(:final id, :final text, :final durationMs):
        rows.add(
          CollapsibleThoughtRow(
            key: ValueKey(id),
            text: text,
            durationMs: durationMs,
            initiallyOpen: !widget.autoCollapse,
            renderMath: widget.renderMath,
            foldCodeBlocks: widget.foldCodeBlocks,
            reduceMotionOverride: widget.reduceMotionOverride,
            onCopyCode: widget.onCopyCode,
            onQuote: widget.onQuoteThinking,
            onOpenLink: widget.onOpenLink,
          ),
        );
      case DrawerToolBatchGroup(:final isReads, :final entries):
        rows.add(
          GroupedActionRow(
            key: ValueKey(
              '${isReads ? 'reads' : 'skills'}:${entries.first.id}:${entries.length}',
            ),
            icon: isReads ? BistreUiIcon.document : BistreUiIcon.bookOpen,
            label: l10n.t(
              isReads
                  ? L10nKey.chatPeekQuietReadCount
                  : L10nKey.toolNameLoadedSkillsCount,
              {'count': entries.length},
            ),
            entries: entries,
            reduceMotionOverride: widget.reduceMotionOverride,
            onOpenLink: widget.onOpenLink,
            onRewindCheckpoint: widget.onRewindCheckpoint,
          ),
        );
      case DrawerSingleToolStep(:final entry):
        final isAwaiting = entry.status == 'awaiting_approval';
        final isActive = isAwaiting && !assignedActiveApproval;
        if (isActive) assignedActiveApproval = true;
        rows.add(
          ToolTimelineRow(
            key: ValueKey(entry.id),
            entry: entry,
            isActiveApproval: isActive,
            suppressApprovalHeader: allSteps.length == 1 && isAwaiting,
            reduceMotionOverride: widget.reduceMotionOverride,
            onToolApproval: widget.onToolApproval,
            onApproveOnce: widget.onApproveOnce,
            onApproveChat: widget.onApproveChat,
            onDeny: widget.onDeny,
            onStop: widget.onStop,
            onRewindCheckpoint: widget.onRewindCheckpoint,
            onOpenLink: widget.onOpenLink,
          ),
        );
    }
  }
  if (liveRope != null && liveRope.isNotEmpty) {
    rows.add(
      CollapsibleThoughtRow(
        key: const ValueKey('live:thought:stream'),
        text: '',
        streamRope: liveRope,
        streamId: (widget.liveThinkingStreamId!, 'rail_thinking'),
        streamVersion: widget.liveThinkingVersion,
        isStreaming: widget.isStreaming,
        durationMs: 0,
        initiallyOpen: !widget.autoCollapse,
        renderMath: widget.renderMath,
        foldCodeBlocks: widget.foldCodeBlocks,
        reduceMotionOverride: widget.reduceMotionOverride,
        onCopyCode: widget.onCopyCode,
        onQuote: widget.onQuoteThinking,
        onOpenLink: widget.onOpenLink,
      ),
    );
  }

  final content = bistreColumn([
    for (var k = 0; k < rows.length; k++) ...[
      if (k > 0) const FolioDivider(),
      rows[k],
    ],
    if (rows.length > 4 && !hasPendingApproval)
      EngravedButton(
        label: l10n.t(L10nKey.chatCollapse),
        compact: true,
        borderless: true,
        onPressed: onCollapse,
      ).align(AlignmentDirectional.centerEnd),
  ], spacing: 6);

  if (hasPendingApproval) return content;
  final railColor = isLiveToolCard
      ? theme.accentBrass
      : (theme.reducedEffects ? theme.borderControl : theme.borderHairline);
  return DecoratedBox(
    decoration: BoxDecoration(
      border: BorderDirectional(start: BorderSide(color: railColor)),
    ),
    child: BistreSpacing.only(s: isPhoneWidth(context) ? 10.0 : 14.0)
        .pad(content),
  );
}

/// Applies the approval, live-tool, or thoughts-only surface frame around [bodyCol].
Widget frameDrawerSurface(
  BistreThemeData theme,
  Widget bodyCol, {
  required bool hasTools,
  ToolApprovalRiskLevel? pendingApprovalRisk,
  required bool isLiveToolCard,
  required bool reduceMotionOverride,
}) {
  final Color? border = theme.reducedEffects ? theme.borderControl : null;
  Widget card(Color fill, Color? stroke, Widget child) => ClipRRect(
    borderRadius: BistreRadius.card,
    child: DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        borderRadius: BistreRadius.card,
        border: stroke == null ? null : Border.all(color: stroke),
      ),
      child: ColoredBox(color: fill, child: child),
    ),
  );
  if (pendingApprovalRisk != null) {
    final accent = switch (pendingApprovalRisk) {
      ToolApprovalRiskLevel.destructive => theme.statusErr,
      ToolApprovalRiskLevel.workspaceWrite => theme.statusWarn,
      ToolApprovalRiskLevel.standard => theme.accentWax,
    };
    final fill = switch (pendingApprovalRisk) {
      ToolApprovalRiskLevel.destructive => theme.surfaceWash(
        accent,
        darkAlpha: 0.09,
        lightAlpha: 0.045,
        blendOver: theme.bgElevated,
        highContrastSurface: theme.bgElevated,
      ),
      ToolApprovalRiskLevel.workspaceWrite => theme.surfaceWash(
        accent,
        darkAlpha: 0.06,
        lightAlpha: 0.032,
        blendOver: theme.bgElevated,
        highContrastSurface: theme.bgElevated,
      ),
      ToolApprovalRiskLevel.standard => theme.bgElevated,
    };
    final stroke = theme.reducedEffects
        ? accent
        : BistreHsv.blendOver(
            accent.withValues(alpha: theme.isDark ? 0.44 : 0.34),
            theme.borderHairline,
          );
    return card(fill, stroke, BistreSpacing.xy(14, 12).pad(bodyCol));
  }
  if (isLiveToolCard) {
    if (theme.reducedEffects) {
      return card(
        theme.bgSurface,
        border,
        bistreColumn([
          BistreSpacing.xy(12, 7).pad(bodyCol),
          RepaintBoundary(
            child: LiveHairlineActivityRule(
              active: true,
              color: theme.accentBrass,
              reduceMotionOverride: reduceMotionOverride,
            ),
          ),
        ]),
      );
    }
    return DecoratedBox(
      key: const ValueKey<String>('thinking_margin_rule'),
      decoration: BoxDecoration(
        border: BorderDirectional(
          start: BorderSide(color: theme.accentBrass, width: 1.5),
        ),
      ),
      child: bistreColumn([
        BistreSpacing.steb(14, 3, 0, 4).pad(bodyCol),
        RepaintBoundary(
          child: LiveHairlineActivityRule(
            active: true,
            color: theme.accentBrass,
            reduceMotionOverride: reduceMotionOverride,
          ),
        ),
      ]),
    );
  }
  if (!hasTools) {
    if (theme.reducedEffects) {
      return card(
        theme.bgSurface,
        border,
        BistreSpacing.xy(12, 5).pad(bodyCol),
      );
    }
    return DecoratedBox(
      key: const ValueKey<String>('thinking_margin_rule'),
      decoration: BoxDecoration(
        border: BorderDirectional(
          start: BorderSide(color: theme.accentBrass, width: 1.5),
        ),
      ),
      child: BistreSpacing.steb(14, 2, 0, 2).pad(bodyCol),
    );
  }
  return bodyCol;
}
