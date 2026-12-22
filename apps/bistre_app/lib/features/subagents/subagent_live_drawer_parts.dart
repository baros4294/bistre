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
import 'subagent_overlay_coordinator.dart'
    show buildSubagentControlButton, subagentStatusDot;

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
            buildSubagentControlButton(
              l10n,
              run,
              busy: sendingControl,
              onPressed: () =>
                  unawaited(onControl(run.isActive ? 'stop' : 'continue')),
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
              color: subagentStatusColor(theme, run.status),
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
                  subagentStatusDot(
                    row.errorFlag
                        ? theme.statusErr
                        : subagentStatusColor(theme, row.status),
                    7,
                  ),
                  InkText.compact(
                    l10n.joinMeta([stepTitle, subtitle]),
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
                      _buildEntrySlice(theme, l10n, entry),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

Widget _buildEntrySlice(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  EngineSubagentTranscriptEntry entry,
) {
  final role = entry.role.toLowerCase();
  final actorBadge = role == 'user'
      ? l10n.t(L10nKey.subagentActorYou)
      : role == 'orchestrator'
      ? l10n.t(L10nKey.subagentHeldByOrchestrator)
      : null;
  return bistrePanel(
    theme.bgSurface,
    radius: BistreRadius.control,
    border: theme.borderHairline,
    child: BistreSpacing.xy(8, 8).pad(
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
    EngravedButton actionBtn(
      L10nKey key,
      VoidCallback onTap, {
      bool primary = false,
    }) => EngravedButton(
      label: l10n.t(key),
      compact: true,
      primary: primary,
      onPressed: sendingControl ? null : onTap,
    );
    return BistreSpacing.xy(12, 12).pad(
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
              if (run.isActive) ...[
                actionBtn(L10nKey.subagentActionSteer, onSubmit),
                actionBtn(
                  L10nKey.subagentActionInterruptContinue,
                  () => onSubmit(interrupt: true),
                  primary: true,
                ),
              ] else
                actionBtn(
                  L10nKey.subagentActionRedirect,
                  onSubmit,
                  primary: true,
                ),
            ],
          ),
        ],
      ),
    );
  }
}
