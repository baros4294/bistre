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

/// Header bar for [SubagentLiveDrawer] with profile, status, held-by badge,
/// Stop/Continue button, Conflict launcher, and Close button.
class SubagentDrawerHeader extends StatelessWidget {
  const SubagentDrawerHeader({
    super.key,
    required this.run,
    required this.sendingControl,
    required this.onControl,
    required this.onClose,
    this.onOpenConflict,
  });

  final EngineAgentRun run;
  final bool sendingControl;
  final Future<void> Function(String action) onControl;
  final VoidCallback onClose;
  final VoidCallback? onOpenConflict;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final statusColor = subagentStatusColor(theme, run.status);
    final heldByKey = subagentHeldByKey(run.heldBy);
    return BistreSpacing.steb(14, 12, 10, 10).pad(
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6,
        children: [
          Row(
            spacing: 6,
            children: [
              InkText.label(l10n.t(L10nKey.subagentDrawerTitle)).exp,
              EngravedButton(
                label: l10n.t(
                  run.isActive
                      ? L10nKey.subagentActionStop
                      : L10nKey.subagentActionContinue,
                ),
                compact: true,
                destructive: run.isActive,
                onPressed: sendingControl
                    ? null
                    : () => unawaited(
                        onControl(run.isActive ? 'stop' : 'continue'),
                      ),
              ),
              bistreCloseButton(
                l10n.t(L10nKey.subagentDrawerClose),
                onClose,
                size: 14,
                dimension: 32,
              ),
            ],
          ),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              InkText.caption(
                l10n.t(subagentProfileKey(run)),
                color: theme.inkSecondary,
              ),
              InkText.caption(
                l10n.t(subagentStatusKey(run.status)),
                color: statusColor,
              ),
              if (heldByKey != null)
                InkText.caption(l10n.t(heldByKey), color: theme.accentBrass),
              if (run.isConflictPreserved && onOpenConflict != null)
                EngravedButton(
                  label: l10n.t(L10nKey.subagentConflictOpen),
                  compact: true,
                  onPressed: onOpenConflict,
                ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Pinned inline error banner pairing a geometric [BistreStatusMark], localized
/// message, optional Retry/Dismiss actions, and [BistreLiveStatus] announcement.
class SubagentInlineErrorBanner extends StatelessWidget {
  const SubagentInlineErrorBanner({
    super.key,
    required this.message,
    this.onRetry,
    this.onDismiss,
    this.busy = false,
    this.margin = EdgeInsetsDirectional.zero,
  });

  final String message;
  final VoidCallback? onRetry, onDismiss;
  final bool busy;
  final EdgeInsetsGeometry margin;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return margin.pad(
      BistreLiveStatus(
        announcement: message,
        excludeSemantics: false,
        child: DecoratedBox(
          decoration: bistreBox(
            color: theme.statusErr.withValues(alpha: 0.08),
            radius: BistreRadius.control,
            borderColor: theme.statusErr.withValues(alpha: 0.35),
          ),
          child: BistreSpacing.xy(12, 8).pad(
            Row(
              spacing: 8,
              children: [
                BistreStatusMark(
                  shape: BistreStatusShape.triangle,
                  color: theme.statusErr,
                  size: 12,
                  semanticsLabel: l10n.t(L10nKey.asyncPanelErrorLabel),
                ),
                InkText.compact(message, color: theme.inkPrimary).exp,
                if (onRetry case final retry?)
                  EngravedButton(
                    label: l10n.t(L10nKey.commonRetry),
                    compact: true,
                    onPressed: busy ? null : retry,
                  ),
                if (onDismiss case final dismiss?)
                  bistreCloseButton(
                    l10n.t(L10nKey.shellDismiss),
                    dismiss,
                    dimension: 26,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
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
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final stepTitle = l10n.t(L10nKey.subagentDrawerStepLabel, <String, Object?>{
      'step': row.step,
    });
    final subtitle = row.toolName != null && row.toolName!.isNotEmpty
        ? bidiIsolateLtr(row.toolName!)
        : row.eventType;
    return BistreSpacing.only(b: 8).pad(
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          PressFeedback(
            pressScale: kRowPressScale,
            hoverScale: 1,
            child: PressableArea(
              label: '$stepTitle $subtitle',
              expanded: open,
              onPressed: onToggle,
              child: Row(
                spacing: 8,
                children: [
                  SizedBox.square(
                    dimension: 7,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: row.errorFlag
                            ? theme.statusErr
                            : subagentStatusColor(theme, row.status),
                        shape: BoxShape.circle,
                      ),
                    ),
                  ),
                  InkText.compact(
                    l10n.joinMeta(<String>[stepTitle, subtitle]),
                    singleLine: true,
                  ).exp,
                  BistreIcon(
                    open ? BistreUiIcon.chevronUp : BistreUiIcon.chevronDown,
                    size: 12,
                    color: theme.inkMuted,
                  ),
                ],
              ).constrain(minHeight: 36),
            ),
          ),
          DisclosureReveal(
            open: open,
            child: BistreSpacing.only(s: 15, t: 4).pad(_buildBody(theme, l10n)),
          ),
        ],
      ),
    );
  }

  Widget _buildBody(BistreThemeData theme, BistreLocalizationController l10n) =>
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6,
        children: [
          if (loading)
            BistreLiveStatus(
              announcement: l10n.t(L10nKey.asyncPanelLoading),
              child: const FolioSkeletonRows(rowCount: 2),
            )
          else if (errorMessage case final err? when err.isNotEmpty)
            SubagentInlineErrorBanner(message: err, onRetry: onRetry)
          else if (entries == null)
            InkText.caption(
              l10n.t(L10nKey.subagentDrawerExpandStep),
              color: theme.inkMuted,
            )
          else
            for (final entry in entries!) _SubagentEntrySlice(entry: entry),
        ],
      );
}

class _SubagentEntrySlice extends StatelessWidget {
  const _SubagentEntrySlice({required this.entry});

  final EngineSubagentTranscriptEntry entry;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final roleLower = entry.role.toLowerCase();
    final actorBadge = roleLower == 'user'
        ? l10n.t(L10nKey.subagentActorYou)
        : roleLower == 'orchestrator'
        ? l10n.t(L10nKey.subagentHeldByOrchestrator)
        : null;
    return FolioSurface(
      borderRadius: BistreRadius.r8,
      padding: const EdgeInsetsDirectional.all(8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 4,
        children: [
          if (actorBadge != null)
            InkText.caption(actorBadge, color: theme.accentBrass),
          InkText(
            entry.content,
            role: entry.toolName != null
                ? InkTextRole.codeBlock
                : InkTextRole.bodyCompact,
            color: theme.inkPrimary,
          ),
          if (entry.truncated)
            InkText.caption(
              l10n.t(L10nKey.subagentDrawerTruncated),
              color: theme.inkMuted,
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
    required this.onKeyEvent,
    required this.onSubmit,
  });

  final EngineAgentRun run;
  final TextEditingController controller;
  final FocusNode focusNode;
  final bool sendingControl;
  final KeyEventResult Function(FocusNode, KeyEvent) onKeyEvent;
  final void Function({bool interrupt}) onSubmit;

  Widget _buildInputBox(BistreThemeData theme, String placeholder) => Focus(
    onKeyEvent: onKeyEvent,
    child: DecoratedBox(
      decoration: bistreBox(
        color: theme.bgSurface,
        radius: BistreRadius.control,
        borderColor: theme.borderControl,
      ),
      child: BistreSpacing.xy(10, 8).pad(
        Stack(
          children: [
            ValueListenableBuilder<TextEditingValue>(
              valueListenable: controller,
              builder: (_, val, _) => val.text.isEmpty
                  ? IgnorePointer(
                      child: InkText.compact(
                        placeholder,
                        color: theme.inkMuted,
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
            EditableText(
              controller: controller,
              focusNode: focusNode,
              style: BistreTypography.bodyCompact(
                theme.inkPrimary,
                config: theme.typography,
              ),
              cursorColor: theme.accentBrass,
              backgroundCursorColor: theme.bgSurface,
              maxLines: 3,
              minLines: 1,
            ),
          ],
        ),
      ),
    ),
  );

  Widget _buildActionRow(BistreLocalizationController l10n) => Wrap(
    spacing: 8,
    runSpacing: 6,
    alignment: WrapAlignment.end,
    children: [
      if (run.isActive) ...[
        EngravedButton(
          label: l10n.t(L10nKey.subagentActionSteer),
          compact: true,
          onPressed: sendingControl ? null : onSubmit,
        ),
        EngravedButton(
          label: l10n.t(L10nKey.subagentActionInterruptContinue),
          compact: true,
          primary: true,
          onPressed: sendingControl ? null : () => onSubmit(interrupt: true),
        ),
      ] else
        EngravedButton(
          label: l10n.t(L10nKey.subagentActionRedirect),
          compact: true,
          primary: true,
          onPressed: sendingControl ? null : onSubmit,
        ),
    ],
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final placeholder = l10n.t(
      run.isActive
          ? L10nKey.subagentComposerPlaceholderRunning
          : L10nKey.subagentComposerPlaceholderStopped,
    );
    return const EdgeInsetsDirectional.all(12).pad(
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8,
        children: [_buildInputBox(theme, placeholder), _buildActionRow(l10n)],
      ),
    );
  }
}
