import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/motion/scroll_edge_fade.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import 'subagent_models.dart';
import 'subagent_overlay_coordinator.dart' show buildSubagentModalShell;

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
  String? _statusMessage, _overrideDiff;

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _runAction(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _statusMessage = null;
    });
    try {
      await action();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _handleApply() => _runAction(() async {
    final res = await widget.onApply();
    if (!mounted) return;
    if (res.applied) return widget.onClose();
    setState(() {
      _statusMessage = res.message;
      if (res.unifiedDiff?.isNotEmpty ?? false) _overrideDiff = res.unifiedDiff;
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

    return buildSubagentModalShell(
      theme: theme,
      closeLabel: l10n.t(L10nKey.shellClose),
      debugLabel: 'subagent_conflict_sheet',
      onClose: widget.onClose,
      child: BistreSpacing.xy(BistreSpacing.s16, BistreSpacing.s16)
          .pad(
            bistrePanel(
              theme.bgElevated,
              radius: BistreRadius.sheet,
              border: theme.borderControl,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  BistreSpacing.steb(16, 12, 10, 10).pad(
                    Row(
                      children: [
                        InkText(
                          l10n.t(L10nKey.subagentConflictTitle),
                          role: InkTextRole.labelStrong,
                        ).exp,
                        bistreCloseButton(
                          l10n.t(L10nKey.shellClose),
                          widget.onClose,
                          size: 14,
                          dimension: 32,
                        ),
                      ],
                    ),
                  ),
                  const FolioDivider(),
                  _buildSheetBody(theme, l10n, files, diff).flexible,
                  const FolioDivider(),
                  _actionsBar(l10n),
                ],
              ),
            ).constrain(maxWidth: 680, maxHeight: 620),
          )
          .centered,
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
      padding: BistreSpacing.xy(16, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 12,
        children: [
          _metaBlock(theme, l10n, files),
          _diffBlock(theme, l10n, diff),
          if (_statusMessage case final msg? when msg.isNotEmpty)
            InkText.caption(msg, color: theme.statusWarn),
        ],
      ),
    ),
  );

  Widget _actionsBar(BistreLocalizationController l10n) {
    EngravedButton btn(
      L10nKey key,
      VoidCallback onTap, {
      bool primary = false,
      bool destructive = false,
    }) => EngravedButton(
      label: l10n.t(key),
      compact: true,
      primary: primary,
      destructive: destructive,
      onPressed: _busy ? null : onTap,
    );
    void runAndClose(Future<void> Function() fn) => unawaited(
      _runAction(() async {
        await fn();
        if (mounted) widget.onClose();
      }),
    );
    return BistreSpacing.xy(12, 12).pad(
      Wrap(
        spacing: 8,
        runSpacing: 8,
        alignment: WrapAlignment.end,
        children: [
          btn(L10nKey.subagentActionInspect, widget.onInspect),
          btn(
            L10nKey.subagentConflictContinueResolve,
            () => runAndClose(widget.onContinueToResolve),
          ),
          btn(
            L10nKey.subagentConflictDiscard,
            () => runAndClose(widget.onDiscardAndGc),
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
                'status': widget.details.testStatus,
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
                bistrePanel(
                  theme.bgSurface,
                  radius: BistreRadius.tiny,
                  border: theme.borderHairline,
                  child: BistreSpacing.xy(6, 2).pad(
                    InkText.caption(bidiIsolateLtr(f), color: theme.inkPrimary),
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
  ) => diff.isEmpty
      ? InkText.compact(
          l10n.t(L10nKey.subagentConflictNoDiff),
          color: theme.inkMuted,
        )
      : Directionality(
          textDirection: TextDirection.ltr,
          child: bistrePanel(
            theme.bgSurface,
            radius: BistreRadius.control,
            border: theme.borderHairline,
            child: BistreSpacing.xy(10, 10).pad(
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final line in diff.split('\n'))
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
          ),
        );
}
