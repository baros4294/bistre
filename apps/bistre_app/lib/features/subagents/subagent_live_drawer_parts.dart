import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_status_mark.dart';
import '../../design/controls/press_feedback.dart';
import '../../design/motion/bistre_motion_widgets.dart';
import '../../design/motion/disclosure_reveal.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/bistre_live_status.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import 'subagent_models.dart';
import 'subagent_overlay_coordinator.dart' show buildSubagentControlButton;

/// Localizes an optional diagnostic key or raw error message, returning `''` when absent.
String localizeSubagentErrorKey(BistreLocalizationController l, String? key) =>
    key != null && key.isNotEmpty ? l.tRawKey(key) : '';

/// Bordered surface card shared across subagent inspector, drawer, and conflict views.
Widget subagentSurfaceBox(
  BistreThemeData theme, {
  required Widget child,
  EdgeInsetsGeometry padding = const EdgeInsetsDirectional.all(8),
  BorderRadius radius = BistreRadius.control,
  Color? color,
  Color? borderColor,
}) => bistrePanel(
  color ?? theme.bgSurface,
  radius: radius,
  border: borderColor ?? theme.borderHairline,
  padding: padding,
  child: child,
);

WaxSealStatus _subagentWaxStatus(String status) => switch (status) {
  'completed' => WaxSealStatus.ok,
  'failed' ||
  'error' ||
  'timed_out' ||
  'indeterminate_halt' => WaxSealStatus.error,
  'waiting_approval' ||
  'conflict_preserved' ||
  'review_pending' ||
  'backoff_wait' => WaxSealStatus.warn,
  _ => WaxSealStatus.neutral,
};

/// Header bar for [SubagentLiveDrawer] with profile, status, held-by badge,
/// Stop/Continue button, Conflict launcher, and Close button.
Widget buildSubagentDrawerHeader(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required EngineAgentRun run,
  required bool sendingControl,
  required Future<void> Function(String action) onControl,
  required VoidCallback onClose,
  VoidCallback? onOpenConflict,
}) {
  final headerBg = theme.reducedEffects
      ? theme.bgSurface
      : theme.bgSurface.withValues(alpha: 0.45);
  return ColoredBox(
    color: headerBg,
    child: BistreSpacing.only(s: 16, t: 14, e: 12, b: 12).pad(
      bistreColumn([
        BistrePanelHeader(
          title: l10n.t(L10nKey.subagentDrawerTitle),
          badge: buildSubagentControlButton(
            l10n,
            run,
            busy: sendingControl,
            onPressed: () =>
                unawaited(onControl(run.isActive ? 'stop' : 'continue')),
          ),
          badgeGap: 8,
          trailing: bistreCloseButton(
            l10n.t(L10nKey.subagentDrawerClose),
            onClose,
            size: 14,
            dimension: 32,
          ),
          trailingGap: 6,
        ),
        bistreWrap(
          [
            WaxSealBadge(
              label: l10n.t(subagentStatusKey(run.status)),
              status: _subagentWaxStatus(run.status),
            ),
            InkText.caption(
              l10n.joinMeta([
                l10n.t(subagentProfileKey(run)),
                if (subagentHeldByKey(run.heldBy) case final h?) l10n.t(h),
              ]),
              color: theme.inkSecondary,
            ),
            if (run.hasPendingWorktreeReview && onOpenConflict != null)
              EngravedButton(
                label: l10n.t(
                  run.isReviewPending
                      ? L10nKey.subagentReviewOpen
                      : L10nKey.subagentConflictOpen,
                ),
                compact: true,
                onPressed: onOpenConflict,
              ),
          ],
          spacing: 10,
          runSpacing: 6,
          center: true,
        ),
      ], spacing: 8),
    ),
  );
}

/// Pinned inline error banner pairing a geometric [BistreStatusMark], localized
/// message, optional Retry/Dismiss actions, and optional sibling [BistreLiveStatus.announcer].
class SubagentInlineErrorBanner extends StatelessWidget {
  const SubagentInlineErrorBanner({
    super.key,
    required this.message,
    this.onRetry,
    this.onDismiss,
    this.busy = false,
    this.announce = true,
  });

  final String message;
  final VoidCallback? onRetry, onDismiss;
  final bool busy, announce;

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context), l = BistreLocalizations.of(context);
    final card = subagentSurfaceBox(
      t,
      color: t.statusErr.withValues(alpha: 0.08),
      borderColor: t.statusErr.withValues(alpha: 0.35),
      padding: BistreSpacing.xy(12, 8),
      child: bistreRow(
        [
          BistreStatusMark(
            shape: BistreStatusShape.triangle,
            color: t.statusErr,
            size: 12,
            semanticsLabel: l.t(L10nKey.asyncPanelErrorLabel),
          ),
          InkText.compact(message, color: t.inkPrimary).exp,
          if (onRetry case final retry?)
            EngravedButton(
              label: l.t(L10nKey.commonRetry),
              compact: true,
              onPressed: busy ? null : retry,
            ),
          if (onDismiss case final dismiss?)
            bistreCloseButton(
              l.t(L10nKey.shellDismiss),
              dismiss,
              dimension: 26,
            ),
        ],
        spacing: 8,
        max: true,
      ),
    );
    return announce
        ? BistreLiveStatus.beside(announcement: message, child: card)
        : card;
  }
}

/// Expandable step row for two-stage bounded subagent transcript inspection.
class SubagentStepRow extends StatelessWidget {
  const SubagentStepRow({
    super.key,
    required this.row,
    required this.open,
    required this.entries,
    required this.onToggle,
    this.loading = false,
    this.errorMessage,
    this.onRetry,
  });

  final EngineSubagentTranscriptIndexRow row;
  final bool open, loading;
  final List<EngineSubagentTranscriptEntry>? entries;
  final VoidCallback onToggle;
  final VoidCallback? onRetry;
  final String? errorMessage;

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context), l = BistreLocalizations.of(context);
    final stepTitle = l.t(L10nKey.subagentDrawerStepLabel, {'step': row.step});
    final sub = row.toolName != null && row.toolName!.isNotEmpty
        ? bidiIsolateLtr(row.toolName!)
        : l.t(subagentEventTypeKey(row.eventType));
    final rawTarget = row.targetSummary?.trim();
    final target = rawTarget != null && rawTarget.isNotEmpty
        ? bidiIsolateLtr(rawTarget)
        : null;
    final sLabel = l.t(subagentStepStatusKey(row.errorFlag, row.status));
    final sColor = subagentStepStatusColor(t, row.errorFlag, row.status);
    return BistreSpacing.only(b: 8).pad(
      DecoratedBox(
        decoration: BoxDecoration(
          color: t.bgSurface,
          borderRadius: BistreRadius.circular(BistreRadius.r10),
          border: Border.all(
            color: t.reducedEffects ? t.borderControl : t.borderHairline,
          ),
          boxShadow: t.cardShadow,
        ),
        child: BistreSpacing.xy(10, 2).pad(
          bistreColumn([
            PressFeedback(
              pressScale: kRowPressScale,
              hoverScale: 1,
              child: PressableArea(
                label: l.joinMeta([stepTitle, sub, ?target, sLabel]),
                expanded: open,
                onPressed: onToggle,
                child: BistreSpacing.symV(target != null ? 6 : 2).pad(
                  bistreRow(
                    [
                      BistreStatusMark(
                        shape: BistreStatusShape.dot,
                        color: sColor,
                        size: 7,
                      ),
                      bistreColumn(
                        [
                          InkText.compact(
                            l.joinMeta([stepTitle, sub]),
                            singleLine: true,
                            tabularFigures: true,
                          ),
                          if (target != null)
                            InkText.caption(
                              target,
                              color: t.inkMuted,
                              singleLine: true,
                            ),
                        ],
                        spacing: 2,
                        start: true,
                      ).exp,
                      InkText.caption(
                        sLabel,
                        color: sColor,
                        fontWeight: FontWeight.w500,
                        singleLine: true,
                      ),
                      BistreIcon(
                        open
                            ? BistreUiIcon.chevronUp
                            : BistreUiIcon.chevronDown,
                        size: 12,
                        color: t.inkMuted,
                      ),
                    ],
                    spacing: 8,
                    max: true,
                  ).constrain(minHeight: 36),
                ),
              ),
            ),
            DisclosureReveal(
              open: open,
              child: _buildDisclosureBody(t, l, sColor),
            ),
          ]),
        ),
      ),
    );
  }

  Widget _buildDisclosureBody(
    BistreThemeData t,
    BistreLocalizationController l,
    Color accentColor,
  ) => BistreSpacing.steb(4, 2, 2, 8).pad(
    DecoratedBox(
      decoration: BoxDecoration(
        border: BorderDirectional(
          start: BorderSide(
            color: accentColor.withValues(alpha: t.reducedEffects ? 0.8 : 0.36),
            width: 1.5,
          ),
        ),
      ),
      child: BistreSpacing.only(s: 10).pad(
        bistreColumn([
          if (loading)
            BistreLiveStatus(
              announcement: l.t(L10nKey.asyncPanelLoading),
              child: const FolioProgressBar(progress: null),
            )
          else if (errorMessage case final err? when err.isNotEmpty)
            SubagentInlineErrorBanner(message: err, onRetry: onRetry)
          else if (entries == null)
            InkText.caption(
              l.t(L10nKey.subagentDrawerExpandStep),
              color: t.inkMuted,
            )
          else
            for (final entry in entries!) _buildEntrySlice(t, l, entry),
        ], spacing: 6),
      ),
    ),
  );

  Widget _buildEntrySlice(
    BistreThemeData t,
    BistreLocalizationController l,
    EngineSubagentTranscriptEntry entry,
  ) {
    final actorBadge = switch (entry.role.toLowerCase()) {
      'user' => l.t(L10nKey.subagentActorYou),
      'orchestrator' => l.t(L10nKey.subagentHeldByOrchestrator),
      _ => null,
    };
    return subagentSurfaceBox(
      t,
      color: entry.toolName != null ? t.codeCardSurface : t.bgElevated,
      borderColor: t.reducedEffects ? t.borderControl : t.borderHairline,
      child: bistreColumn(
        [
          if (actorBadge != null)
            InkText.caption(actorBadge, color: t.accentBrass),
          InkText(
            entry.content,
            role: entry.toolName != null
                ? InkTextRole.codeBlock
                : InkTextRole.bodyCompact,
            color: t.inkPrimary,
          ),
          if (entry.truncated)
            InkText.caption(
              l.t(L10nKey.subagentDrawerTruncated),
              color: t.inkMuted,
            ),
        ],
        spacing: 4,
        start: true,
      ),
    );
  }
}

/// IME-safe Direct Subagent Composer for guiding, interrupting, or redirecting a subagent.
class SubagentDirectComposer extends StatelessWidget {
  const SubagentDirectComposer({
    super.key,
    required this.run,
    required this.controller,
    required this.focusNode,
    required this.sendingControl,
    required this.onSubmit,
  });

  final EngineAgentRun run;
  final TextEditingController controller;
  final FocusNode focusNode;
  final bool sendingControl;
  final void Function({bool interrupt}) onSubmit;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final hint = l10n.t(
      run.isActive
          ? L10nKey.subagentComposerPlaceholderRunning
          : L10nKey.subagentComposerPlaceholderStopped,
    );
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.reducedEffects
            ? theme.bgSurface
            : theme.bgSurface.withValues(alpha: 0.45),
        border: Border(top: BorderSide(color: theme.borderHairline)),
      ),
      child: BistreSpacing.steb(16, 12, 16, 14).pad(
        bistreColumn([
          QuillInput(
            controller: controller,
            focusNode: focusNode,
            placeholder: hint,
            semanticsLabel: hint,
            onSubmitted: onSubmit,
            maxLines: 3,
            compact: true,
          ),
          bistreWrap(
            [
              for (final (k, pri, fn) in [
                if (run.isActive) ...[
                  (L10nKey.subagentActionSteer, false, onSubmit),
                  (
                    L10nKey.subagentActionInterruptContinue,
                    true,
                    () => onSubmit(interrupt: true),
                  ),
                ] else
                  (L10nKey.subagentActionRedirect, true, onSubmit),
              ])
                EngravedButton(
                  label: l10n.t(k),
                  compact: true,
                  primary: pri,
                  onPressed: sendingControl ? null : fn,
                ),
            ],
            spacing: 8,
            runSpacing: 6,
            alignment: WrapAlignment.end,
          ),
        ], spacing: 8),
      ),
    );
  }
}
