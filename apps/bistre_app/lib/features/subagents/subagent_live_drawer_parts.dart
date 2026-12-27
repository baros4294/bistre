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

/// Localizes an optional diagnostic key or raw error message, returning `''` when absent.
String localizeSubagentErrorKey(BistreLocalizationController l, String? key) =>
    key != null && key.isNotEmpty ? l.tRawKey(key) : '';

BistreStatusShape _subagentStatusShape(
  String status, {
  bool errorFlag = false,
}) {
  if (errorFlag) return BistreStatusShape.triangle;
  return switch (status.toLowerCase()) {
    'completed' || 'ok' => BistreStatusShape.filledCheck,
    'failed' ||
    'error' ||
    'timed_out' ||
    'indeterminate_halt' ||
    'conflict_preserved' => BistreStatusShape.triangle,
    'waiting_approval' ||
    'awaiting_approval' ||
    'review_pending' ||
    'backoff_wait' => BistreStatusShape.dot,
    'stopped' || 'interrupted' || 'cancelled' => BistreStatusShape.dash,
    _ => BistreStatusShape.ring,
  };
}

Widget _subagentLiveHaloDot(Color color, {double size = 8}) => Container(
  width: size + 4,
  height: size + 4,
  alignment: Alignment.center,
  decoration: BoxDecoration(
    shape: BoxShape.circle,
    color: color.withValues(alpha: 0.22),
  ),
  child: Container(
    width: size - 2,
    height: size - 2,
    decoration: BoxDecoration(shape: BoxShape.circle, color: color),
  ),
);

/// Calm editorial header bar for [SubagentLiveDrawer]: title, Stop/Continue, Close,
/// geometric status mark with semantic label, profile, ownership, and optional conflict action.
Widget buildSubagentDrawerHeader(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required EngineAgentRun run,
  required bool sendingControl,
  bool reduceMotionOverride = false,
  required Future<void> Function(String action) onControl,
  required VoidCallback onClose,
  VoidCallback? onOpenConflict,
}) {
  final statusColor = subagentStatusColor(theme, run.status);
  final statusLabel = l10n.t(subagentStatusKey(run.status));
  final meta = l10n.joinMeta([
    l10n.t(subagentProfileKey(run)),
    if (subagentHeldByKey(run.heldBy) case final h?) l10n.t(h),
  ]);
  return ColoredBox(
    color: theme.reducedEffects
        ? theme.bgSurface
        : BistreHsv.blendOver(
            theme.bgSurface.withValues(alpha: theme.isDark ? 0.50 : 0.55),
            theme.bgElevated,
          ),
    child: BistreSpacing.steb(16, 14, 12, 12).pad(
      bistreColumn([
        BistrePanelHeader(
          title: l10n.t(L10nKey.subagentDrawerTitle),
          titleColor: theme.inkPrimary,
          badge: _subagentHeaderTextAction(
            theme,
            label: l10n.t(
              run.isActive
                  ? L10nKey.subagentActionStop
                  : L10nKey.subagentActionContinue,
            ),
            color: run.isActive ? theme.statusErr : theme.accentWax,
            busy: sendingControl,
            onPressed: () =>
                unawaited(onControl(run.isActive ? 'stop' : 'continue')),
          ),
          badgeGap: 8,
          trailing: bistreCloseButton(
            l10n.t(L10nKey.subagentDrawerClose),
            onClose,
            size: 14,
            dimension: 30,
          ),
          trailingGap: 6,
        ),
        bistreWrap(
          [
            bistreRow([
              if (run.isActive)
                _subagentLiveHaloDot(statusColor, size: 8)
              else
                BistreStatusMark(
                  shape: _subagentStatusShape(run.status),
                  color: statusColor,
                  size: 9,
                ),
              InkText.caption(
                statusLabel,
                color: statusColor,
                fontWeight: FontWeight.w600,
                singleLine: true,
              ),
            ], spacing: 6),
            Container(
              width: 1,
              height: 12,
              color: theme.reducedEffects
                  ? theme.borderControl
                  : theme.borderHairline,
            ),
            InkText.caption(meta, color: theme.inkSecondary),
            if (run.hasPendingWorktreeReview && onOpenConflict != null)
              EngravedButton(
                label: l10n.t(
                  run.isReviewPending
                      ? L10nKey.subagentReviewOpen
                      : L10nKey.subagentConflictOpen,
                ),
                compact: true,
                primary: true,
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

Widget _subagentHeaderTextAction(
  BistreThemeData theme, {
  required String label,
  required Color color,
  required bool busy,
  required VoidCallback onPressed,
}) => EngravedButton(
  label: label,
  compact: true,
  borderless: true,
  destructive: color == theme.statusErr,
  onPressed: busy ? null : onPressed,
);

/// Pinned inline error strip pairing a geometric [BistreStatusMark], localized message,
/// optional Retry/Dismiss actions, and optional sibling [BistreLiveStatus.announcer].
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
    final strip = bistrePanel(
      t.statusErr.withValues(alpha: t.isDark ? 0.12 : 0.07),
      radius: BistreRadius.control,
      border: t.statusErr.withValues(alpha: t.reducedEffects ? 0.8 : 0.32),
      padding: BistreSpacing.xy(10, 8),
      child: bistreRow(
        [
          BistreStatusMark(
            shape: BistreStatusShape.triangle,
            color: t.statusErr,
            size: 11,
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
        ? BistreLiveStatus.beside(announcement: message, child: strip)
        : strip;
  }
}

/// Hairline-separated editorial step row for two-stage bounded subagent transcript inspection.
class SubagentStepRow extends StatelessWidget {
  const SubagentStepRow({
    super.key,
    required this.row,
    required this.open,
    required this.entries,
    required this.onToggle,
    this.loading = false,
    this.reduceMotionOverride = false,
    this.errorMessage,
    this.onRetry,
  });

  final EngineSubagentTranscriptIndexRow row;
  final bool open, loading, reduceMotionOverride;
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
    final sShape = _subagentStatusShape(row.status, errorFlag: row.errorFlag);
    final isRunning = !row.errorFlag && row.status.toLowerCase() == 'running';
    final microDur = BistreMotion.microDuration(
      context,
      reduceMotionOverride: reduceMotionOverride,
    );
    final rowBg = open
        ? (t.reducedEffects ? t.bgSurface : t.bgSurface.withValues(alpha: 0.55))
        : null;

    return ColoredBox(
      color: rowBg ?? const Color(0x00000000),
      child: bistreColumn([
        PressableArea(
          label: l.joinMeta([stepTitle, sub, ?target, sLabel]),
          expanded: open,
          selected: open,
          borderRadius: BorderRadius.zero,
          onPressed: onToggle,
          child:
              BistreSpacing.steb(
                16,
                target != null ? 9 : 7,
                14,
                target != null ? 9 : 7,
              ).pad(
                bistreRow(
                  [
                    AnimatedSwitcher(
                      duration: microDur,
                      switchInCurve: BistreMotion.easeOut,
                      switchOutCurve: BistreMotion.easeIn,
                      transitionBuilder: (child, anim) => ScaleTransition(
                        scale: Tween<double>(
                          begin: 0.82,
                          end: 1.0,
                        ).animate(anim),
                        child: FadeTransition(opacity: anim, child: child),
                      ),
                      child: isRunning
                          ? KeyedSubtree(
                              key: const ValueKey<String>('running'),
                              child: _subagentLiveHaloDot(sColor, size: 8),
                            )
                          : BistreStatusMark(
                              key: ValueKey<BistreStatusShape>(sShape),
                              shape: sShape,
                              color: sColor,
                              size: 9,
                            ),
                    ),
                    bistreColumn(
                      [
                        InkText.compact(
                          l.joinMeta([stepTitle, sub]),
                          color: t.inkPrimary,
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
                    RepaintBoundary(
                      child: AnimatedRotation(
                        turns: open ? 0.5 : 0.0,
                        duration: microDur,
                        curve: BistreMotion.easeOut,
                        child: BistreIcon(
                          BistreUiIcon.chevronDown,
                          size: 12,
                          color: t.inkMuted,
                        ),
                      ),
                    ),
                  ],
                  spacing: 8,
                  max: true,
                ).constrain(minHeight: 32),
              ),
        ),
        DisclosureReveal(
          open: open,
          reduceMotionOverride: reduceMotionOverride,
          child: _buildDisclosureBody(t, l, sColor),
        ),
      ]),
    );
  }

  Widget _buildDisclosureBody(
    BistreThemeData t,
    BistreLocalizationController l,
    Color accentColor,
  ) => BistreSpacing.steb(20, 2, 16, 12).pad(
    DecoratedBox(
      decoration: BoxDecoration(
        border: BorderDirectional(
          start: BorderSide(
            color: accentColor.withValues(alpha: t.reducedEffects ? 0.8 : 0.36),
            width: 1.5,
          ),
        ),
      ),
      child: BistreSpacing.only(s: 12).pad(
        bistreColumn([
          if (loading)
            BistreLiveStatus(
              announcement: l.t(L10nKey.asyncPanelLoading),
              child: FolioProgressBar(
                progress: null,
                reduceMotionOverride: reduceMotionOverride,
              ),
            )
          else if (errorMessage case final err? when err.isNotEmpty)
            SubagentInlineErrorBanner(message: err, onRetry: onRetry)
          else if (entries == null)
            InkText.caption(
              l.t(L10nKey.subagentDrawerExpandStep),
              color: t.inkMuted,
            )
          else
            for (var i = 0; i < entries!.length; i++) ...[
              if (i > 0) const FolioDivider(),
              _buildEntrySlice(t, l, entries![i]),
            ],
        ], spacing: 8),
      ),
    ),
  );

  Widget _buildEntrySlice(
    BistreThemeData t,
    BistreLocalizationController l,
    EngineSubagentTranscriptEntry entry,
  ) {
    final role = entry.role.toLowerCase();
    final isUser = role == 'user';
    final actorLabel = switch (role) {
      'user' => l.t(L10nKey.subagentActorYou),
      'orchestrator' => l.t(L10nKey.subagentHeldByOrchestrator),
      _ => null,
    };
    final isTool = entry.toolName != null;
    final contentWidget = InkText(
      entry.content,
      role: isTool ? InkTextRole.codeBlock : InkTextRole.bodyCompact,
      color: t.inkPrimary,
    );
    return bistreColumn(
      [
        if (actorLabel != null)
          bistreRow([
            BistreStatusMark(
              shape: isUser ? BistreStatusShape.dot : BistreStatusShape.ring,
              color: isUser ? t.accentBrass : t.inkMuted,
              size: 7,
            ),
            InkText.caption(
              actorLabel,
              color: isUser ? t.accentBrass : t.inkSecondary,
              fontWeight: FontWeight.w500,
            ),
          ], spacing: 6),
        if (isTool)
          bistrePanel(
            t.codeCardSurface,
            radius: BistreRadius.tiny,
            border: t.reducedEffects ? t.borderControl : null,
            padding: const EdgeInsetsDirectional.all(8),
            child: contentWidget,
          )
        else
          contentWidget,
        if (entry.truncated)
          InkText.caption(
            l.t(L10nKey.subagentDrawerTruncated),
            color: t.inkMuted,
          ),
      ],
      spacing: 5,
      start: true,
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
    return BistreSpacing.steb(16, 12, 16, 14).pad(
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
      ], spacing: 10),
    );
  }
}
