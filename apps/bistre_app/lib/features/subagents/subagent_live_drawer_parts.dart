import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_status_mark.dart';
import '../../design/controls/press_feedback.dart';
import '../../design/layout/label_control_layout.dart';
import '../../design/motion/bistre_motion_widgets.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/bistre_live_status.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../chat/timeline/tool_approval_controls.dart';
import '../chat/timeline/tool_timeline_view.dart';
import '../shell/controller/folio_controller.dart';
import '../studio/studio_telemetry_widgets.dart' show runStatusPresentation;
import 'subagent_models.dart';
import 'subagent_transcript_step.dart';

export 'subagent_transcript_step.dart';

/// Localizes an optional diagnostic key or raw error message, returning `''` when absent.
String localizeSubagentErrorKey(BistreLocalizationController l, String? key) =>
    key != null && key.isNotEmpty ? l.tRawKey(key) : '';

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
  final controlAction = EngravedButton(
    label: l10n.t(
      run.isActive
          ? L10nKey.subagentActionStop
          : L10nKey.subagentActionContinue,
    ),
    compact: true,
    borderless: true,
    destructive: run.isActive,
    onPressed: sendingControl
        ? null
        : () => unawaited(onControl(run.isActive ? 'stop' : 'continue')),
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
                buildSubagentLivePulse(
                  statusColor,
                  reduceMotionOverride: reduceMotion,
                )
              else
                BistreStatusMark(
                  shape: runStatusPresentation(theme, run.status).$2,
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

/// Shared approval band with directional rubric rail and sibling [BistreLiveStatus.announcer].
Widget buildSubagentApprovalCard(
  BuildContext context,
  FolioController ctrl,
  String profile,
  ToolActivityEntry ap, {
  VoidCallback? onInspect,
}) {
  final theme = BistreTheme.of(context), l10n = BistreLocalizations.of(context);
  final inspectLbl = l10n.t(L10nKey.subagentActionInspect);
  final banner = l10n.t(L10nKey.subagentApprovalBanner, {
    'name': profile,
    'tool': bidiIsolateLtr(ap.toolName),
  });
  final rawAccent = resolveToolApprovalRiskAccent(
    theme,
    ap,
    standardColor: theme.statusWarn,
  );
  Color readable(Color raw) => BistreAccentOption.readableInk(
    raw,
    <Color>[theme.bgElevated],
    theme.inkPrimary,
    minRatio: theme.reducedEffects ? 7.0 : 4.5,
  );
  final accent = readable(rawAccent), inspectInk = readable(theme.accentWax);
  final hairline = theme.reducedEffects
      ? theme.borderControl
      : theme.borderHairline;
  return BistreSpacing.only(t: 8).pad(
    BistreLiveStatus.beside(
      announcement: banner,
      child: bistrePanel(
        theme.bgElevated,
        radius: BistreRadius.card,
        border: hairline,
        padding: BistreSpacing.steb(14, 10, 14, 10),
        child: bistreColumn([
          bistreRow(
            [
              BistreUiIcon.shield.glyph(14, accent),
              InkText.label(banner, color: theme.inkPrimary).exp,
              if (onInspect != null)
                AdaptiveTapTarget(
                  compact: true,
                  child: PressableArea(
                    label: inspectLbl,
                    onPressed: onInspect,
                    child: bistreRow([
                      InkText.caption(inspectLbl, color: inspectInk),
                      BistreUiIcon.chevronEnd.glyph(11, inspectInk),
                    ], spacing: 4),
                  ),
                ),
            ],
            spacing: 8,
            max: true,
          ),
          ToolApprovalPreview(entry: ap, compact: true, frameless: true),
          ToolApprovalControls(
            entry: ap,
            isActiveApproval: false,
            reduceMotionOverride: ctrl.reduceMotionOverride,
            onToolApproval: (id, d, {feedback, saveAllowlist = false}) =>
                ctrl.toolApprovalController.respondToolApproval(
                  id,
                  d,
                  threadId: ap.threadId,
                  runId: ap.runId,
                  scoped: true,
                  feedback: feedback,
                  saveAllowlist: saveAllowlist,
                ),
          ),
        ], spacing: 10),
      ),
    ),
  );
}

/// Modal right-edge drawer shell for standalone [SubagentLiveDrawer] overlays.
Widget buildSubagentModalBackdrop(
  BistreThemeData theme, {
  required bool reduceMotionOverride,
  required VoidCallback onDismiss,
  required Widget panel,
  bool visible = true,
  VoidCallback? onExitComplete,
}) => FolioModalBackdrop(
  debugLabel: 'subagent_live_drawer',
  registerInPopoverRegistry: true,
  reduceMotionOverride: reduceMotionOverride,
  alignment: AlignmentDirectional.centerEnd,
  duration: BistreMotion.travelling,
  slideBeginOffset: const Offset(1, 0),
  visible: visible,
  onExitComplete: onExitComplete,
  onDismiss: onDismiss,
  child: GestureDetector(
    behavior: HitTestBehavior.opaque,
    excludeFromSemantics: true,
    onTap: () {},
    child: DecoratedBox(
      decoration: BoxDecoration(
        color: theme.bgElevated,
        boxShadow: theme.reducedEffects ? null : theme.floatingShadow,
        border: BorderDirectional(
          start: BorderSide(
            color: theme.reducedEffects
                ? theme.borderControl
                : theme.borderHairline,
          ),
        ),
      ),
      child: panel,
    ).constrain(maxWidth: 460),
  ),
);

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
