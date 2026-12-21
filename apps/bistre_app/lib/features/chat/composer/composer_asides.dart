import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../markdown/markdown_folio_view.dart';

/// Tallest side answer above the composer before it scrolls, at 100% text.
const double kSideAnswerMaxHeight = 280;

/// What sits above the composer beside the chat: the chat's goal (`/goal`), and the side
/// question (`/btw`) with its answer. Neither is a message of the chat.
class ComposerAsides extends StatelessWidget {
  const ComposerAsides({super.key, required this.controller});

  final FolioController controller;

  /// Whether there is anything to show.
  static bool shows(FolioController ctrl) =>
      ctrl.threadGoal != null || ctrl.sideQuestion.isNotEmpty;

  @override
  Widget build(BuildContext context) {
    final ctrl = controller;
    final goal = ctrl.threadGoal;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (goal != null)
          _buildGoalStrip(
            context,
            goal,
            () => unawaited(ctrl.setThreadGoal('')),
          ),
        if (goal != null && ctrl.sideQuestion.isNotEmpty)
          const SizedBox(height: BistreSpacing.s8),
        if (ctrl.sideQuestion.isNotEmpty) _SideAnswerCard(controller: ctrl),
      ],
    );
  }
}

/// Localized status label and badge tone for a chat `/goal` status code.
(L10nKey, WaxSealStatus) goalStatusPresentation(String status) =>
    switch (status) {
      'checking' => (L10nKey.studioGoalStatusVerifying, WaxSealStatus.warn),
      'waiting_tasks' => (
        L10nKey.studioGoalStatusWaitingForTasks,
        WaxSealStatus.warn,
      ),
      'completed' => (L10nKey.studioGoalStatusCompleted, WaxSealStatus.ok),
      'stopped' => (L10nKey.studioGoalStatusStopped, WaxSealStatus.error),
      _ => (L10nKey.studioGoalStatusActive, WaxSealStatus.neutral),
    };

Widget _buildGoalStrip(
  BuildContext context,
  EngineThreadGoal goal,
  VoidCallback onClear,
) {
  final theme = BistreTheme.of(context);
  final l10n = BistreLocalizations.of(context);
  final completed = goal.completed;
  final (statusKey, statusBadge) = goalStatusPresentation(goal.status);
  return FolioSurface(
    borderRadius: 11,
    padding: const EdgeInsetsDirectional.fromSTEB(BistreSpacing.s12, 6, 6, 6),
    child: Row(
      children: [
        BistreIcon(
          completed ? BistreUiIcon.check : BistreUiIcon.think,
          size: 13,
          color: completed ? theme.statusOk : theme.accentBrass,
        ),
        const SizedBox(width: BistreSpacing.s8),
        Expanded(
          child: Semantics(
            liveRegion: true,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: InkText(
                        l10n.t(
                          completed
                              ? L10nKey.composerGoalDone
                              : L10nKey.composerGoalOpen,
                          <String, Object?>{'goal': goal.objective},
                        ),
                        role: InkTextRole.bodyCompact,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: 6),
                    WaxSealBadge(label: l10n.t(statusKey), status: statusBadge),
                  ],
                ),
                if (completed && goal.summary.isNotEmpty)
                  InkText(
                    goal.summary,
                    role: InkTextRole.captionMeta,
                    color: theme.inkSecondary,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                  ),
              ],
            ),
          ),
        ),
        BistreIconButton(
          icon: BistreUiIcon.close,
          size: 13,
          dimension: 28,
          semanticsLabel: l10n.t(L10nKey.composerGoalClear),
          onPressed: onClear,
        ),
      ],
    ),
  );
}

class ComposerQuoteBanner extends StatelessWidget {
  const ComposerQuoteBanner({
    super.key,
    required this.quote,
    required this.onClear,
  });

  final String quote;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        DecoratedBox(
          decoration: BoxDecoration(
            color: theme.bgSurface.withValues(alpha: 0.55),
            borderRadius: const BorderRadius.vertical(top: Radius.circular(15)),
          ),
          child: Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(
              BistreSpacing.s12,
              8,
              8,
              8,
            ),
            child: Row(
              children: [
                const BistreIcon.accent(BistreUiIcon.reply, size: 13),
                const SizedBox(width: BistreSpacing.s8),
                Expanded(
                  child: InkText(
                    l10n.t(L10nKey.chatReplyingTo, <String, Object?>{
                      'excerpt': quote,
                    }),
                    role: InkTextRole.captionMeta,
                    color: theme.inkSecondary,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                BistreIconButton(
                  icon: BistreUiIcon.close,
                  size: 13,
                  dimension: 24,
                  semanticsLabel: l10n.t(L10nKey.chatReplyClear),
                  onPressed: onClear,
                ),
              ],
            ),
          ),
        ),
        const FolioDivider(),
      ],
    );
  }
}

Widget _sideAnswerHeader(
  BistreLocalizationController l10n,
  FolioController controller,
  String? answer,
) => Row(
  children: [
    const BistreIcon.accent(BistreUiIcon.chat, size: 13),
    const SizedBox(width: BistreSpacing.s8),
    Expanded(
      child: InkText(
        l10n.t(L10nKey.composerSideTitle),
        role: InkTextRole.labelStrong,
      ),
    ),
    if (answer != null)
      BistreIconButton(
        icon: BistreUiIcon.copy,
        size: 13,
        dimension: 28,
        semanticsLabel: l10n.t(L10nKey.chatActionCopy),
        onPressed: () => unawaited(controller.copyText(answer)),
      ),
    BistreIconButton(
      icon: BistreUiIcon.close,
      size: 13,
      dimension: 28,
      semanticsLabel: l10n.t(L10nKey.shellDismiss),
      onPressed: controller.dismissSideQuestion,
    ),
  ],
);

class _SideAnswerCard extends StatelessWidget {
  const _SideAnswerCard({required this.controller});

  final FolioController controller;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final answer = controller.sideAnswer;
    final height = MediaQuery.sizeOf(context).height;
    final insetB = MediaQuery.viewInsetsOf(context).bottom;
    final padV = MediaQuery.paddingOf(context).vertical;
    final viewportCap = math.min(
      420.0,
      math.max(0.0, height - insetB - padV) * 0.38,
    );
    final maxBodyHeight = math.min(
      MediaQuery.textScalerOf(context).scale(kSideAnswerMaxHeight),
      viewportCap,
    );
    final answerView = answer == null
        ? InkText(
            l10n.t(L10nKey.composerSideAnswering),
            role: InkTextRole.bodyCompact,
            color: theme.inkMuted,
          )
        : MarkdownFolioView(
            markdown: answer,
            onCopyCode: controller.copyCode,
            onOpenLink: controller.openLink,
            renderMath: controller.uiPrefs.renderMathFormulas,
          );
    final compact = viewportCap < 96.0;
    final liveAnswer = Semantics(
      liveRegion: true,
      child: compact || answer == null
          ? answerView
          : ConstrainedBox(
              constraints: BoxConstraints(maxHeight: maxBodyHeight),
              child: ScrollEdgeFade.singleChild(
                fadeColor: theme.bgElevated,
                child: answerView,
              ),
            ),
    );
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        _sideAnswerHeader(l10n, controller, answer),
        InkText(
          controller.sideQuestion,
          role: InkTextRole.captionMeta,
          color: theme.inkSecondary,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        const SizedBox(height: BistreSpacing.s8),
        if (compact) liveAnswer else Flexible(child: liveAnswer),
      ],
    );
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: viewportCap),
      child: FolioSurface(
        tone: FolioTone.elevated,
        borderRadius: 11,
        boxShadow: theme.cardShadow,
        padding: EdgeInsetsDirectional.fromSTEB(
          BistreSpacing.s12,
          compact ? 4 : 8,
          6,
          compact ? 4 : 10,
        ),
        child: compact
            ? ScrollEdgeFade.singleChild(
                fadeColor: theme.bgElevated,
                child: content,
              )
            : content,
      ),
    );
  }
}
