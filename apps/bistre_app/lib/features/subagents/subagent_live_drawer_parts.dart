import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_status_mark.dart';
import '../../design/controls/press_feedback.dart';
import '../../design/motion/disclosure_reveal.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/bistre_live_status.dart';
import '../../design/primitives/folio_skeleton_rows.dart';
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
}) => DecoratedBox(
  decoration: bistreBox(
    color: color ?? theme.bgSurface,
    radius: radius,
    borderColor: borderColor ?? theme.borderHairline,
  ),
  child: padding.pad(child),
);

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
}) => BistreSpacing.only(s: 14, t: 12, e: 10, b: 10).pad(
  Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: 6,
    children: [
      BistrePanelHeader(
        title: l10n.t(L10nKey.subagentDrawerTitle),
        badge: buildSubagentControlButton(
          l10n,
          run,
          busy: sendingControl,
          onPressed: () =>
              unawaited(onControl(run.isActive ? 'stop' : 'continue')),
        ),
        badgeGap: 6,
        trailing: bistreCloseButton(
          l10n.t(L10nKey.subagentDrawerClose),
          onClose,
          size: 14,
          dimension: 32,
        ),
        trailingGap: 6,
      ),
      Wrap(
        spacing: 8,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          for (final (k, c) in [
            (subagentProfileKey(run), theme.inkSecondary),
            (
              subagentStatusKey(run.status),
              subagentStatusColor(theme, run.status),
            ),
            if (subagentHeldByKey(run.heldBy) case final h?)
              (h, theme.accentBrass),
          ])
            InkText.caption(l10n.t(k), color: c),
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
      ),
    ],
  ),
);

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
      child: Row(
        spacing: 8,
        children: [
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
    final sLabel = l.t(subagentStepStatusKey(row.errorFlag, row.status));
    final sColor = subagentStepStatusColor(t, row.errorFlag, row.status);
    return BistreSpacing.only(b: 8).pad(
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          PressFeedback(
            pressScale: kRowPressScale,
            hoverScale: 1,
            child: PressableArea(
              label: l.joinMeta([stepTitle, sub, sLabel]),
              expanded: open,
              onPressed: onToggle,
              child: Row(
                spacing: 8,
                children: [
                  BistreStatusMark(
                    shape: BistreStatusShape.dot,
                    color: sColor,
                    size: 7,
                  ),
                  InkText.compact(
                    l.joinMeta([stepTitle, sub]),
                    singleLine: true,
                  ).exp,
                  InkText.caption(sLabel, color: sColor, singleLine: true),
                  BistreIcon(
                    open ? BistreUiIcon.chevronUp : BistreUiIcon.chevronDown,
                    size: 12,
                    color: t.inkMuted,
                  ),
                ],
              ).constrain(minHeight: 36),
            ),
          ),
          DisclosureReveal(open: open, child: _buildDisclosureBody(t, l)),
        ],
      ),
    );
  }

  Widget _buildDisclosureBody(
    BistreThemeData t,
    BistreLocalizationController l,
  ) => BistreSpacing.only(s: 15, t: 4).pad(
    Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 6,
      children: [
        if (loading)
          BistreLiveStatus(
            announcement: l.t(L10nKey.asyncPanelLoading),
            child: const FolioSkeletonRows(rowCount: 2),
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
      ],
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
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 4,
        children: [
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
    final l10n = BistreLocalizations.of(context);
    final hint = l10n.t(
      run.isActive
          ? L10nKey.subagentComposerPlaceholderRunning
          : L10nKey.subagentComposerPlaceholderStopped,
    );
    return const EdgeInsetsDirectional.all(12).pad(
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8,
        children: [
          QuillInput(
            controller: controller,
            focusNode: focusNode,
            placeholder: hint,
            semanticsLabel: hint,
            onSubmitted: onSubmit,
            maxLines: 3,
            compact: true,
          ),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            alignment: WrapAlignment.end,
            children: [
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
          ),
        ],
      ),
    );
  }
}
