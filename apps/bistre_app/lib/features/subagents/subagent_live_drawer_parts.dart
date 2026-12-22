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
    final stepTitle = l10n.t(L10nKey.subagentDrawerStepLabel, {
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
                  (open ? BistreUiIcon.chevronUp : BistreUiIcon.chevronDown)
                      .glyph(12, theme.inkMuted),
                ],
              ).constrain(minHeight: 36),
            ),
          ),
          DisclosureReveal(
            open: open,
            child: BistreSpacing.only(s: 15, t: 4).pad(
              Column(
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
    return bistrePanel(
      theme.bgSurface,
      radius: BistreRadius.control,
      border: theme.borderHairline,
      child: const EdgeInsetsDirectional.all(8).pad(
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 3,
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
    child: bistrePanel(
      theme.bgSurface,
      radius: BistreRadius.control,
      border: theme.borderControl,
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
        children: [
          _buildInputBox(theme, placeholder),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            alignment: WrapAlignment.end,
            children: [
              for (final (k, fn, primary)
                  in run.isActive
                      ? [
                          (L10nKey.subagentActionSteer, onSubmit, false),
                          (
                            L10nKey.subagentActionInterruptContinue,
                            () => onSubmit(interrupt: true),
                            true,
                          ),
                        ]
                      : [(L10nKey.subagentActionRedirect, onSubmit, true)])
                EngravedButton(
                  label: l10n.t(k),
                  compact: true,
                  primary: primary,
                  onPressed: sendingControl ? null : fn,
                ),
            ],
          ),
        ],
      ),
    );
  }
}
