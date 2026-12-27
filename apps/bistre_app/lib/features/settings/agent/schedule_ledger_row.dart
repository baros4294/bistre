import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/sliding_rubric_rail.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'schedule_words.dart';

/// Editorial scheduled-task ledger row with a `2 px` directional start-edge
/// `accentBrass` rail, LTR-isolated 24-hour / ISO timestamps, hairline
/// disclosure for full prompt + cron expression, and tactile copy/toggle feedback.
class ScheduleLedgerRow extends StatefulWidget {
  const ScheduleLedgerRow({
    super.key,
    required this.controller,
    required this.job,
    required this.rowPadding,
  });

  final FolioController controller;
  final EngineCronJob job;
  final EdgeInsetsGeometry rowPadding;

  @override
  State<ScheduleLedgerRow> createState() => _ScheduleLedgerRowState();
}

class _ScheduleLedgerRowState extends State<ScheduleLedgerRow> {
  static const double _kRailWidth = 2.0;
  static const double _kRailStartInset = 12.0;

  bool _hovered = false;
  bool _hasFocus = false;
  bool _expanded = false;
  bool _savedPulse = false;
  Timer? _pulseTimer;

  @override
  void dispose() {
    _pulseTimer?.cancel();
    super.dispose();
  }

  Color? _statusDotColor(BistreThemeData t, String status) =>
      switch (status.trim().toLowerCase()) {
        'idle' || '' => null,
        'triggered' || 'started' => t.accentBrass,
        'completed' || 'succeeded' || 'success' || 'ok' => t.statusOk,
        _ => t.statusErr,
      };

  void _triggerSavedPulse() {
    _pulseTimer?.cancel();
    setState(() => _savedPulse = true);
    _pulseTimer = Timer(BistreMotion.copiedFeedback, () {
      if (mounted) setState(() => _savedPulse = false);
    });
  }

  Future<void> _toggleEnabled(bool enabled) async {
    _triggerSavedPulse();
    await widget.controller.memoryCronController.toggleCronJobEnabled(
      widget.job,
      enabled,
    );
  }

  Widget _buildMetaLine(
    BistreThemeData t,
    BistreLocalizationController l, {
    required String cadence,
    required String? nextRun,
    required String? status,
    required Color? dotColor,
    required bool inlineSeparators,
  }) {
    Widget sep() => ExcludeSemantics(
      child: InkText.caption('\u00B7', color: t.inkMuted, singleLine: true),
    );
    return bistreWrap(
      [
        bistreRow([
          if (dotColor != null)
            SizedBox.square(
              dimension: 6,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: widget.job.enabled ? dotColor : t.inkMuted,
                  shape: BoxShape.circle,
                ),
              ),
            ),
          Flexible(
            child: InkText.caption(
              cadence,
              color: t.inkMuted,
              tabularFigures: true,
              singleLine: true,
            ),
          ),
        ], spacing: 6),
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
          InkText.caption(status, color: t.inkMuted, singleLine: true),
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
    final use24Hour = MediaQuery.maybeAlwaysUse24HourFormatOf(context) ?? true;
    final cadence = scheduleInWords(
      l,
      job.scheduleExpr,
      timezone: formatLocalTimezoneLabel(now),
      utcOffset: now.timeZoneOffset,
      use24Hour: use24Hour,
    );
    final nextRun = job.enabled
        ? formatScheduleNextRun(l, job.nextRunMs, use24Hour: use24Hour)
        : null;
    final status = scheduleStatusInWords(l, job.lastStatus);
    final dotColor = _statusDotColor(t, job.lastStatus);
    final promptPreview = job.prompt.trim();
    final showPrompt =
        promptPreview.isNotEmpty && promptPreview != job.name.trim();
    final active = _hovered || _hasFocus;
    final Color? railColor = active || job.enabled
        ? (t.reducedEffects
              ? t.borderControl
              : (job.enabled || _hasFocus
                    ? t.accentBrass
                    : t.accentBrass.withValues(alpha: 0.72)))
        : null;

    final inlineSeparators =
        MediaQuery.textScalerOf(context).scale(1.0) < 1.5 &&
        MediaQuery.sizeOf(context).width >= 560;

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
                    bistreRow(
                      [
                        bistreColumn(
                          [
                            InkText.label(
                              job.name,
                              color: job.enabled
                                  ? t.inkPrimary
                                  : t.inkSecondary,
                              singleLine: true,
                            ),
                            _buildMetaLine(
                              t,
                              l,
                              cadence: cadence,
                              nextRun: nextRun,
                              status: status,
                              dotColor: dotColor,
                              inlineSeparators: inlineSeparators,
                            ),
                            if (showPrompt && !_expanded)
                              InkText.caption(
                                promptPreview,
                                color: t.inkMuted,
                                singleLine: true,
                              ),
                          ],
                          spacing: 3,
                          start: true,
                        ).exp,
                        AdaptiveTapTarget(
                          child: BistreInteractive(
                            key: ValueKey<String>('schedule_expand_${job.id}'),
                            expanded: _expanded,
                            semanticsLabel: job.name,
                            onTap: () => setState(() => _expanded = !_expanded),
                            builder: (_, hov, _) => SizedBox.square(
                              dimension: 28,
                              child: VSyncDisclosureChevron(
                                open: _expanded,
                                vertical: true,
                                size: 13,
                                color: hov ? t.inkPrimary : t.inkMuted,
                                reduceMotionOverride:
                                    widget.controller.reduceMotionOverride,
                              ).centered,
                            ),
                          ),
                        ),
                        BistreSwitch(
                          value: job.enabled,
                          semanticsLabel: job.name,
                          reduceMotionOverride:
                              widget.controller.reduceMotionOverride,
                          onChanged: (v) => unawaited(_toggleEnabled(v)),
                        ),
                        BistreTwoPressConfirmButton.icon(
                          key: ValueKey('cron_delete_${job.id}'),
                          semanticsLabel: l.t(L10nKey.automationsDelete, {
                            'name': job.name,
                          }),
                          confirmLabel: l.t(L10nKey.automationsDeleteConfirm),
                          onConfirmed: () => unawaited(
                            widget.controller.memoryCronController
                                .deleteCronJob(job.id),
                          ),
                        ),
                      ],
                      spacing: BistreSpacing.s8,
                      max: true,
                    ),
                    _buildDisclosureBody(t, l, promptPreview),
                  ]),
                ),
              ),
            ),
            if (railColor != null)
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
