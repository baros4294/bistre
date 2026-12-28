import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_status_mark.dart';
import '../../design/controls/press_feedback.dart';
import '../../design/layout/label_control_layout.dart';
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

BistreStatusShape _subagentRunStatusShape(EngineRunStatus status) =>
    switch (status) {
      EngineRunStatus.completed => BistreStatusShape.filledCheck,
      EngineRunStatus.failed ||
      EngineRunStatus.indeterminateHalt ||
      EngineRunStatus.conflictPreserved => BistreStatusShape.triangle,
      EngineRunStatus.waitingApproval ||
      EngineRunStatus.waitingForTasks ||
      EngineRunStatus.reviewPending ||
      EngineRunStatus.backoffWait => BistreStatusShape.dot,
      EngineRunStatus.stopped ||
      EngineRunStatus.interrupted ||
      EngineRunStatus.cancelled ||
      EngineRunStatus.incomplete ||
      EngineRunStatus.sleepPaused => BistreStatusShape.dash,
      EngineRunStatus.running => BistreStatusShape.ring,
    };

BistreStatusShape _subagentStepStatusShape(
  String status, {
  bool errorFlag = false,
}) {
  if (errorFlag) return BistreStatusShape.triangle;
  final normalized = status.trim().toLowerCase();
  if (normalized == 'ok') return BistreStatusShape.filledCheck;
  if (normalized == 'error' || normalized == 'timed_out') {
    return BistreStatusShape.triangle;
  }
  return switch (EngineRunStatus.tryParse(normalized)) {
    final parsed? => _subagentRunStatusShape(parsed),
    null => BistreStatusShape.ring,
  };
}

Widget _subagentLivePulse(
  Color color, {
  required bool reduceMotionOverride,
  double size = 7,
}) => StreamingPulseDot(
  color: color,
  size: size,
  reduceMotionOverride: reduceMotionOverride,
);

/// Header bar for [SubagentLiveDrawer]: title, Stop/Continue, Close,
/// live status, parent -> child handoff hierarchy, tabular telemetry, and conflict action.
Widget buildSubagentDrawerHeader(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  BuildContext? context,
  DateTime? now,
  required EngineAgentRun run,
  required bool sendingControl,
  bool reduceMotionOverride = false,
  required Future<void> Function(String action) onControl,
  required VoidCallback onClose,
  VoidCallback? onOpenConflict,
}) {
  final statusColor = subagentStatusColor(theme, run.status);
  final statusLabel = l10n.t(subagentStatusKey(run.status));
  final profile = l10n.t(subagentProfileKey(run));
  final heldKey = subagentHeldByKey(run.heldBy);
  final telemetry = l10n.joinMeta([
    if (run.maxSteps > 0) '${run.stepIndex}/${run.maxSteps}',
    if (now != null && run.createdAtMs > 0)
      formatSubagentElapsed(l10n, run, now),
    if (context != null && run.createdAtMs > 0)
      formatSubagentClockTimestamp(context, l10n, run.createdAtMs, now: now),
  ]);
  final reduceMotion = reduceMotionOverride || theme.reducedEffects;
  final compactActionWrap =
      context != null &&
      MediaQuery.textScalerOf(context).scale(14) >= 22 &&
      MediaQuery.sizeOf(context).width < 380;
  final controlAction = _subagentHeaderTextAction(
    theme,
    label: l10n.t(
      run.isActive
          ? L10nKey.subagentActionStop
          : L10nKey.subagentActionContinue,
    ),
    color: run.isActive ? theme.statusErr : theme.accentWax,
    busy: sendingControl,
    onPressed: () => unawaited(onControl(run.isActive ? 'stop' : 'continue')),
  );
  return ColoredBox(
    color: theme.reducedEffects
        ? theme.bgSurface
        : BistreHsv.blendOver(
            theme.bgSurface.withValues(alpha: theme.isDark ? 0.50 : 0.55),
            theme.bgElevated,
          ),
    child: BistreSpacing.steb(16, 14, 10, 12).pad(
      bistreColumn([
        BistrePanelHeader(
          title: l10n.t(L10nKey.subagentDrawerTitle),
          titleColor: theme.inkPrimary,
          badge: compactActionWrap ? null : controlAction,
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
            if (compactActionWrap) controlAction,
            bistreRow([
              if (run.isActive)
                _subagentLivePulse(
                  statusColor,
                  reduceMotionOverride: reduceMotion,
                )
              else
                BistreStatusMark(
                  shape: _subagentRunStatusShape(run.status),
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
            _buildHandoffBreadcrumb(theme, l10n, run, profile, heldKey),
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
        if (telemetry.isNotEmpty)
          InkText.caption(
            telemetry,
            color: theme.inkMuted,
            singleLine: true,
            tabularFigures: true,
          ),
      ], spacing: 6),
    ),
  );
}

Widget _buildHandoffBreadcrumb(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  EngineAgentRun run,
  String profile,
  L10nKey? heldKey,
) {
  final heldLabel = heldKey == null ? null : l10n.t(heldKey);
  if (!run.isSubagent) {
    return InkText.caption(
      l10n.joinMeta([profile, ?heldLabel]),
      color: theme.inkSecondary,
      singleLine: true,
    );
  }
  final parentLabel = l10n.t(L10nKey.subagentHeldByOrchestrator);
  final showHeldSuffix =
      heldKey != null && heldKey != L10nKey.subagentHeldByOrchestrator;
  return bistreWrap(
    [
      InkText.caption(parentLabel, color: theme.inkMuted, singleLine: true),
      BistreUiIcon.chevronEnd.glyph(10, theme.inkMuted),
      InkText.caption(
        showHeldSuffix ? l10n.joinMeta([profile, heldLabel!]) : profile,
        color: theme.inkSecondary,
        fontWeight: FontWeight.w500,
        singleLine: true,
      ),
    ],
    spacing: 4,
    runSpacing: 2,
    center: true,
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
    final bg = t.reducedEffects
        ? t.bgElevated
        : BistreHsv.blendOver(
            t.statusErr.withValues(alpha: t.isDark ? 0.12 : 0.07),
            t.bgSurface,
          );
    final errInk = BistreAccentOption.readableInk(
      t.statusErr,
      <Color>[bg, t.bgSurface],
      t.inkPrimary,
      minRatio: t.reducedEffects ? 7.0 : 4.5,
    );
    final label = InkText.compact(message, color: t.inkPrimary);
    final strip = bistrePanel(
      bg,
      radius: BistreRadius.control,
      border: errInk.withValues(alpha: t.reducedEffects ? 0.85 : 0.36),
      padding: BistreSpacing.xy(10, 8),
      child: bistreRow(
        [
          BistreStatusMark(
            shape: BistreStatusShape.triangle,
            color: errInk,
            size: 11,
            semanticsLabel: l.t(L10nKey.asyncPanelErrorLabel),
          ),
          (onRetry != null
                  ? LabelControlLayout(
                      gap: BistreSpacing.s8,
                      stackGap: 6,
                      minLabelWidth: 72,
                      scaleMinLabelWidth: false,
                      label: label,
                      control: EngravedButton(
                        label: l.t(L10nKey.commonRetry),
                        compact: true,
                        onPressed: busy ? null : onRetry,
                      ),
                    )
                  : label)
              .exp,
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

/// GPU-composited VSYNC reveal for newly arriving subagent transcript steps.
/// Static initial steps mount settled at `1.0`; reduced motion snaps in `0 ms`.
class SubagentStepReveal extends StatefulWidget {
  const SubagentStepReveal({
    super.key,
    required this.child,
    this.animateOnMount = false,
    this.reduceMotionOverride = false,
  });

  final Widget child;
  final bool animateOnMount, reduceMotionOverride;

  @override
  State<SubagentStepReveal> createState() => _SubagentStepRevealState();
}

class _SubagentStepRevealState extends State<SubagentStepReveal>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController(
    vsync: this,
    duration: BistreMotion.micro,
    value: widget.animateOnMount ? 0.0 : 1.0,
  );
  late final Animation<double> _opacity = CurvedAnimation(
    parent: _ctrl,
    curve: BistreMotion.easeOut,
  );
  late final Animation<Offset> _slide = Tween<Offset>(
    begin: const Offset(0, 0.06),
    end: Offset.zero,
  ).animate(_opacity);
  bool _started = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) return;
    _started = true;
    if (!widget.animateOnMount) return;
    final reduced = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    if (reduced) {
      _ctrl.value = 1.0;
    } else {
      unawaited(_ctrl.forward());
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_ctrl.value == 1.0 && !_ctrl.isAnimating) return widget.child;
    return RepaintBoundary(
      child: FadeTransition(
        opacity: _opacity,
        child: SlideTransition(position: _slide, child: widget.child),
      ),
    );
  }
}

/// Hairline-separated step row for two-stage bounded subagent transcript inspection.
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
    final sShape = _subagentStepStatusShape(
      row.status,
      errorFlag: row.errorFlag,
    );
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
                              child: _subagentLivePulse(
                                sColor,
                                reduceMotionOverride:
                                    reduceMotionOverride || t.reducedEffects,
                              ),
                            )
                          : BistreStatusMark(
                              key: ValueKey<BistreStatusShape>(sShape),
                              shape: sShape,
                              color: sColor,
                              size: 9,
                            ),
                    ),
                    Expanded(
                      flex: 2,
                      child: bistreColumn(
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
                      ),
                    ),
                    Flexible(
                      child: InkText.caption(
                        sLabel,
                        color: sColor,
                        fontWeight: FontWeight.w500,
                        singleLine: true,
                      ),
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
          DecoratedBox(
            decoration: BoxDecoration(
              color: t.surfaceWash(
                t.codeCardSurface,
                darkAlpha: 0.45,
                lightAlpha: 0.6,
                highContrastSurface: t.bgSurface,
              ),
              border: Border(
                top: BorderSide(
                  color: t.reducedEffects ? t.borderControl : t.borderHairline,
                ),
                bottom: BorderSide(
                  color: t.reducedEffects ? t.borderControl : t.borderHairline,
                ),
              ),
            ),
            child: BistreSpacing.xy(8, 7).pad(contentWidget),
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
                borderless: !pri,
                onPressed: sendingControl ? null : fn,
              ),
          ],
          spacing: 8,
          runSpacing: 6,
          alignment: WrapAlignment.end,
          center: true,
        ),
      ], spacing: 10),
    );
  }
}
