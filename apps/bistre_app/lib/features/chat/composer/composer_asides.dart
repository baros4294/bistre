import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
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
          _goalStrip(context, goal, () => unawaited(ctrl.setThreadGoal(''))),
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

Widget _goalStrip(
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
    padding: BistreSpacing.steb(BistreSpacing.s12, 6, 6, 6),
    child: Row(
      children: [
        (completed ? BistreUiIcon.check : BistreUiIcon.think).glyph(
          13,
          completed ? theme.statusOk : theme.accentBrass,
        ),
        const SizedBox(width: BistreSpacing.s8),
        Semantics(
          liveRegion: true,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                spacing: 6,
                children: [
                  InkText.compact(
                    l10n.t(
                      completed
                          ? L10nKey.composerGoalDone
                          : L10nKey.composerGoalOpen,
                      {'goal': goal.objective},
                    ),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ).exp,
                  WaxSealBadge(label: l10n.t(statusKey), status: statusBadge),
                ],
              ),
              if (completed && goal.summary.isNotEmpty)
                InkText.caption(
                  goal.summary,
                  color: theme.inkSecondary,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                ),
            ],
          ),
        ).exp,
        bistreCloseButton(l10n.t(L10nKey.composerGoalClear), onClear),
      ],
    ),
  );
}

/// Queued steering & follow-up banner rendered above the composer input.
class ComposerSteeringQueue extends StatelessWidget {
  const ComposerSteeringQueue({
    super.key,
    required this.controller,
    required this.onEdit,
  });

  final FolioController controller;
  final void Function(String steeringId) onEdit;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context),
        items = controller.pendingSteering;
    Widget btn(String k, L10nKey lbl, VoidCallback fn) => EngravedButton(
      key: ValueKey<String>(k),
      label: l10n.t(lbl),
      compact: true,
      onPressed: fn,
    );
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        bistrePanel(
          theme.bgSurface.withValues(alpha: 0.65),
          radius: const BorderRadius.vertical(top: Radius.circular(15)),
          child: BistreSpacing.steb(BistreSpacing.s12, 8, 8, 8).pad(
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              spacing: 5,
              children: [
                WaxSealBadge(
                  label: l10n.t(L10nKey.composerSteerQueued, {
                    'count': items.length,
                  }),
                  status: WaxSealStatus.warn,
                ).align(AlignmentDirectional.centerStart),
                for (final item in items)
                  Row(
                    spacing: 5,
                    children: [
                      WaxSealBadge(
                        key: ValueKey<String>('steering_lane_${item.id}'),
                        label: l10n.t(
                          item.isSteerLane
                              ? L10nKey.composerSteerLaneSteer
                              : L10nKey.composerSteerLaneFollowUp,
                        ),
                        status: item.isSteerLane
                            ? WaxSealStatus.warn
                            : WaxSealStatus.neutral,
                      ),
                      InkText.caption(
                        item.content,
                        color: theme.inkPrimary,
                        singleLine: true,
                      ).exp,
                      btn(
                        'steering_edit_${item.id}',
                        L10nKey.chatActionEdit,
                        () => onEdit(item.id),
                      ),
                      if (!item.isSteerLane)
                        btn(
                          'steering_promote_${item.id}',
                          L10nKey.composerSteerNextAction,
                          () =>
                              unawaited(controller.promoteQueuedSteering(item)),
                        ),
                      bistreCloseButton(
                        l10n.t(L10nKey.shellRemove),
                        () => unawaited(
                          controller.removeSteeringMessage(item.id),
                        ),
                        size: 12,
                        dimension: 22,
                      ),
                    ],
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
        bistrePanel(
          theme.bgSurface.withValues(alpha: 0.55),
          radius: const BorderRadius.vertical(top: Radius.circular(15)),
          child: BistreSpacing.steb(BistreSpacing.s12, 8, 8, 8).pad(
            Row(
              children: [
                const BistreIcon.accent(BistreUiIcon.reply, size: 13),
                const SizedBox(width: BistreSpacing.s8),
                InkText.caption(
                  l10n.t(L10nKey.chatReplyingTo, {'excerpt': quote}),
                  color: theme.inkSecondary,
                  singleLine: true,
                ).exp,
                bistreCloseButton(
                  l10n.t(L10nKey.chatReplyClear),
                  onClear,
                  dimension: 24,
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

class _SideAnswerCard extends StatelessWidget {
  const _SideAnswerCard({required this.controller});

  final FolioController controller;

  Widget _buildHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    String? answer,
  ) => Row(
    children: [
      const BistreIcon.accent(BistreUiIcon.chat, size: 13),
      const SizedBox(width: BistreSpacing.s8),
      InkText.label(l10n.t(L10nKey.composerSideTitle)).exp,
      if (answer != null)
        BistreIconButton(
          icon: BistreUiIcon.copy,
          size: 13,
          dimension: 28,
          semanticsLabel: l10n.t(L10nKey.chatActionCopy),
          onPressed: () => unawaited(controller.copyText(answer)),
        ),
      bistreCloseButton(
        l10n.t(L10nKey.shellDismiss),
        controller.dismissSideQuestion,
      ),
    ],
  );

  Widget _buildBody({
    required BistreThemeData theme,
    required Widget headerRow,
    required Widget questionText,
    required Widget answerView,
    required bool hasAnswer,
    required double maxBodyHeight,
    required bool compact,
  }) {
    final liveAnswer = Semantics(
      liveRegion: true,
      child: compact || !hasAnswer
          ? answerView
          : ScrollEdgeFade.singleChild(
              fadeColor: theme.bgElevated,
              child: answerView,
            ).constrain(maxHeight: maxBodyHeight),
    );
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        headerRow,
        questionText,
        const SizedBox(height: BistreSpacing.s8),
        if (compact) liveAnswer else liveAnswer.flexible,
      ],
    );
    if (!compact) return content;
    return ScrollEdgeFade.singleChild(
      fadeColor: theme.bgElevated,
      child: content,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final answer = controller.sideAnswer;
    final availH = math.max(
      0.0,
      MediaQuery.sizeOf(context).height -
          MediaQuery.viewInsetsOf(context).bottom -
          MediaQuery.paddingOf(context).vertical,
    );
    final scaler = MediaQuery.textScalerOf(context);
    final scale = scaler.scale(1.0);
    final viewportCap = math.min(
      scale > 1.0 ? 480.0 : 420.0,
      availH * math.min(0.62, 0.38 + math.max(0.0, scale - 1.0) * 0.24),
    );
    final compactViewport = viewportCap < 96.0;
    return FolioSurface(
      tone: FolioTone.elevated,
      borderRadius: 11,
      boxShadow: theme.cardShadow,
      padding: BistreSpacing.steb(
        BistreSpacing.s12,
        compactViewport ? 4 : 8,
        6,
        compactViewport ? 4 : 10,
      ),
      child: _buildBody(
        theme: theme,
        headerRow: _buildHeader(theme, l10n, answer),
        questionText: InkText.caption(
          controller.sideQuestion,
          color: theme.inkSecondary,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        answerView: answer == null
            ? InkText.compact(
                l10n.t(L10nKey.composerSideAnswering),
                color: theme.inkMuted,
              )
            : MarkdownFolioView(
                markdown: answer,
                onCopyCode: controller.copyCode,
                onOpenLink: controller.openLink,
                renderMath: controller.uiPrefs.renderMathFormulas,
              ),
        hasAnswer: answer != null,
        maxBodyHeight: math.min(
          scaler.scale(kSideAnswerMaxHeight),
          viewportCap,
        ),
        compact: compactViewport,
      ),
    ).constrain(maxHeight: viewportCap);
  }
}

/// Compact removable attachment pill shown above the composer text input.
Widget buildComposerAttachmentChip(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  FolioController ctrl,
  ComposerAttachment att,
) => bistrePanel(
  theme.bgSurface,
  radius: BistreRadius.control,
  border: theme.borderHairline,
  child: BistreSpacing.steb(0, 0, 4, 0).pad(
    Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        TapTargetExpander(
          minSize: minTapTarget,
          child: PressableArea(
            label: att.name,
            onPressed: () => ctrl.openAttachmentPreview(att),
            child: BistreSpacing.steb(8, 3, 0, 3).pad(
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  BistreUiIcon.paperclip.glyph(11, theme.accentBrass),
                  const SizedBox(width: 5),
                  InkText.caption(
                    att.name,
                    color: theme.inkPrimary,
                    singleLine: true,
                  ).flexible,
                ],
              ),
            ),
          ).constrain(minWidth: 24, minHeight: 24),
        ).flexible,
        const SizedBox(width: 4),
        bistreCloseButton(
          l10n.t(L10nKey.shellRemove),
          () => ctrl.removeAttachment(att.id),
          size: 10,
          dimension: 18,
        ),
      ],
    ),
  ),
);
