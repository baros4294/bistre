import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_two_press_confirm.dart';
import '../../design/controls/focusable_horizontal_scroller.dart';
import '../../design/motion/bistre_motion_widgets.dart';
import '../../design/motion/scroll_edge_fade.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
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
  String? _errorKeyOrMessage;
  Future<void> Function()? _retryAction;
  String? _overrideDiff;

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
    if (res.applied) {
      widget.onClose();
      return;
    }
    final msg = res.message.trim();
    setState(() {
      _errorKeyOrMessage = msg.isNotEmpty
          ? msg
          : L10nKey.asyncPanelLoadFailed.key;
      _retryAction = _applyOnce;
      if (res.unifiedDiff != null && res.unifiedDiff!.isNotEmpty) {
        _overrideDiff = res.unifiedDiff;
      }
    });
  }

  Future<void> _handleApply() => _runAction(_applyOnce);

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final diff = (_overrideDiff ?? widget.details.unifiedDiff).trim();
    final files = widget.details.filesChanged.isNotEmpty
        ? widget.details.filesChanged
        : parseChangedFilesFromDiff(diff);

    return BistreModalDialog(
      title: l10n.t(L10nKey.subagentConflictTitle),
      closeLabel: l10n.t(L10nKey.shellClose),
      onClose: widget.onClose,
      maxWidth: 720,
      maxHeight: 620,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10,
        children: [
          const FolioDivider(),
          Flexible(child: _buildSheetBody(theme, l10n, files, diff)),
          if (_errorKeyOrMessage case final err? when err.isNotEmpty)
            SubagentInlineErrorBanner(
              message: l10n.tRawKey(err),
              busy: _busy,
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

  Widget _buildSheetBody(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    List<String> files,
    String diff,
  ) => ScrollEdgeFade(
    fadeColor: theme.bgElevated,
    child: SingleChildScrollView(
      controller: _scroll,
      padding: const EdgeInsetsDirectional.symmetric(vertical: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 12,
        children: [
          _metaBlock(theme, l10n, files),
          _diffBlock(theme, l10n, diff),
        ],
      ),
    ),
  );

  Widget _actionsBar(BistreLocalizationController l10n) => Wrap(
    spacing: 8,
    runSpacing: 8,
    alignment: WrapAlignment.end,
    children: [
      EngravedButton(
        label: l10n.t(L10nKey.subagentActionInspect),
        compact: true,
        onPressed: _busy ? null : widget.onInspect,
      ),
      EngravedButton(
        label: l10n.t(L10nKey.subagentConflictContinueResolve),
        compact: true,
        onPressed: _busy
            ? null
            : () => unawaited(
                _runAction(() async {
                  await widget.onContinueToResolve();
                  if (mounted) widget.onClose();
                }),
              ),
      ),
      BistreTwoPressConfirmButton.labeled(
        label: l10n.t(L10nKey.subagentConflictDiscard),
        confirmLabel: l10n.t(L10nKey.subagentConflictDiscardConfirm),
        enabled: !_busy,
        onConfirmed: () => unawaited(
          _runAction(() async {
            await widget.onDiscardAndGc();
            if (mounted) widget.onClose();
          }),
        ),
      ),
      EngravedButton(
        label: l10n.t(L10nKey.subagentConflictApply),
        compact: true,
        primary: true,
        onPressed: _busy ? null : () => unawaited(_handleApply()),
      ),
    ],
  );

  Widget _metaBlock(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    List<String> files,
  ) {
    final wt = widget.details.worktreePath?.trim() ?? '';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 6,
      children: [
        Wrap(
          spacing: 12,
          runSpacing: 4,
          children: [
            InkText.caption(
              l10n.t(L10nKey.subagentConflictTestStatus, <String, Object?>{
                'status': widget.details.testStatus,
              }),
              color: theme.inkSecondary,
            ),
            InkText.caption(
              l10n.t(L10nKey.subagentConflictFilesChanged, <String, Object?>{
                'count': files.length,
              }),
              color: theme.inkSecondary,
            ),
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
                FolioSurface(
                  borderRadius: BistreRadius.r6,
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

  Widget _diffBlock(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    String diff,
  ) {
    if (diff.isEmpty) {
      return InkText.compact(
        l10n.t(L10nKey.subagentConflictNoDiff),
        color: theme.inkMuted,
      );
    }
    return Directionality(
      textDirection: TextDirection.ltr,
      child: FolioSurface(
        borderRadius: BistreRadius.r8,
        padding: EdgeInsets.zero,
        child: FocusableHorizontalScroller(
          fadeColor: theme.bgSurface,
          padding: const EdgeInsets.all(10),
          borderRadius: BistreRadius.control,
          child: IntrinsicWidth(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final line in diff.split('\n')) _diffLine(theme, line),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _diffLine(BistreThemeData theme, String line) {
    final added = line.startsWith('+') && !line.startsWith('+++');
    final removed = line.startsWith('-') && !line.startsWith('---');
    final bg = added
        ? theme.statusOk.withValues(alpha: 0.08)
        : removed
        ? theme.statusErr.withValues(alpha: 0.08)
        : null;
    final text = InkText(
      bidiIsolateLtr(line),
      role: InkTextRole.codeBlock,
      softWrap: false,
      color: added
          ? theme.statusOk
          : removed
          ? theme.statusErr
          : line.startsWith('@@')
          ? theme.accentBrass
          : theme.inkPrimary,
    );
    return bg == null ? text : ColoredBox(color: bg, child: text);
  }
}
