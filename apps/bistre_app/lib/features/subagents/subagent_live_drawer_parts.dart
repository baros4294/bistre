import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/press_feedback.dart';
import '../../design/motion/disclosure_reveal.dart';
import '../../design/overlays/overlay_focus_trap.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import 'subagent_models.dart';

/// Accessible modal overlay frame shared by [SubagentLiveDrawer] and [SubagentConflictSheet].
Widget subagentModalFrame(
  BistreThemeData theme, {
  required String debugLabel,
  required String closeLabel,
  required VoidCallback onClose,
  required AlignmentGeometry alignment,
  required BoxConstraints constraints,
  required BoxDecoration decoration,
  required Widget child,
  EdgeInsetsGeometry padding = EdgeInsets.zero,
}) => modalRouteSemantics(
  child: Stack(
    children: [
      Positioned.fill(
        child: Semantics(
          button: true,
          label: closeLabel,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onClose,
            child: ColoredBox(color: theme.scrim),
          ),
        ),
      ),
      Align(
        alignment: alignment,
        child: Padding(
          padding: padding,
          child: BistreOverlayFocusTrap(
            debugLabel: debugLabel,
            registerInPopoverRegistry: true,
            onDismiss: onClose,
            child: ConstrainedBox(
              constraints: constraints,
              child: DecoratedBox(decoration: decoration, child: child),
            ),
          ),
        ),
      ),
    ],
  ),
);

/// Shared Stop / Continue button for a subagent run.
Widget subagentStopContinueButton(
  BistreLocalizationController l10n,
  EngineAgentRun run, {
  required bool busy,
  required VoidCallback onPressed,
}) => EngravedButton(
  label: l10n.t(
    run.isActive ? L10nKey.subagentActionStop : L10nKey.subagentActionContinue,
  ),
  compact: true,
  destructive: run.isActive,
  onPressed: busy ? null : onPressed,
);

/// Shared worktree review / conflict sheet button for a subagent run.
Widget subagentWorktreeReviewButton(
  BistreLocalizationController l10n,
  EngineAgentRun run, {
  bool primary = false,
  required VoidCallback onPressed,
}) => EngravedButton(
  label: l10n.t(
    run.isReviewPending
        ? L10nKey.subagentReviewOpen
        : L10nKey.subagentConflictOpen,
  ),
  compact: true,
  primary: primary,
  onPressed: onPressed,
);

/// Bordered surface card shared across subagent inspector, drawer, and conflict views.
Widget subagentSurfaceBox(
  BistreThemeData theme, {
  required Widget child,
  EdgeInsetsGeometry padding = const EdgeInsetsDirectional.all(8),
  BorderRadiusGeometry radius = BistreRadius.control,
  Color? color,
  Color? borderColor,
}) => DecoratedBox(
  decoration: BoxDecoration(
    color: color ?? theme.bgSurface,
    borderRadius: radius,
    border: Border.all(color: borderColor ?? theme.borderHairline),
  ),
  child: Padding(padding: padding, child: child),
);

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
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(14, 12, 10, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6,
        children: [
          Row(
            spacing: 6,
            children: [
              Expanded(
                child: InkText.label(l10n.t(L10nKey.subagentDrawerTitle)),
              ),
              subagentStopContinueButton(
                l10n,
                run,
                busy: sendingControl,
                onPressed: () =>
                    unawaited(onControl(run.isActive ? 'stop' : 'continue')),
              ),
              BistreIconButton(
                icon: BistreUiIcon.close,
                size: 14,
                dimension: 32,
                semanticsLabel: l10n.t(L10nKey.subagentDrawerClose),
                onPressed: onClose,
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
              if (run.hasPendingWorktreeReview && onOpenConflict != null)
                subagentWorktreeReviewButton(
                  l10n,
                  run,
                  onPressed: onOpenConflict!,
                ),
            ],
          ),
        ],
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
  });

  final EngineSubagentTranscriptIndexRow row;
  final bool open;
  final List<EngineSubagentTranscriptEntry>? entries;
  final VoidCallback onToggle;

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
    return Padding(
      padding: const EdgeInsetsDirectional.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          PressFeedback(
            pressScale: kRowPressScale,
            hoverScale: 1,
            child: PressableArea(
              label: '$stepTitle $subtitle',
              expanded: open,
              onPressed: onToggle,
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 36),
                child: Row(
                  children: [
                    Container(
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(
                        color: row.errorFlag
                            ? theme.statusErr
                            : subagentStatusColor(theme, row.status),
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: InkText.compact(
                        l10n.joinMeta(<String>[stepTitle, subtitle]),
                        singleLine: true,
                      ),
                    ),
                    BistreIcon(
                      open ? BistreUiIcon.chevronUp : BistreUiIcon.chevronDown,
                      size: 12,
                      color: theme.inkMuted,
                    ),
                  ],
                ),
              ),
            ),
          ),
          DisclosureReveal(
            open: open,
            child: Padding(
              padding: const EdgeInsetsDirectional.only(start: 15, top: 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 6,
                children: [
                  if (entries == null)
                    InkText.caption(
                      l10n.t(L10nKey.subagentDrawerExpandStep),
                      color: theme.inkMuted,
                    )
                  else
                    for (final entry in entries!)
                      _SubagentEntrySlice(entry: entry),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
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
    return subagentSurfaceBox(
      theme,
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
    canRequestFocus: false,
    skipTraversal: true,
    onKeyEvent: onKeyEvent,
    child: subagentSurfaceBox(
      theme,
      borderColor: theme.borderControl,
      padding: const EdgeInsetsDirectional.symmetric(
        horizontal: 10,
        vertical: 8,
      ),
      child: Stack(
        children: [
          ValueListenableBuilder<TextEditingValue>(
            valueListenable: controller,
            builder: (_, val, _) => val.text.isEmpty
                ? IgnorePointer(
                    child: InkText.compact(placeholder, color: theme.inkMuted),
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
  );

  Widget _buildActionRow(BistreLocalizationController l10n) {
    Widget btn(L10nKey key, VoidCallback action, {bool primary = false}) =>
        EngravedButton(
          label: l10n.t(key),
          compact: true,
          primary: primary,
          onPressed: sendingControl ? null : action,
        );
    return Wrap(
      spacing: 8,
      runSpacing: 6,
      alignment: WrapAlignment.end,
      children: [
        if (run.isActive) ...[
          btn(L10nKey.subagentActionSteer, onSubmit),
          btn(
            L10nKey.subagentActionInterruptContinue,
            () => onSubmit(interrupt: true),
            primary: true,
          ),
        ] else
          btn(L10nKey.subagentActionRedirect, onSubmit, primary: true),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final placeholder = l10n.t(
      run.isActive
          ? L10nKey.subagentComposerPlaceholderRunning
          : L10nKey.subagentComposerPlaceholderStopped,
    );
    return Padding(
      padding: const EdgeInsetsDirectional.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8,
        children: [_buildInputBox(theme, placeholder), _buildActionRow(l10n)],
      ),
    );
  }
}
