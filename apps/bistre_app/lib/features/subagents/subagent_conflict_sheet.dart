import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_two_press_confirm.dart';
import '../../design/motion/bistre_motion_widgets.dart';
import '../../design/motion/scroll_edge_fade.dart';
import '../../design/primitives/bistre_live_status.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../chat/timeline/tool_timeline_view.dart';
import '../shell/controller/folio_controller_base.dart';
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
  });

  final SubagentConflictDetails details;
  final Future<EngineWorktreeConflictResult> Function() onApply;
  final Future<void> Function() onContinueToResolve, onDiscardAndGc;
  final VoidCallback onInspect, onClose;

  @override
  State<SubagentConflictSheet> createState() => _SubagentConflictSheetState();
}

class _SubagentConflictSheetState extends State<SubagentConflictSheet> {
  final ScrollController _scroll = ScrollController();
  bool _busy = false;
  String? _errorKeyOrMessage, _overrideDiff;
  Future<void> Function()? _retryAction;

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _runAction(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _errorKeyOrMessage = null;
      _retryAction = null;
    });
    try {
      await action();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorKeyOrMessage = FolioControllerBase.extractDiagKey(e);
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
    final msg = res.message.trim();
    setState(() {
      _errorKeyOrMessage = msg.isNotEmpty
          ? msg
          : L10nKey.asyncPanelLoadFailed.key;
      _retryAction = _applyOnce;
      if (res.unifiedDiff case final d? when d.isNotEmpty) _overrideDiff = d;
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final diff = (_overrideDiff ?? widget.details.unifiedDiff).trim();
    final files = widget.details.filesChanged.isNotEmpty
        ? widget.details.filesChanged
        : parseChangedFilesFromDiff(diff);

    final errorAnnouncement = localizeSubagentErrorKey(
      l10n,
      _errorKeyOrMessage,
    );

    return BistreModalDialog(
      title: l10n.t(
        widget.details.isReviewPending
            ? L10nKey.subagentReviewTitle
            : L10nKey.subagentConflictTitle,
      ),
      closeLabel: l10n.t(L10nKey.shellClose),
      debugLabel: 'subagent_conflict_sheet',
      registerInPopoverRegistry: true,
      onClose: widget.onClose,
      maxWidth: 720,
      maxHeight: 620,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10,
        children: [
          BistreLiveStatus.beside(
            announcement: errorAnnouncement,
            child: const FolioDivider(),
          ),
          Flexible(
            child: ScrollEdgeFade.singleChild(
              fadeColor: theme.bgElevated,
              child: SingleChildScrollView(
                controller: _scroll,
                padding: const EdgeInsetsDirectional.symmetric(vertical: 4),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 12,
                  children: [
                    _metaBlock(theme, l10n, files),
                    if (diff.isEmpty)
                      InkText.compact(
                        l10n.t(L10nKey.subagentConflictNoDiff),
                        color: theme.inkMuted,
                      )
                    else
                      ToolDiffViewer(
                        diffText: diff,
                        callId: 'wt_${widget.details.subRunId}',
                        maxHeight: 340,
                        horizontalScroll: true,
                      ),
                  ],
                ),
              ),
            ),
          ),
          if (errorAnnouncement.isNotEmpty)
            SubagentInlineErrorBanner(
              message: errorAnnouncement,
              busy: _busy,
              announce: false,
              onRetry: _retryAction == null
                  ? null
                  : () => unawaited(_runAction(_retryAction!)),
            ),
          if (_busy)
            FolioProgressBar(
              progress: null,
              semanticsLabel: l10n.t(L10nKey.asyncPanelLoading),
            ),
          const FolioDivider(),
          _actionsBar(l10n),
        ],
      ),
    );
  }

  void _closeAfter(Future<void> Function() action) => unawaited(
    _runAction(() async {
      await action();
      if (mounted) widget.onClose();
    }),
  );

  Widget _actionsBar(BistreLocalizationController l10n) => Wrap(
    spacing: 8,
    runSpacing: 8,
    alignment: WrapAlignment.end,
    children: [
      for (final (k, fn) in [
        (L10nKey.subagentActionInspect, widget.onInspect),
        (
          L10nKey.subagentConflictContinueResolve,
          () => _closeAfter(widget.onContinueToResolve),
        ),
      ])
        EngravedButton(
          label: l10n.t(k),
          compact: true,
          onPressed: _busy ? null : fn,
        ),
      BistreTwoPressConfirmButton.labeled(
        label: l10n.t(L10nKey.subagentConflictDiscard),
        confirmLabel: l10n.t(L10nKey.subagentConflictDiscardConfirm),
        enabled: !_busy,
        onConfirmed: () => _closeAfter(widget.onDiscardAndGc),
      ),
      EngravedButton(
        label: l10n.t(L10nKey.subagentConflictApply),
        compact: true,
        primary: true,
        onPressed: _busy ? null : () => unawaited(_runAction(_applyOnce)),
      ),
    ],
  );

  Widget _metaBlock(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    List<String> files,
  ) {
    final wt = widget.details.worktreePath?.trim() ?? '';
    InkText meta(L10nKey k, String p, Object v) =>
        InkText.caption(l10n.t(k, {p: v}), color: theme.inkSecondary);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 6,
      children: [
        Wrap(
          spacing: 12,
          runSpacing: 4,
          children: [
            meta(
              L10nKey.subagentConflictTestStatus,
              'status',
              widget.details.testStatus,
            ),
            meta(L10nKey.subagentConflictFilesChanged, 'count', files.length),
          ],
        ),
        if (wt.isNotEmpty)
          InkText.caption(
            '${l10n.t(L10nKey.subagentConflictWorktreePath)}: ${bidiIsolateLtr(wt)}',
            color: theme.inkMuted,
          ),
        if (files.isNotEmpty)
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: [
              for (final f in files)
                subagentSurfaceBox(
                  theme,
                  radius: BistreRadius.tiny,
                  padding: BistreSpacing.xy(6, 2),
                  child: InkText.caption(
                    bidiIsolateLtr(f),
                    color: theme.inkPrimary,
                  ),
                ),
            ],
          ),
      ],
    );
  }
}
