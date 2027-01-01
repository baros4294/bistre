import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../app/listenable_selector.dart' show ListenableSelector;
import '../../../bridge/bistre_engine.dart';
import '../../../design/layout/plain_preview.dart';
import '../../../design/layout/search_highlight_spans.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../shell/controller/folio_controller.dart';
import '../timeline/committed_tool_steps.dart';
import '../timeline/turn_timeline.dart';
import '../timeline/unified_thinking_tool_drawer.dart';
import 'folio_message_cards.dart';
import 'folio_passage_item.dart';
import 'inline_branch_compare.dart';
import 'jump_arrival_highlight.dart';

/// Shared per-build values hoisted out of `SliverList.builder` so each feed row
/// avoids repeating provider/l10n lookups, MediaQuery reads, and callback closures.
class FolioFeedRowContext {
  const FolioFeedRowContext({
    required this.controller,
    required this.l10n,
    required this.projection,
    required this.rows,
    required this.itemCount,
    required this.activeProvider,
    required this.assistantName,
    required this.userName,
    required this.isPhoneTouch,
    required this.revealNodeId,
    required this.revealKey,
    required this.revealCompare,
    required this.revealSeq,
    required this.appendedRowKey,
    required this.onReplyToPassage,
    required this.onFocusComposer,
    required this.onRewindCheckpoint,
    required this.onSaveCode,
    required this.onSelectBranch,
    required this.onSelectBranchIndex,
  });

  final FolioController controller;
  final BistreLocalizationController l10n;
  final EngineRenderProjection projection;
  final List<EngineRenderRow> rows;
  final int itemCount;
  final EngineProvider? activeProvider;
  final String assistantName, userName;
  final bool isPhoneTouch;
  final String? revealNodeId, appendedRowKey;
  final GlobalKey revealKey;
  final bool revealCompare;
  final int revealSeq;
  final ValueChanged<String> onReplyToPassage, onRewindCheckpoint;
  final VoidCallback? onFocusComposer;
  final Future<void> Function(String code, String language) onSaveCode;
  final void Function(String parentKey, int delta) onSelectBranch;
  final void Function(String parentKey, int index) onSelectBranchIndex;
}

void _noop() {}

Widget _wrapSearchHighlight(
  BuildContext _,
  SearchHighlightSpec? spec,
  Widget? child,
) => SearchHighlightScope.maybeWrap(spec: spec, child: child!);

VoidCallback? _asyncWhen(bool condition, Future<void> Function() action) =>
    condition ? () => unawaited(action()) : null;

/// Builds a single projected row for `FolioMessageFeed`.
Widget buildFolioFeedRow(
  BuildContext context,
  FolioFeedRowContext rowCtx,
  int index,
) {
  final rows = rowCtx.rows;
  final row = index < rows.length ? rows[index] : null;
  if (row == null || row.kind == 'streaming_turn') {
    if (!rowCtx.controller.isStreaming) return const SizedBox.shrink();
    return _buildStreamingRow(context, rowCtx);
  }
  final special = _buildSpecialRow(rowCtx, row);
  if (special != null) return _wrapRowColumn(rowCtx, row, special);
  final pager = row.branchPager;
  final isSplitCompare =
      pager != null &&
      rowCtx.controller.branchCompareController.isComparingBranch(
        pager.parentKey,
      ) &&
      rowCtx.controller.branchCompareController.compareViewModeFor(
            pager.parentKey,
          ) ==
          BranchCompareViewMode.sideBySide;
  return _wrapRowColumn(
    rowCtx,
    row,
    _buildPassageRow(context, rowCtx, row, index),
    maxWidthOverride: isSplitCompare ? BistreSpacing.compareRailMaxWidth : null,
  );
}

Widget _wrapRowColumn(
  FolioFeedRowContext rowCtx,
  EngineRenderRow row,
  Widget child, {
  double? maxWidthOverride,
}) {
  final isRevealTarget =
      !rowCtx.revealCompare &&
      rowCtx.revealNodeId != null &&
      row.matchesNodeId(rowCtx.revealNodeId!);
  final revealKey = isRevealTarget ? rowCtx.revealKey : null;
  final body = isRevealTarget && rowCtx.revealSeq > 0
      ? JumpArrivalHighlight(
          active: true,
          pulseSeq: rowCtx.revealSeq,
          reduceMotionOverride: rowCtx.controller.reduceMotionOverride,
          child: child,
        )
      : child;
  final wrapped = ReadingColumn(
    key: revealKey,
    maxWidthOverride: maxWidthOverride,
    child: body,
  );
  if (rowCtx.appendedRowKey != row.key) return wrapped;
  return FolioFadeSlide(
    key: ValueKey<String>('enter_${row.key}'),
    beginOffset: const Offset(0, 0.048),
    beginScale: 0.972,
    beginPerspectiveTilt: 0.042,
    fade: true,
    reduceMotionOverride: rowCtx.controller.reduceMotionOverride,
    child: wrapped,
  );
}

Widget _buildStreamingRow(BuildContext context, FolioFeedRowContext rowCtx) {
  final ctrl = rowCtx.controller;
  final proj = rowCtx.projection;
  final tid = ctrl.activeThread?.id ?? proj.threadId;
  // Leaf-isolated live reply: only this subtree rebuilds/repaints per 16 ms delta batch.
  return RepaintBoundary(
    child: ReadingColumn(
      child: buildStreamingPassageCard(
        context,
        controller: ctrl,
        assistantName: rowCtx.assistantName,
        provider: rowCtx.activeProvider,
        modelId: ctrl.activeModelId,
        committedSteps: renderStepsToTimeline(proj.trailingLiveSteps, tid),
        committedDurationMs: proj.trailingDurationMs,
        hasSignature: proj.trailingHasSignature,
        toolActivities: uncommittedToolRows(
          ctrl.toolApprovalController.toolActivities,
          proj.committedToolCallIds,
        ),
        prefs: ctrl.uiPrefs,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        onCopyCode: ctrl.copyCode,
        onOpenLink: ctrl.openLink,
        onQuoteThinking: rowCtx.onReplyToPassage,
        onToolApproval: ctrl.toolApprovalController.respondToolApproval,
        onRewindCheckpoint: rowCtx.onRewindCheckpoint,
      ),
    ),
  );
}

Widget _buildBranchFoldBanner(FolioController ctrl, EngineRenderRow row) {
  final fold = row.branchFold!;
  final head = fold.foldedBranchHead;
  final canUnfold =
      row.actions.contains('unfold_branch') && head != null && head.isNotEmpty;
  return BranchFoldBannerCard(
    fold: fold,
    unfolding: ctrl.threadBranchController.isUnfoldingBranch(row.key),
    reduceMotionOverride: ctrl.reduceMotionOverride,
    onUnfold: canUnfold
        ? () => unawaited(
            ctrl.threadBranchController.unfoldBranch(
              rowKey: row.key,
              foldedBranchHead: head,
              foldNodeId: row.nodeId,
            ),
          )
        : null,
  );
}

Widget? _buildSpecialRow(FolioFeedRowContext rowCtx, EngineRenderRow row) {
  final ctrl = rowCtx.controller;
  return switch (row.kind) {
    'branch_fold_banner' when row.branchFold != null => _buildBranchFoldBanner(
      ctrl,
      row,
    ),
    'ask_user_prompt' when row.askQuestion != null => AskUserCard(
      question: (question: row.askQuestion!, options: row.askOptions),
      onAnswer: row.style.canAct
          ? (o) => unawaited(ctrl.composerDraftController.submitPassage(o))
          : null,
    ),
    'plan_approval' when row.planSummary != null => PlanApprovalCard(
      plan: (title: row.planTitle, summary: row.planSummary!),
      onApprove: row.style.canAct
          ? () => unawaited(approvePlanRun(ctrl, rowCtx.l10n))
          : null,
      onRevise: row.style.canAct ? (rowCtx.onFocusComposer ?? _noop) : null,
    ),
    'tool_activity_group' when row.turn != null => UnifiedThinkingToolDrawer(
      steps: renderStepsToTimeline(row.turn!.steps, rowCtx.projection.threadId),
      totalDurationMs: row.turn!.totalDurationMs,
      hasSignature: row.turn!.hasSignature,
      renderMath: ctrl.uiPrefs.renderMathFormulas,
      foldCodeBlocks: ctrl.uiPrefs.autoCollapseCodeBlocks,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      onCopyCode: ctrl.copyCode,
      onQuoteThinking: rowCtx.onReplyToPassage,
      onRewindCheckpoint: rowCtx.onRewindCheckpoint,
      onOpenLink: ctrl.openLink,
      onOpenAttachment: ctrl.threadTransferController.openSentAttachment,
      attachmentPathResolver: ctrl.threadTransferController.sentAttachmentPath,
    ),
    'compaction_summary' => CompactionSummaryCard(content: row.body),
    'goal_check_note' => const GoalCheckNote(),
    'background_task_wakeup' => BackgroundTaskWakeupNote(
      node: row.toEngineNode(rowCtx.projection.threadId),
    ),
    _ => null,
  };
}

Widget _buildPassageRow(
  BuildContext context,
  FolioFeedRowContext rowCtx,
  EngineRenderRow row,
  int index,
) {
  final ctrl = rowCtx.controller;
  final node = row.toEngineNode(rowCtx.projection.threadId);
  final id = node.id;
  final pager = row.branchPager;
  final branchInfo = pager == null
      ? null
      : BranchSlotInfo(
          parentKey: pager.parentKey,
          index: pager.index,
          total: pager.total,
        );
  final isComparing =
      branchInfo != null &&
      ctrl.branchCompareController.isComparingBranch(branchInfo.parentKey);

  return bistreColumn([
    if (row.style.isPinnedContextStart)
      buildPinnedContextBanner(
        context,
        () => unawaited(ctrl.threadBranchController.toggleContextStartPin(id)),
      ),
    if (branchInfo != null)
      BranchJunctionBar(
        controller: ctrl,
        branch: branchInfo,
        comparing: isComparing,
        descendantCount: ctrl.branchCompareController.descendantCountFor(id),
        reduceMotionOverride: ctrl.reduceMotionOverride,
        onDelta: (d) => rowCtx.onSelectBranch(branchInfo.parentKey, d),
        onSelectIndex: (idx) =>
            rowCtx.onSelectBranchIndex(branchInfo.parentKey, idx),
        onToggleCompare: () => ctrl.branchCompareController.toggleBranchCompare(
          branchInfo.parentKey,
        ),
      ),
    if (isComparing)
      FolioFadeSlide(
        key:
            (rowCtx.revealCompare &&
                rowCtx.revealNodeId != null &&
                (row.matchesNodeId(rowCtx.revealNodeId!) ||
                    pager!.siblingIds.contains(rowCtx.revealNodeId)))
            ? rowCtx.revealKey
            : null,
        beginOffset: const Offset(0, -0.025),
        fade: true,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        child: BranchCompareCanvas(
          controller: ctrl,
          parentKey: branchInfo.parentKey,
          activeIndex: branchInfo.index,
          onSelectBranch: (idx) =>
              rowCtx.onSelectBranchIndex(branchInfo.parentKey, idx),
          onClose: () => ctrl.branchCompareController.toggleBranchCompare(
            branchInfo.parentKey,
          ),
        ),
      )
    else
      ListenableSelector<SearchHighlightSpec?>(
        listenable: ctrl.search,
        selector: () => ctrl.search.highlightForNode(id),
        builder: _wrapSearchHighlight,
        child: branchInfo != null
            ? FolioSurfaceDeck.indexed(
                key: ValueKey<String>('branch_deck_${branchInfo.parentKey}'),
                index: branchInfo.index,
                itemCount: branchInfo.total,
                keepAlive: false,
                reduceMotionOverride: ctrl.reduceMotionOverride,
                itemBuilder: (_, _) =>
                    _buildPassageItem(rowCtx, row, node, true, index),
              )
            : _buildPassageItem(rowCtx, row, node, false, index),
      ),
  ]);
}

Widget _buildPassageItem(
  FolioFeedRowContext rowCtx,
  EngineRenderRow row,
  EngineNode node,
  bool hasJunctionAbove,
  int index,
) {
  final ctrl = rowCtx.controller;
  final id = node.id;
  final isAst = row.kind == 'assistant_turn' || row.role == 'assistant';
  final text = row.body;
  final actions = row.actions;
  bool has(String action) => actions.contains(action);
  final mutations = ctrl.messageMutationController;
  final branches = ctrl.threadBranchController;
  final transfers = ctrl.threadTransferController;

  return PassageItem(
    node: node,
    displayContent: text,
    contextChips: isAst ? const <EngineContextChip>[] : row.contextChips,
    onOpenAttachment: transfers.openSentAttachment,
    attachmentPath: transfers.sentAttachmentPath,
    userName: rowCtx.userName,
    userAvatarPath: ctrl.profileAvatarPath,
    assistantName: rowCtx.assistantName,
    activeProvider: rowCtx.activeProvider,
    showTokenMetrics: ctrl.showTokenMetrics,
    prefs: ctrl.uiPrefs,
    isPinnedContextStart: row.style.isPinnedContextStart,
    hasJunctionAbove: hasJunctionAbove,
    showBottomDivider: row.style.showBottomDivider,
    reduceMotionOverride: ctrl.reduceMotionOverride,
    // No hover on touch phones: the newest turns show their actions; desktop uses hover/focus reveal.
    showActionsAtRest: rowCtx.isPhoneTouch && index + 2 >= rowCtx.itemCount,
    onCopy: _asyncWhen(has('copy'), () => ctrl.copyText(text)),
    onCopyPlain: _asyncWhen(
      has('copy_plain'),
      () => ctrl.copyText(markdownToPlainText(text)),
    ),
    onBranchNewChat: _asyncWhen(
      has('branch_new_chat'),
      () => ctrl.threadController.branchIntoNewChat(id),
    ),
    onSaveAsSkill: _asyncWhen(
      has('save_skill'),
      () => ctrl.libraryController.saveReplyAsSkill(node),
    ),
    onCopyCode: ctrl.copyCode,
    onSaveCode: rowCtx.onSaveCode,
    onReply: has('reply') ? () => rowCtx.onReplyToPassage(text) : null,
    onQuoteThinking: rowCtx.onReplyToPassage,
    onToggleContextPin: _asyncWhen(
      has('pin_context'),
      () => branches.toggleContextStartPin(id),
    ),
    isPinnedReply: row.style.isPinnedReply,
    onTogglePinReply: _asyncWhen(
      has('pin_reply'),
      () => branches.togglePinNode(id),
    ),
    onInspectTurnDetails: has('inspect_turn')
        ? () => transfers.openTurnDetails(node)
        : null,
    onTranslate: _asyncWhen(
      has('translate'),
      () => mutations.translateMessage(node),
    ),
    sources: isAst ? branches.groundingFor(id) : const [],
    onOpenLink: ctrl.openLink,
    renderTurn: row.turn,
    onRewindCheckpoint: rowCtx.onRewindCheckpoint,
    speakingNodeIdListenable: ctrl.speakingNodeIdNotifier,
    onSpeak: _asyncWhen(
      has('speak'),
      () => ctrl.voiceController.speakAssistantMessage(id, text),
    ),
    onEditResend: !isAst && row.role == 'user' && has('edit')
        ? (e) => mutations.editUserMessageAndResend(id, e)
        : null,
    onEditReply: isAst && has('edit')
        ? (e) => mutations.editReplyAsNewVersion(id, e)
        : null,
    isExcluded: row.style.isExcluded,
    onToggleExcluded: _asyncWhen(
      has('toggle_exclude'),
      () => mutations.toggleNodeExcluded(id),
    ),
    controller: ctrl,
    onRegenerate: _asyncWhen(
      has('regenerate'),
      () => isAst
          ? ctrl.messageMutationController.regenerateFromAssistantNode(node)
          : mutations.regenerateFromUserNode(node),
    ),
    onRegenerateWithModel: has('regenerate_with_model')
        ? (p, m) => ctrl.messageMutationController.regenerateFromAssistantNode(
            node,
            providerId: p,
            modelId: m,
          )
        : null,
    onContinue: _asyncWhen(has('continue'), () => mutations.continueTurn(node)),
    onDelete: _asyncWhen(has('delete'), () => mutations.deleteMessageNode(id)),
  );
}
