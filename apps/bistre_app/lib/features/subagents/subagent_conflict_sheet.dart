import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/motion/scroll_edge_fade.dart';
import '../../design/overlays/overlay_focus_trap.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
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
  final VoidCallback onInspect;
  final Future<void> Function() onContinueToResolve;
  final Future<void> Function() onDiscardAndGc;
  final VoidCallback onClose;

  @override
  State<SubagentConflictSheet> createState() => _SubagentConflictSheetState();
}

class _SubagentConflictSheetState extends State<SubagentConflictSheet> {
  final ScrollController _scroll = ScrollController();
  bool _busy = false;
  L10nKey? _statusMessageKey;
  String? _overrideDiff;

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _runAction(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => (_busy = true, _statusMessageKey = null));
    try {
      await action();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _runAndClose(Future<void> Function() action) =>
      _runAction(() async {
        await action();
        if (mounted) widget.onClose();
      });

  Future<void> _handleApply() => _runAction(() async {
    final res = await widget.onApply();
    if (!mounted) return;
    if (res.applied) return widget.onClose();
    setState(() {
      _statusMessageKey = subagentConflictApplyFailureKey(res.message);
      if (res.unifiedDiff case final d? when d.isNotEmpty) _overrideDiff = d;
    });
  });

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final diff = (_overrideDiff ?? widget.details.unifiedDiff).trim();
    final files = widget.details.filesChanged.isNotEmpty
        ? widget.details.filesChanged
        : parseChangedFilesFromDiff(diff);

    return modalRouteSemantics(
      child: Stack(
        children: [
          subagentOverlayScrim(
            theme,
            closeLabel: l10n.t(L10nKey.shellClose),
            onClose: widget.onClose,
          ),
          Center(
            child: Padding(
              padding: const EdgeInsetsDirectional.all(BistreSpacing.s16),
              child: BistreOverlayFocusTrap(
                debugLabel: 'subagent_conflict_sheet',
                registerInPopoverRegistry: true,
                onDismiss: widget.onClose,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(
                    maxWidth: 680,
                    maxHeight: 620,
                  ),
                  child: subagentSurfaceBox(
                    theme,
                    color: theme.bgElevated,
                    radius: BistreRadius.sheet,
                    borderColor: theme.borderControl,
                    padding: EdgeInsets.zero,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _header(l10n),
                        const FolioDivider(),
                        Flexible(
                          child: _buildSheetBody(theme, l10n, files, diff),
                        ),
                        const FolioDivider(),
                        _actionsBar(l10n),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSheetBody(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    List<String> files,
    String diff,
  ) => ScrollEdgeFade.singleChild(
    fadeColor: theme.bgElevated,
    controller: _scroll,
    padding: const EdgeInsetsDirectional.all(16),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 12,
      children: [
        _metaBlock(theme, l10n, files),
        _diffBlock(theme, l10n, diff),
        if (_statusMessageKey case final msgKey?)
          InkText.caption(l10n.tRawKey(msgKey.key), color: theme.statusWarn),
      ],
    ),
  );

  Widget _header(BistreLocalizationController l10n) => Padding(
    padding: const EdgeInsetsDirectional.fromSTEB(16, 12, 10, 10),
    child: Row(
      children: [
        Expanded(child: InkText.label(l10n.t(L10nKey.subagentConflictTitle))),
        subagentCloseButton(l10n.t(L10nKey.shellClose), widget.onClose),
      ],
    ),
  );

  Widget _actionsBar(BistreLocalizationController l10n) {
    Widget btn(
      L10nKey k,
      VoidCallback cb, {
      bool primary = false,
      bool destructive = false,
    }) => EngravedButton(
      label: l10n.t(k),
      compact: true,
      primary: primary,
      destructive: destructive,
      onPressed: _busy ? null : cb,
    );
    return Padding(
      padding: const EdgeInsetsDirectional.all(12),
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        alignment: WrapAlignment.end,
        children: [
          btn(L10nKey.subagentActionInspect, widget.onInspect),
          btn(
            L10nKey.subagentConflictContinueResolve,
            () => unawaited(_runAndClose(widget.onContinueToResolve)),
          ),
          btn(
            L10nKey.subagentConflictDiscard,
            () => unawaited(_runAndClose(widget.onDiscardAndGc)),
            destructive: true,
          ),
          btn(
            L10nKey.subagentConflictApply,
            () => unawaited(_handleApply()),
            primary: true,
          ),
        ],
      ),
    );
  }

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
              l10n.t(L10nKey.subagentConflictTestStatus, {
                'status': localizeSubagentCheckStatus(
                  l10n,
                  widget.details.testStatus,
                ),
              }),
              color: theme.inkSecondary,
            ),
            InkText.caption(
              l10n.t(L10nKey.subagentConflictFilesChanged, {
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
    final lines = diff.split('\n');
    return Directionality(
      textDirection: TextDirection.ltr,
      child: subagentSurfaceBox(
        theme,
        padding: const EdgeInsets.all(10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final line in lines)
              InkText(
                bidiIsolateLtr(line),
                role: InkTextRole.codeBlock,
                color: line.startsWith('+') && !line.startsWith('+++')
                    ? theme.statusOk
                    : line.startsWith('-') && !line.startsWith('---')
                    ? theme.statusErr
                    : line.startsWith('@@')
                    ? theme.accentBrass
                    : theme.inkPrimary,
              ),
          ],
        ),
      ),
    );
  }
}
