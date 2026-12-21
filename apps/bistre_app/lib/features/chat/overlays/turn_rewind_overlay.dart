import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/bistre_modal_dialog.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../feed/plain_preview.dart';
import '../timeline/tool_timeline_view.dart';

/// Tracks Esc presses on an empty composer to cancel streaming or open rewind on double-Esc.
final class EmptyComposerEscapeTracker {
  DateTime? _lastEmptyEscAt;

  void reset() => _lastEmptyEscAt = null;

  bool onKeyDown(LogicalKeyboardKey key, bool empty, FolioController ctrl) {
    if (key != LogicalKeyboardKey.escape || !empty) {
      reset();
      return false;
    }
    if (ctrl.isStreaming) {
      reset();
      unawaited(ctrl.cancelStreaming());
      return true;
    }
    final now = DateTime.now();
    if (_lastEmptyEscAt case final last?
        when now.difference(last) <= const Duration(milliseconds: 500)) {
      reset();
      ctrl.openRewindMenu();
      return true;
    }
    _lastEmptyEscAt = now;
    return false;
  }
}

int _countFilesForTurn(
  String turnNodeId,
  List<EngineNode> allNodes,
  List<EngineCheckpoint> checkpoints,
) {
  if (checkpoints.isEmpty) return 0;
  final children = <String, List<String>>{};
  int? targetMs;
  for (final n in allNodes) {
    if (n.id == turnNodeId) targetMs = n.createdAtMs;
    if (n.parentId case final p?) (children[p] ??= []).add(n.id);
  }
  final desc = <String>{};
  for (final stack = [turnNodeId]; stack.isNotEmpty;) {
    final id = stack.removeLast();
    if (desc.add(id)) stack.addAll(children[id] ?? const []);
  }
  return {
    for (final cp in checkpoints)
      if ((cp.nodeId != null && desc.contains(cp.nodeId)) ||
          (cp.nodeId == null && targetMs != null && cp.createdAtMs >= targetMs))
        cp.filePath,
  }.length;
}

/// Unified turn rewind menu and single-checkpoint diff confirmation sheet.
class TurnRewindOverlay extends StatefulWidget {
  const TurnRewindOverlay({
    super.key,
    required this.controller,
    required this.onClose,
    this.checkpointId,
  });

  final FolioController controller;
  final VoidCallback onClose;
  final String? checkpointId;

  @override
  State<TurnRewindOverlay> createState() => _TurnRewindOverlayState();
}

class _TurnRewindOverlayState extends State<TurnRewindOverlay> {
  String? _selectedTurnId;
  EngineRewindPreview? _preview;
  bool _loading = false, _submitting = false;
  int _requestSeq = 0;
  final _overwriteConflicts = <String>{};

  bool get _isCheckpointMode => widget.checkpointId?.isNotEmpty ?? false;
  List<EngineNode> _userTurns() => [
    for (final n in widget.controller.visibleBranchNodes.reversed)
      if (n.role == 'user') n,
  ];

  @override
  void initState() {
    super.initState();
    if (_isCheckpointMode) {
      unawaited(
        _loadPreview(EngineRewindTarget.checkpoint(widget.checkpointId)),
      );
    } else if (_userTurns() case [final first, ...]) {
      _selectedTurnId = first.id;
      unawaited(_loadPreview(EngineRewindTarget.turn(first.id)));
    }
  }

  Future<void> _loadPreview(EngineRewindTarget target) async {
    final active = widget.controller.activeThread;
    if (active == null) return;
    final seq = ++_requestSeq;
    setState(() {
      _loading = true;
      _overwriteConflicts.clear();
    });
    EngineRewindPreview? next;
    try {
      next = await widget.controller.gateway.previewRewind(
        threadId: active.id,
        workspaceRoot: widget.controller.workspaceRootPath,
        target: target,
      );
    } catch (e) {
      widget.controller.fail(e, threadId: active.id);
    }
    if (!mounted || seq != _requestSeq) return;
    setState(() {
      _preview = next;
      _loading = false;
    });
  }

  Future<void> _confirm(EngineRewindMode mode) async {
    final active = widget.controller.activeThread;
    final target = _isCheckpointMode
        ? EngineRewindTarget.checkpoint(widget.checkpointId)
        : _selectedTurnId != null
        ? EngineRewindTarget.turn(_selectedTurnId)
        : null;
    if (_submitting || active == null || target == null) return;
    final skips = <String>[], overwrites = <String>[];
    for (final f in _preview?.files ?? const <EngineRewindFilePreview>[]) {
      if (f.hasExternalConflict) {
        (_overwriteConflicts.contains(f.filePath) ? overwrites : skips).add(
          f.filePath,
        );
      }
    }
    setState(() => _submitting = true);
    try {
      await widget.controller.applyRewindResult(
        await widget.controller.gateway.executeRewind(
          threadId: active.id,
          workspaceRoot: widget.controller.workspaceRootPath,
          target: target,
          mode: mode,
          overwriteConflictPaths: overwrites,
          skipPaths: skips,
        ),
      );
    } catch (e) {
      widget.controller.fail(e, threadId: active.id);
    }
    if (mounted) setState(() => _submitting = false);
  }

  Widget _padB(double b, Widget child) => Padding(
    padding: EdgeInsetsDirectional.only(bottom: b),
    child: child,
  );
  Widget _body(String s, Color c) =>
      InkText(s, role: InkTextRole.bodyCompact, color: c);

  Widget _buildBlockedBanner(
    BistreThemeData t,
    BistreLocalizationController l,
  ) => _padB(
    BistreSpacing.s12,
    FolioSurface(
      child: Row(
        children: [
          Expanded(
            child: _body(l.t(L10nKey.rewindActiveRunWarning), t.statusErr),
          ),
          const SizedBox(width: BistreSpacing.s8),
          EngravedButton(
            label: l.t(L10nKey.toolStop),
            compact: true,
            onPressed: () => unawaited(widget.controller.cancelStreaming()),
          ),
        ],
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final turns = _isCheckpointMode ? const <EngineNode>[] : _userTurns();
    final blocked = ctrl.isStreaming || (_preview?.activeRunBlocking ?? false);
    final files = _preview?.files ?? const <EngineRewindFilePreview>[];
    const gap12 = SizedBox(height: BistreSpacing.s12);

    return BistreModalDialog(
      key: const ValueKey<String>('turn_rewind_modal'),
      title: l10n.t(
        _isCheckpointMode ? L10nKey.rewindCheckpointTitle : L10nKey.rewindTitle,
      ),
      closeLabel: l10n.t(L10nKey.settingsClose),
      onClose: widget.onClose,
      maxWidth: 720,
      maxHeight: 620,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (blocked) _buildBlockedBanner(theme, l10n),
          Expanded(
            child: ScrollEdgeFade.singleChild(
              fadeColor: theme.bgElevated,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (!_isCheckpointMode) ...[
                    if (turns.isEmpty)
                      _body(l10n.t(L10nKey.rewindEmptyTurns), theme.inkMuted)
                    else ...[
                      InkText(
                        l10n.t(L10nKey.rewindTurnsHeading),
                        role: InkTextRole.labelStrong,
                        color: theme.inkSecondary,
                      ),
                      const SizedBox(height: BistreSpacing.s8),
                      for (final turn in turns)
                        _buildTurnRow(theme, l10n, turn),
                    ],
                    gap12,
                    const FolioDivider(),
                    gap12,
                  ],
                  if (_loading)
                    const SizedBox(height: 24)
                  else if (files.isEmpty)
                    _body(l10n.t(L10nKey.rewindNoFileChanges), theme.inkMuted)
                  else
                    for (final f in files) _buildFileCard(theme, l10n, f),
                ],
              ),
            ),
          ),
          gap12,
          const FolioDivider(),
          gap12,
          _buildActionBar(l10n, blocked, files),
        ],
      ),
    );
  }

  Widget _buildTurnRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineNode turn,
  ) {
    final ctrl = widget.controller;
    final sel = _selectedTurnId == turn.id;
    final summary = plainPreview(turn.content);
    final count = _countFilesForTurn(
      turn.id,
      ctrl.allThreadNodes,
      ctrl.checkpoints,
    );
    final accent = sel ? theme.accentBrass : theme.inkMuted;
    return _padB(
      4,
      BistreInteractive(
        onTap: () {
          setState(() => _selectedTurnId = turn.id);
          unawaited(_loadPreview(EngineRewindTarget.turn(turn.id)));
        },
        semanticsLabel: summary,
        selected: sel,
        builder: (_, hovered, _) => DecoratedBox(
          decoration: BoxDecoration(
            color: sel
                ? theme.accentBrass.withValues(alpha: 0.14)
                : hovered
                ? theme.bgElevated
                : theme.bgSurface,
            borderRadius: BistreRadius.control,
            border: Border.all(
              color: sel ? theme.accentBrass : theme.borderHairline,
            ),
          ),
          child: Padding(
            padding: const EdgeInsetsDirectional.symmetric(
              horizontal: 10,
              vertical: 8,
            ),
            child: Row(
              children: [
                BistreIcon(BistreUiIcon.rewind, size: 13, color: accent),
                const SizedBox(width: 8),
                Expanded(
                  child: InkText(
                    summary,
                    role: InkTextRole.bodyCompact,
                    color: sel ? theme.inkPrimary : theme.inkSecondary,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (count > 0) ...[
                  const SizedBox(width: 8),
                  _meta(
                    l10n.t(L10nKey.rewindFilesCount, {'count': '$count'}),
                    accent,
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _meta(String s, Color c) =>
      InkText(s, role: InkTextRole.captionMeta, color: c);

  Widget _buildFileCard(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineRewindFilePreview file,
  ) {
    final (key, color) = switch (file.action) {
      EngineRewindFileAction.restore => (
        L10nKey.rewindActionRestore,
        theme.accentBrass,
      ),
      EngineRewindFileAction.delete => (
        L10nKey.rewindActionDelete,
        theme.statusErr,
      ),
      EngineRewindFileAction.recreate => (
        L10nKey.rewindActionRecreate,
        theme.statusOk,
      ),
    };
    final ow = _overwriteConflicts.contains(file.filePath);
    return _padB(
      BistreSpacing.s8,
      FolioSurface(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                BistreIcon(BistreUiIcon.document, size: 13, color: color),
                const SizedBox(width: 6),
                Expanded(
                  child: InkText(
                    file.filePath,
                    role: InkTextRole.labelStrong,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(width: 8),
                _meta(l10n.t(key), color),
              ],
            ),
            if (file.hasExternalConflict)
              Padding(
                padding: const EdgeInsetsDirectional.only(top: 6),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    _meta(
                      l10n.t(L10nKey.rewindConflictWarning),
                      theme.statusErr,
                    ),
                    for (final (lbl, prim, add) in [
                      (L10nKey.rewindConflictSkip, !ow, false),
                      (L10nKey.rewindConflictOverwrite, ow, true),
                    ])
                      EngravedButton(
                        label: l10n.t(lbl),
                        compact: true,
                        primary: prim,
                        onPressed: () => setState(
                          () => add
                              ? _overwriteConflicts.add(file.filePath)
                              : _overwriteConflicts.remove(file.filePath),
                        ),
                      ),
                  ],
                ),
              ),
            const SizedBox(height: 8),
            if (file.isBinary)
              _meta(l10n.t(L10nKey.rewindBinaryDiffNote), theme.inkMuted)
            else if (file.diffText.isNotEmpty)
              ToolDiffViewer(
                diffText: file.diffText,
                callId: 'rewind:${file.filePath}',
                maxHeight: 200,
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildActionBar(
    BistreLocalizationController l10n,
    bool blocked,
    List<EngineRewindFilePreview> files,
  ) {
    final ok = !blocked && !_loading && !_submitting;
    final canAct = ok && (_isCheckpointMode || _selectedTurnId != null);
    EngravedButton b(
      String k,
      L10nKey l,
      EngineRewindMode m, [
      bool p = false,
      bool on = true,
    ]) => EngravedButton(
      key: ValueKey<String>(k),
      label: l10n.t(l),
      primary: p,
      compact: true,
      onPressed: canAct && on ? () => unawaited(_confirm(m)) : null,
    );
    return Wrap(
      spacing: BistreSpacing.s8,
      runSpacing: BistreSpacing.s8,
      alignment: WrapAlignment.end,
      children: _isCheckpointMode
          ? [
              EngravedButton(
                label: l10n.t(L10nKey.settingsClose),
                compact: true,
                onPressed: widget.onClose,
              ),
              b(
                'rewind_confirm_code_only',
                L10nKey.rewindRestoreCode,
                EngineRewindMode.codeOnly,
                true,
              ),
            ]
          : [
              b(
                'rewind_action_conversation_only',
                L10nKey.rewindRestoreConversation,
                EngineRewindMode.conversationOnly,
              ),
              b(
                'rewind_action_code_only',
                L10nKey.rewindRestoreCode,
                EngineRewindMode.codeOnly,
                false,
                files.isNotEmpty,
              ),
              b(
                'rewind_action_both',
                L10nKey.rewindRestoreBoth,
                EngineRewindMode.codeAndConversation,
                true,
              ),
            ],
    );
  }
}
