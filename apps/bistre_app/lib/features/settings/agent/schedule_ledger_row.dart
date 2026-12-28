import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/sliding_rubric_rail.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart' show iconScaleOf;
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'schedule_words.dart';

/// Scheduled-task ledger row with a `2.5 px` directional start-edge
/// semantic status rail (`statusOk` active, `inkMuted` paused, `statusErr`
/// failed, `borderControl` in High Contrast), LTR-isolated 24-hour / ISO
/// timestamps, hairline disclosure for full prompt + cron expression, and
/// centerline-aligned run-now, edit, switch, and delete controls.
class ScheduleLedgerRow extends StatefulWidget {
  const ScheduleLedgerRow({
    super.key,
    required this.controller,
    required this.job,
    required this.rowPadding,
    this.onEdit,
  });

  final FolioController controller;
  final EngineCronJob job;
  final EdgeInsetsGeometry rowPadding;
  final VoidCallback? onEdit;

  @override
  State<ScheduleLedgerRow> createState() => _ScheduleLedgerRowState();
}

class _ScheduleLedgerRowState extends State<ScheduleLedgerRow> {
  static const double _kRailWidth = 2.5;
  static const double _kRailStartInset = 12.0;

  bool _hovered = false;
  bool _hasFocus = false;
  bool _expanded = false;
  bool _mutating = false;
  bool _savedPulse = false;
  Timer? _pulseTimer;

  @override
  void dispose() {
    _pulseTimer?.cancel();
    super.dispose();
  }

  Color _railColor(BistreThemeData t, ScheduleRunStatus runStatus) {
    if (t.reducedEffects) return t.borderControl;
    if (runStatus.isFailure) return t.statusErr;
    return widget.job.enabled ? t.statusOk : t.inkMuted;
  }

  void _triggerSavedPulse() {
    _pulseTimer?.cancel();
    setState(() => _savedPulse = true);
    _pulseTimer = Timer(BistreMotion.copiedFeedback, () {
      if (mounted) setState(() => _savedPulse = false);
    });
  }

  Future<void> _toggleEnabled(bool enabled) async {
    if (_mutating) return;
    setState(() => _mutating = true);
    var ok = false;
    try {
      ok = await widget.controller.memoryCronController.toggleCronJobEnabled(
        widget.job,
        enabled,
      );
    } finally {
      if (mounted) {
        setState(() => _mutating = false);
        if (ok) _triggerSavedPulse();
      }
    }
  }

  Future<void> _runNow() async {
    if (_mutating) return;
    setState(() => _mutating = true);
    var ok = false;
    try {
      ok = await widget.controller.memoryCronController.runCronJobNow(
        widget.job,
      );
    } finally {
      if (mounted) {
        setState(() => _mutating = false);
        if (ok) _triggerSavedPulse();
      }
    }
  }

  Widget _buildMetaLine(
    BistreThemeData t,
    BistreLocalizationController l, {
    required String cadence,
    required String? nextRun,
    required String? status,
    required bool isFailed,
    required bool inlineSeparators,
  }) {
    Widget sep() => ExcludeSemantics(
      child: InkText.caption('\u00B7', color: t.inkMuted, singleLine: true),
    );
    return bistreWrap(
      [
        InkText.caption(
          cadence,
          color: t.inkMuted,
          tabularFigures: true,
          singleLine: true,
        ),
        if (nextRun != null) ...[
          if (inlineSeparators) sep(),
          Directionality(
            textDirection: TextDirection.ltr,
            child: InkText.caption(
              nextRun,
              key: ValueKey<String>('schedule_next_run_${widget.job.id}'),
              color: t.inkSecondary,
              tabularFigures: true,
              textDirection: TextDirection.ltr,
              singleLine: true,
            ),
          ),
        ],
        if (status != null) ...[
          if (inlineSeparators) sep(),
          InkText.caption(
            status,
            color: isFailed ? t.statusErr : t.inkMuted,
            fontWeight: isFailed ? FontWeight.w600 : null,
            singleLine: true,
          ),
        ],
        if (_savedPulse)
          BistreSavedHairlinePulse(
            key: ValueKey<String>('schedule_saved_pulse_${widget.job.id}'),
            active: _savedPulse,
            reduceMotionOverride: widget.controller.reduceMotionOverride,
          ),
      ],
      spacing: 6,
      runSpacing: 2,
      center: true,
    );
  }

  Widget _buildActionBar(
    BistreThemeData t,
    BistreLocalizationController l,
    EngineCronJob job,
  ) => bistreRow([
    AdaptiveTapTarget(
      compact: true,
      child: BistreIconButton(
        key: ValueKey<String>('schedule_run_now_${job.id}'),
        icon: BistreUiIcon.send,
        size: 12,
        dimension: 28,
        semanticsLabel: l.t(L10nKey.automationsRunNow),
        tooltip: l.t(L10nKey.automationsRunNow),
        onPressed: _mutating ? null : () => unawaited(_runNow()),
      ),
    ),
    if (widget.onEdit != null)
      AdaptiveTapTarget(
        compact: true,
        child: BistreIconButton(
          key: ValueKey<String>('schedule_edit_${job.id}'),
          icon: BistreUiIcon.edit,
          size: 13,
          dimension: 28,
          semanticsLabel: l.t(L10nKey.chatActionEdit),
          tooltip: l.t(L10nKey.chatActionEdit),
          onPressed: widget.onEdit,
        ),
      ),
    BistreSwitch(
      key: ValueKey<String>('schedule_toggle_${job.id}'),
      value: job.enabled,
      enabled: !_mutating,
      semanticsLabel: job.name,
      reduceMotionOverride: widget.controller.reduceMotionOverride,
      onChanged: (v) => unawaited(_toggleEnabled(v)),
    ),
    BistreTwoPressConfirmButton.icon(
      key: ValueKey('cron_delete_${job.id}'),
      semanticsLabel: l.t(L10nKey.automationsDelete, {'name': job.name}),
      confirmLabel: l.t(L10nKey.automationsDeleteConfirm),
      onConfirmed: () => unawaited(
        widget.controller.memoryCronController.deleteCronJob(job.id),
      ),
    ),
    AdaptiveTapTarget(
      compact: true,
      child: BistreInteractive(
        key: ValueKey<String>('schedule_expand_${job.id}'),
        expanded: _expanded,
        semanticsLabel: job.name,
        onTap: () => setState(() => _expanded = !_expanded),
        builder: (context, hov, _) => SizedBox.square(
          dimension: 28 * iconScaleOf(context),
          child: VSyncDisclosureChevron(
            open: _expanded,
            vertical: true,
            size: 13,
            color: hov ? t.inkPrimary : t.inkMuted,
            reduceMotionOverride: widget.controller.reduceMotionOverride,
          ).centered,
        ),
      ),
    ),
  ], spacing: 4);

  Widget _buildDisclosureBody(
    BistreThemeData t,
    BistreLocalizationController l,
    String promptPreview,
  ) => DisclosureReveal(
    open: _expanded,
    reduceMotionOverride: widget.controller.reduceMotionOverride,
    child: BistreSpacing.only(t: BistreSpacing.s8).pad(
      bistreColumn([
        const FolioDivider(),
        bistreRow(
          [
            Directionality(
              textDirection: TextDirection.ltr,
              child: InkText.caption(
                widget.job.scheduleExpr,
                key: ValueKey<String>('schedule_expr_${widget.job.id}'),
                color: t.accentBrass,
                tabularFigures: true,
                textDirection: TextDirection.ltr,
                singleLine: true,
              ),
            ).exp,
            if (promptPreview.isNotEmpty)
              BistreCopyIconButton(
                key: ValueKey<String>('schedule_copy_${widget.job.id}'),
                onCopy: () =>
                    unawaited(widget.controller.copyText(promptPreview)),
                size: 13,
                dimension: 28,
                color: t.inkMuted,
                semanticsLabel: l.t(L10nKey.chatActionCopy),
                copiedSemanticsLabel: l.t(L10nKey.chatActionCopied),
              ),
          ],
          spacing: BistreSpacing.s8,
          max: true,
        ),
        if (promptPreview.isNotEmpty)
          InkText.compact(promptPreview, color: t.inkSecondary),
      ], spacing: 6),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context), l = BistreLocalizations.of(context);
    final job = widget.job, now = DateTime.now();
    final cadence = scheduleInWords(
      l,
      job.scheduleExpr,
      timezone: formatLocalTimezoneLabel(now),
      utcOffset: now.timeZoneOffset,
    );
    final nextRun = job.enabled
        ? formatScheduleNextRun(l, job.nextRunMs)
        : null;
    final runStatus = ScheduleRunStatus.fromWire(job.lastStatus);
    final status = scheduleRunStatusLabel(l, runStatus);
    final isFailed = runStatus.isFailure;
    final promptPreview = job.prompt.trim();
    final showPrompt =
        promptPreview.isNotEmpty && promptPreview != job.name.trim();
    final active = _hovered || _hasFocus;
    final railColor = _railColor(t, runStatus);
    final viewportW = MediaQuery.sizeOf(context).width;
    final textScale = MediaQuery.textScalerOf(context).scale(1.0);
    final inlineSeparators = textScale < 1.5 && viewportW >= 560;

    final infoColumn = bistreColumn(
      [
        InkText.label(
          job.name,
          color: job.enabled ? t.inkPrimary : t.inkSecondary,
          singleLine: true,
        ),
        _buildMetaLine(
          t,
          l,
          cadence: cadence,
          nextRun: nextRun,
          status: status,
          isFailed: isFailed,
          inlineSeparators: inlineSeparators,
        ),
        if (showPrompt && !_expanded)
          InkText.caption(promptPreview, color: t.inkMuted, singleLine: true),
      ],
      spacing: 3,
      start: true,
    );

    final actionBar = _buildActionBar(t, l, job);

    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Focus(
        skipTraversal: true,
        onFocusChange: (f) => setState(() => _hasFocus = f),
        child: Stack(
          children: [
            EaseDecoration(
              decoration: BoxDecoration(
                color: active ? t.hoverTint : t.hoverTint.withValues(alpha: 0),
                borderRadius: BistreRadius.chip,
              ),
              child: widget.rowPadding.pad(
                BistreSpacing.only(s: _kRailStartInset).pad(
                  bistreColumn([
                    LabelControlLayout(
                      label: infoColumn,
                      control: actionBar,
                      gap: BistreSpacing.s8,
                      minLabelWidth: 160,
                      alignStackedControlEnd: true,
                    ),
                    _buildDisclosureBody(t, l, promptPreview),
                  ]),
                ),
              ),
            ),
            PositionedDirectional(
              key: ValueKey<String>('schedule_rail_${job.id}'),
              start: 0,
              top: 6,
              bottom: 6,
              width: _kRailWidth,
              child: ColoredBox(color: railColor),
            ),
          ],
        ),
      ),
    );
  }
}
