import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_two_press_confirm.dart';
import '../../design/motion/bistre_motion_widgets.dart';
import '../../design/motion/scroll_edge_fade.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/bistre_live_status.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../chat/timeline/tool_timeline_view.dart';
import 'subagent_live_drawer_parts.dart';
import 'subagent_models.dart';

/// 3-Way Diff & Conflict Preview Sheet for `ConflictPreserved` subagent worktrees (`4A-3`).
///
/// Enforces WCAG 2.2 AA (`BistreOverlayFocusTrap` + `AnchoredPopoverRegistry` Esc dismissal,
/// TalkBack-dismissible barrier, `ScrollEdgeFade`, UAX #9 LTR isolation on paths & diffs).
class SubagentConflictSheet extends StatefulWidget {
  const SubagentConflictSheet({
    super.key,
    required this.details,
    required this.onApply,
    required this.onInspect,
    required this.onContinueToResolve,
    required this.onDiscardAndGc,
    required this.onClose,
    this.onReload,
    this.reduceMotionOverride = false,
  });

  final SubagentConflictDetails details;
  final Future<EngineWorktreeConflictResult> Function() onApply;
  final Future<void> Function() onContinueToResolve, onDiscardAndGc;
  final Future<void> Function()? onReload;
  final VoidCallback onInspect, onClose;
  final bool reduceMotionOverride;

  @override
  State<SubagentConflictSheet> createState() => _SubagentConflictSheetState();
}

class _SubagentConflictSheetState extends State<SubagentConflictSheet> {
  bool _busy = false;
  String? _errorKeyOrMessage, _overrideDiff;
  Future<void> Function()? _retryAction;

  void _syncPreviewError() {
    _errorKeyOrMessage = widget.details.previewErrorKey;
    _retryAction = widget.details.previewErrorKey != null
        ? widget.onReload
        : null;
    _overrideDiff = null;
  }

  @override
  void initState() {
    super.initState();
    _syncPreviewError();
  }

  @override
  void didUpdateWidget(SubagentConflictSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.details != widget.details) _syncPreviewError();
  }

  Future<void> _runAction(
    Future<void> Function() action, {
    bool closeOnSuccess = false,
  }) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _errorKeyOrMessage = _retryAction = null;
    });
    try {
      await action();
      if (closeOnSuccess && mounted) widget.onClose();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorKeyOrMessage = subagentDiagKey(e).key;
        _retryAction = action;
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _applyOnce() async {
    final res = await widget.onApply();
    if (!mounted) return;
    if (res.applied) return widget.onClose();
    setState(() {
      _errorKeyOrMessage = subagentConflictApplyFailureKey(res.message).key;
      _retryAction = _applyOnce;
      if (res.unifiedDiff case final d? when d.isNotEmpty) _overrideDiff = d;
    });
  }

  void _act(Future<void> Function() fn, [bool close = false]) =>
      unawaited(_runAction(fn, closeOnSuccess: close));

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context), l = BistreLocalizations.of(context);
    final diff = (_overrideDiff ?? widget.details.unifiedDiff).trim();
    final files = widget.details.filesChanged.isNotEmpty
        ? widget.details.filesChanged
        : parseChangedFilesFromDiff(diff);
    final err = localizeSubagentErrorKey(l, _errorKeyOrMessage);
    return BistreModalDialog(
      title: l.t(
        widget.details.isReviewPending
            ? L10nKey.subagentReviewTitle
            : L10nKey.subagentConflictTitle,
      ),
      closeLabel: l.t(L10nKey.shellClose),
      debugLabel: 'subagent_conflict_sheet',
      registerInPopoverRegistry: true,
      reduceMotionOverride: widget.reduceMotionOverride,
      onClose: widget.onClose,
      maxWidth: 720,
      maxHeight: 620,
      child: bistreColumn([
        BistreLiveStatus.beside(announcement: err, child: const FolioDivider()),
        ScrollEdgeFade.singleChild(
          fadeColor: t.bgElevated,
          padding: const EdgeInsetsDirectional.only(top: 4, bottom: 12),
          child: bistreColumn([
            _metaBlock(t, l, files),
            if (diff.isNotEmpty)
              ToolDiffViewer(
                diffText: diff,
                callId: 'wt_${widget.details.subRunId}',
                maxHeight: 340,
                horizontalScroll: true,
              )
            else if (widget.details.previewErrorKey == null)
              InkText.compact(
                l.t(L10nKey.subagentConflictNoDiff),
                color: t.inkMuted,
              ),
          ], spacing: 12),
        ).flexible,
        if (err.isNotEmpty)
          SubagentInlineErrorBanner(
            message: err,
            busy: _busy,
            announce: false,
            onRetry: _retryAction == null ? null : () => _act(_retryAction!),
          ),
        if (_busy)
          FolioProgressBar(
            progress: null,
            reduceMotionOverride: widget.reduceMotionOverride,
            semanticsLabel: l.t(L10nKey.asyncPanelLoading),
          ),
        const FolioDivider(),
        _actionsBar(l),
      ], spacing: 10),
    );
  }

  Widget _actionsBar(BistreLocalizationController l) {
    Widget btn(L10nKey k, VoidCallback fn, {bool pri = false}) =>
        EngravedButton(
          label: l.t(k),
          compact: true,
          primary: pri,
          onPressed: _busy ? null : fn,
        );
    return bistreWrap(
      [
        BistreTwoPressConfirmButton.labeled(
          key: const Key('subagent_conflict_discard'),
          label: l.t(L10nKey.subagentConflictDiscard),
          confirmLabel: l.t(L10nKey.subagentConflictDiscardConfirm),
          icon: BistreUiIcon.trash,
          enabled: !_busy,
          onConfirmed: () => _act(widget.onDiscardAndGc, true),
        ),
        bistreWrap(
          [
            btn(L10nKey.subagentActionInspect, widget.onInspect),
            btn(
              L10nKey.subagentConflictContinueResolve,
              () => _act(widget.onContinueToResolve, true),
            ),
            btn(
              L10nKey.subagentConflictApply,
              () => _act(_applyOnce),
              pri: true,
            ),
          ],
          spacing: 8,
          alignment: WrapAlignment.end,
        ),
      ],
      spacing: 12,
      runSpacing: 8,
      alignment: WrapAlignment.spaceBetween,
      center: true,
    );
  }

  Widget _metaBlock(
    BistreThemeData t,
    BistreLocalizationController l,
    List<String> files,
  ) {
    final wt = widget.details.worktreePath?.trim() ?? '';
    final status = localizeSubagentCheckStatus(l, widget.details.testStatus);
    final rawStatus = widget.details.testStatus.trim().toLowerCase();
    final badgeStatus = switch (rawStatus) {
      'passed' || 'ok' || 'completed' => WaxSealStatus.ok,
      'failed' ||
      'error' ||
      'timed_out' ||
      'indeterminate_halt' ||
      'daemon_restart' => WaxSealStatus.error,
      final s when s.startsWith('failed') || s.startsWith('diag.') =>
        WaxSealStatus.error,
      _ =>
        widget.details.isReviewPending
            ? WaxSealStatus.neutral
            : WaxSealStatus.warn,
    };
    return FolioSurface(
      key: const Key('subagent_conflict_summary_card'),
      tone: FolioTone.elevated,
      child: bistreColumn(
        [
          bistreWrap(
            [
              WaxSealBadge(
                label: l.t(L10nKey.subagentConflictTestStatus, {
                  'status': status,
                }),
                status: badgeStatus,
              ),
              InkText.caption(
                l.t(L10nKey.subagentConflictFilesChanged, {
                  'count': files.length,
                }),
                color: t.inkSecondary,
                tabularFigures: true,
              ),
            ],
            spacing: 8,
            runSpacing: 6,
            center: true,
          ),
          if (wt.isNotEmpty)
            InkText.caption(
              '${l.t(L10nKey.subagentConflictWorktreePath)}: ${bidiIsolateLtr(wt)}',
              color: t.inkMuted,
            ),
          if (files.isNotEmpty)
            bistreWrap(
              [
                for (final f in files)
                  subagentSurfaceBox(
                    t,
                    color: t.bgSurface,
                    borderColor: t.reducedEffects
                        ? t.borderControl
                        : t.borderHairline,
                    radius: BistreRadius.chip,
                    padding: BistreSpacing.xy(8, 3),
                    child: InkText.caption(
                      bidiIsolateLtr(f),
                      color: t.inkPrimary,
                    ),
                  ),
              ],
              spacing: 6,
              runSpacing: 4,
            ),
        ],
        spacing: 8,
        start: true,
      ),
    );
  }
}
