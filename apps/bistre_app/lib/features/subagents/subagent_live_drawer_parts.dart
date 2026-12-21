import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/press_feedback.dart';
import '../../design/motion/disclosure_reveal.dart';
import '../../design/primitives/bistre_icons.dart';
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
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(14, 12, 10, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: InkText(
                  l10n.t(L10nKey.subagentDrawerTitle),
                  role: InkTextRole.labelStrong,
                ),
              ),
              if (run.isActive)
                EngravedButton(
                  label: l10n.t(L10nKey.subagentActionStop),
                  compact: true,
                  destructive: true,
                  onPressed: sendingControl
                      ? null
                      : () => unawaited(onControl('stop')),
                )
              else
                EngravedButton(
                  label: l10n.t(L10nKey.subagentActionContinue),
                  compact: true,
                  onPressed: sendingControl
                      ? null
                      : () => unawaited(onControl('continue')),
                ),
              const SizedBox(width: 6),
              BistreIconButton(
                icon: BistreUiIcon.close,
                size: 14,
                dimension: 32,
                semanticsLabel: l10n.t(L10nKey.subagentDrawerClose),
                onPressed: onClose,
              ),
            ],
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              InkText(
                l10n.t(subagentProfileKey(run)),
                role: InkTextRole.captionMeta,
                color: theme.inkSecondary,
              ),
              InkText(
                l10n.t(subagentStatusKey(run.status)),
                role: InkTextRole.captionMeta,
                color: statusColor,
              ),
              if (heldByKey != null)
                InkText(
                  l10n.t(heldByKey),
                  role: InkTextRole.captionMeta,
                  color: theme.accentBrass,
                ),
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
                      child: InkText(
                        l10n.joinMeta(<String>[stepTitle, subtitle]),
                        role: InkTextRole.bodyCompact,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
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
                children: [
                  if (entries == null)
                    InkText(
                      l10n.t(L10nKey.subagentDrawerExpandStep),
                      role: InkTextRole.captionMeta,
                      color: theme.inkMuted,
                    )
                  else
                    for (final entry in entries!) ...[
                      _SubagentEntrySlice(entry: entry),
                      const SizedBox(height: 6),
                    ],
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
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.bgSurface,
        borderRadius: BistreRadius.control,
        border: Border.all(color: theme.borderHairline),
      ),
      child: Padding(
        padding: const EdgeInsetsDirectional.all(8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (actorBadge != null) ...[
              InkText(
                actorBadge,
                role: InkTextRole.captionMeta,
                color: theme.accentBrass,
              ),
              const SizedBox(height: 3),
            ],
            InkText(
              entry.content,
              role: entry.toolName != null
                  ? InkTextRole.codeBlock
                  : InkTextRole.bodyCompact,
              color: theme.inkPrimary,
            ),
            if (entry.truncated) ...[
              const SizedBox(height: 4),
              InkText(
                l10n.t(L10nKey.subagentDrawerTruncated),
                role: InkTextRole.captionMeta,
                color: theme.inkMuted,
              ),
            ],
          ],
        ),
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
        children: [
          Focus(
            onKeyEvent: onKeyEvent,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: theme.bgSurface,
                borderRadius: BistreRadius.control,
                border: Border.all(color: theme.borderControl),
              ),
              child: Padding(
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
                              child: InkText(
                                placeholder,
                                role: InkTextRole.bodyCompact,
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
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            alignment: WrapAlignment.end,
            children: [
              if (run.isActive) ...[
                EngravedButton(
                  label: l10n.t(L10nKey.subagentActionSteer),
                  compact: true,
                  onPressed: sendingControl ? null : () => onSubmit(),
                ),
                EngravedButton(
                  label: l10n.t(L10nKey.subagentActionInterruptContinue),
                  compact: true,
                  primary: true,
                  onPressed: sendingControl
                      ? null
                      : () => onSubmit(interrupt: true),
                ),
              ] else
                EngravedButton(
                  label: l10n.t(L10nKey.subagentActionRedirect),
                  compact: true,
                  primary: true,
                  onPressed: sendingControl ? null : () => onSubmit(),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
