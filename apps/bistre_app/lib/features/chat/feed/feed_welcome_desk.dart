import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../timeline/committed_tool_steps.dart';
import '../timeline/turn_timeline.dart';
import '../timeline/unified_thinking_tool_drawer.dart';
import 'folio_message_cards.dart'
    show
        BackgroundTaskWakeupNote,
        CompactionSummaryCard,
        GoalCheckNote,
        ReadingColumn;
import 'provider_quick_setup_card.dart';

/// Quiet empty-chat desk resting gently above the centered composer, or the inline
/// quick-setup card shown when no provider is configured yet.
Widget buildFolioWelcomeDesk(
  BuildContext context, {
  required ScrollController scrollController,
  required FolioController controller,
}) {
  final theme = BistreTheme.of(context);
  final l10n = BistreLocalizations.of(context);
  final isPhone = isPhoneWidth(context);
  final needsSetup = !controller.hasConfiguredProvider;
  return LayoutBuilder(
    builder: (context, constraints) => SingleChildScrollView(
      controller: scrollController,
      padding: BistreSpacing.steb(
        0,
        needsSetup
            ? (isPhone ? BistreSpacing.s16 : BistreSpacing.s32)
            : (isPhone ? BistreSpacing.s16 : BistreSpacing.s24),
        0,
        BistreSpacing.s24,
      ),
      child:
          ReadingColumn(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: BistreSpacing.s24,
                  children: [
                    DecoratedBox(
                      decoration: rubricMark(theme),
                      child: BistreSpacing.steb(
                        BistreSpacing.s12,
                        BistreSpacing.s4,
                        BistreSpacing.s8,
                        BistreSpacing.s4,
                      ).pad(InkText.title(l10n.t(L10nKey.chatEmptyIntro))),
                    ),
                    if (needsSetup)
                      ProviderQuickSetupCard(
                        controller: controller,
                        onOpenProviders: () =>
                            controller.openSettings(SettingsTab.providers),
                      ),
                  ],
                ),
              )
              .align(
                needsSetup
                    ? AlignmentDirectional.topCenter
                    : AlignmentDirectional.bottomCenter,
              )
              .constrain(
                minHeight: (constraints.maxHeight - BistreSpacing.s32).clamp(
                  0.0,
                  double.infinity,
                ),
              ),
    ),
  );
}

/// Builds non-passage special cards in the conversation feed (ask-user prompt,
/// standalone tool-step drawer, compaction summary, goal check, or background
/// wakeup note), or returns `null` when the node renders as a normal passage.
Widget? buildSpecialFeedCard({
  required FolioController ctrl,
  required List<EngineNode> visibleNodes,
  required EngineNode node,
  required int nodeIndex,
  required TurnGroup? turnGroup,
  required ValueChanged<String> onReplyToPassage,
  required ValueChanged<String> onRewindCheckpoint,
}) {
  final asked = askUserQuestionOf(visibleNodes, nodeIndex);
  if (asked != null) {
    return AskUserCard(
      question: asked,
      onAnswer: nodeIndex + 1 == visibleNodes.length && !ctrl.isStreaming
          ? (option) => unawaited(ctrl.submitPassage(option))
          : null,
    );
  }
  if (isToolStepNode(node) && turnGroup != null) {
    return UnifiedThinkingToolDrawer(
      steps: turnGroup.steps,
      totalDurationMs: turnGroup.totalDurationMs,
      hasSignature: turnGroup.hasSignature,
      renderMath: ctrl.uiPrefs.renderMathFormulas,
      foldCodeBlocks: ctrl.uiPrefs.autoCollapseCodeBlocks,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      onCopyCode: ctrl.copyCode,
      onQuoteThinking: onReplyToPassage,
      onRewindCheckpoint: onRewindCheckpoint,
      onOpenLink: ctrl.openLink,
      onOpenAttachment: ctrl.openSentAttachment,
      attachmentPathResolver: ctrl.sentAttachmentPath,
    );
  }
  if (node.role == 'compaction_summary') {
    return CompactionSummaryCard(node: node, ctrl: ctrl);
  }
  if (node.role == 'user' && (node.usageMeta?.goalCheck ?? false)) {
    return const GoalCheckNote();
  }
  if (node.role == 'user' && (node.usageMeta?.bgTaskWakeup ?? false)) {
    return BackgroundTaskWakeupNote(node: node);
  }
  return null;
}
