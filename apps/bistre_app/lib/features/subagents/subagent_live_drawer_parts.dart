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

/// Small status indicator dot shared by subagent headers and step rows.
Widget subagentStatusDot(Color color, {double size = 7}) => Container(
  width: size,
  height: size,
  decoration: BoxDecoration(color: color, shape: BoxShape.circle),
);

/// Shared modal scrim backdrop with TalkBack dismiss semantics for subagent overlays.
Widget subagentScrimBackdrop({
  required BistreThemeData theme,
  required String label,
  required VoidCallback onDismiss,
}) => Positioned.fill(
  child: Semantics(
    button: true,
    label: label,
    child: GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onDismiss,
      child: ColoredBox(color: theme.scrim),
    ),
  ),
);

/// Shared close icon button for subagent drawers and conflict sheets.
Widget subagentCloseButton({
  required String semanticsLabel,
  required VoidCallback onPressed,
}) => BistreIconButton(
  icon: BistreUiIcon.close,
  size: 14,
  dimension: 32,
  semanticsLabel: semanticsLabel,
  onPressed: onPressed,
);

/// Shared 1-click Stop/Continue button for subagent headers and inspector rows.
Widget subagentToggleControlButton({
  required BistreLocalizationController l10n,
  required bool isActive,
  required bool disabled,
  required VoidCallback onStop,
  required VoidCallback onContinue,
}) => EngravedButton(
  label: l10n.t(
    isActive ? L10nKey.subagentActionStop : L10nKey.subagentActionContinue,
  ),
  compact: true,
  destructive: isActive,
  onPressed: disabled ? null : (isActive ? onStop : onContinue),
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
        children: [
          Row(
            children: [
              Expanded(
                child: InkText.label(l10n.t(L10nKey.subagentDrawerTitle)),
              ),
              subagentToggleControlButton(
                l10n: l10n,
                isActive: run.isActive,
                disabled: sendingControl,
                onStop: () => unawaited(onControl('stop')),
                onContinue: () => unawaited(onControl('continue')),
              ),
              const SizedBox(width: 6),
              subagentCloseButton(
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
    final stepTitle = l10n.t(L10nKey.subagentDrawerStepLabel, <String, Object?>{
      'step': row.step,
    });
    final subtitle = row.toolName != null && row.toolName!.isNotEmpty
        ? bidiIsolateLtr(row.toolName!)
        : l10n.t(subagentEventTypeKey(row.eventType));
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
                    subagentStatusDot(
                      row.errorFlag
                          ? theme.statusErr
                          : subagentStatusColor(theme, row.status),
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
                children: [
                  if (entries == null)
                    InkText.caption(
                      l10n.t(L10nKey.subagentDrawerExpandStep),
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
    return FolioSurface(
      customBorderRadius: BistreRadius.control,
      padding: const EdgeInsetsDirectional.all(8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (actorBadge != null) ...[
            InkText.caption(actorBadge, color: theme.accentBrass),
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
            InkText.caption(
              l10n.t(L10nKey.subagentDrawerTruncated),
              color: theme.inkMuted,
            ),
          ],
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
      decoration: BoxDecoration(
        color: theme.bgSurface,
        borderRadius: BistreRadius.control,
        border: Border.all(color: theme.borderControl),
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
      for (final (key, cb, primary)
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
          label: l10n.t(key),
          compact: true,
          primary: primary,
          onPressed: sendingControl ? null : cb,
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
    return Padding(
      padding: const EdgeInsetsDirectional.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildInputBox(theme, placeholder),
          const SizedBox(height: 8),
          _buildActionRow(l10n),
        ],
      ),
    );
  }
}
