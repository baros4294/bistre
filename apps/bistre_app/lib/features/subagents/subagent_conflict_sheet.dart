import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_status_mark.dart';
import '../../design/controls/bistre_two_press_confirm.dart';
import '../../design/motion/bistre_motion_widgets.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../chat/overlays/diff_review_workbench.dart';
import 'subagent_live_drawer_parts.dart';
import 'subagent_models.dart';

/// 3-Way Diff & Conflict Preview Workbench for `ConflictPreserved` subagent worktrees (`4A-3`).
///
/// Hosts inside [DiffReviewWorkbench] with a searchable vertical file rail,
/// full-bleed unified/split diff stage, and streamlined action hierarchy.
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
  L10nKey? _errorKey;
  String? _overrideDiff, _selectedFilePath;
  Future<void> Function()? _retryAction;

  void _syncPreviewError() {
    _errorKey = widget.details.previewErrorKey;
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
    if (oldWidget.details != widget.details) {
      _syncPreviewError();
      _selectedFilePath = null;
    }
  }

  Future<void> _runAction(
    Future<void> Function() action, {
    bool closeOnSuccess = false,
  }) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _errorKey = _retryAction = null;
    });
    try {
      await action();
      if (closeOnSuccess && mounted) widget.onClose();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorKey = subagentDiagKey(e);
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
      _errorKey = subagentConflictApplyFailureKey(res.message);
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
    final sections = parseUnifiedDiffSections(diff);
    final files = widget.details.filesChanged.isNotEmpty
        ? widget.details.filesChanged
        : parseChangedFilesFromDiff(diff);
    final items = <DiffReviewFileItem>[
      for (final path in files)
        DiffReviewFileItem(
          path: path,
          diffText: sections[path] ?? (files.length == 1 ? diff : ''),
          callId: 'wt_${widget.details.subRunId}:$path',
        ),
    ];
    final err = _errorKey == null ? '' : l.t(_errorKey!);
    final selectedPath =
        (_selectedFilePath != null && files.contains(_selectedFilePath))
        ? _selectedFilePath
        : files.firstOrNull;

    return DiffReviewWorkbench(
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
      liveAnnouncement: err,
      headerMetaItems: _buildHeaderMetaItems(t, l, files.length),
      headerUtilities: _buildHeaderUtilities(l),
      files: items,
      selectedFilePath: selectedPath,
      onSelectFile: (p) => setState(() => _selectedFilePath = p),
      fileRailKey: const ValueKey<String>('subagent_conflict_file_rail'),
      searchFieldKey: const ValueKey<String>('subagent_conflict_file_search'),
      diffPaneKey: const ValueKey<String>('subagent_conflict_diff_pane'),
      stageOverlay:
          items.isEmpty &&
              diff.isEmpty &&
              widget.details.previewErrorKey == null
          ? Center(
              child: InkText.compact(
                l.t(L10nKey.subagentConflictNoDiff),
                color: t.inkMuted,
              ),
            )
          : null,
      stageFooterBanner: err.isEmpty
          ? null
          : SubagentInlineErrorBanner(
              message: err,
              busy: _busy,
              announce: false,
              onRetry: _retryAction == null ? null : () => _act(_retryAction!),
            ),
      submittingBar: _busy
          ? FolioProgressBar(
              progress: null,
              reduceMotionOverride: widget.reduceMotionOverride,
              semanticsLabel: l.t(L10nKey.asyncPanelLoading),
            )
          : null,
      footer: _actionsBar(l),
    );
  }

  List<Widget> _buildHeaderMetaItems(
    BistreThemeData t,
    BistreLocalizationController l,
    int fileCount,
  ) {
    final status = localizeSubagentCheckStatus(l, widget.details.testStatus);
    final rawStatus = widget.details.testStatus.trim().toLowerCase();
    final (statusShape, statusColor) = switch (rawStatus) {
      'passed' ||
      'ok' ||
      'completed' => (BistreStatusShape.filledCheck, t.statusOk),
      'failed' ||
      'error' ||
      'timed_out' ||
      'indeterminate_halt' ||
      'daemon_restart' => (BistreStatusShape.triangle, t.statusErr),
      final s when s.startsWith('failed') || s.startsWith('diag.') => (
        BistreStatusShape.triangle,
        t.statusErr,
      ),
      _ =>
        widget.details.isReviewPending
            ? (BistreStatusShape.ring, t.inkSecondary)
            : (BistreStatusShape.dot, t.statusWarn),
    };
    return <Widget>[
      KeyedSubtree(
        key: const Key('subagent_conflict_status_label'),
        child: bistreRow([
          BistreStatusMark(shape: statusShape, color: statusColor, size: 9),
          InkText.caption(
            l.t(L10nKey.subagentConflictTestStatus, {'status': status}),
            color: statusColor,
            fontWeight: FontWeight.w500,
            singleLine: true,
          ),
        ], spacing: 6),
      ),
      InkText.caption(
        l.t(L10nKey.subagentConflictFilesChanged, {'count': fileCount}),
        color: t.inkSecondary,
        tabularFigures: true,
      ),
    ];
  }

  List<Widget> _buildHeaderUtilities(BistreLocalizationController l) {
    final wt = widget.details.worktreePath?.trim() ?? '';
    return <Widget>[
      EngravedButton(
        key: const Key('subagent_conflict_inspect'),
        label: l.t(L10nKey.subagentActionInspect),
        compact: true,
        quiet: true,
        onPressed: _busy ? null : widget.onInspect,
      ),
      if (wt.isNotEmpty)
        BistreIconButton(
          key: const Key('subagent_conflict_copy_diag'),
          icon: BistreUiIcon.copy,
          size: 13,
          dimension: 26,
          semanticsLabel: l.t(L10nKey.subagentConflictWorktreePath),
          onPressed: () => unawaited(
            Clipboard.setData(
              ClipboardData(
                text: 'sub_run=${widget.details.subRunId}\nworktree=$wt',
              ),
            ),
          ),
        ),
    ];
  }

  Widget _actionsBar(BistreLocalizationController l) {
    Widget btn(L10nKey k, VoidCallback fn, {bool pri = false}) =>
        EngravedButton(
          label: l.t(k),
          compact: true,
          primary: pri,
          onPressed: _busy ? null : fn,
        );
    return DiffReviewWorkbenchFooter(
      leading: BistreTwoPressConfirmButton.labeled(
        key: const Key('subagent_conflict_discard'),
        label: l.t(L10nKey.subagentConflictDiscard),
        confirmLabel: l.t(L10nKey.subagentConflictDiscardConfirm),
        icon: BistreUiIcon.trash,
        dangerHint: true,
        enabled: !_busy,
        onConfirmed: () => _act(widget.onDiscardAndGc, true),
      ),
      trailing: bistreWrap(
        [
          btn(
            L10nKey.subagentConflictContinueResolve,
            () => _act(widget.onContinueToResolve, true),
          ),
          btn(L10nKey.subagentConflictApply, () => _act(_applyOnce), pri: true),
        ],
        spacing: 8,
        runSpacing: 8,
        alignment: WrapAlignment.end,
        center: true,
      ),
    );
  }
}
