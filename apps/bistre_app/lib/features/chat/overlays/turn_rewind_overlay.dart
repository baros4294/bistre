import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/bistre_modal_dialog.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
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
      _lastEmptyEscAt = null;
      return false;
    }
    if (ctrl.isStreaming) {
      _lastEmptyEscAt = null;
      unawaited(ctrl.cancelStreaming());
      return true;
    }
    final now = DateTime.now();
    final isDouble =
        _lastEmptyEscAt != null &&
        now.difference(_lastEmptyEscAt!) <= const Duration(milliseconds: 500);
    _lastEmptyEscAt = isDouble ? null : now;
    if (isDouble) ctrl.openRewindMenu();
    return isDouble;
  }
}

int _countFilesForTurn(String turnNodeId, FolioController ctrl) {
  if (ctrl.checkpoints.isEmpty) return 0;
  final children = <String, List<String>>{};
  int? targetMs;
  for (final n in ctrl.allThreadNodes) {
    if (n.id == turnNodeId) targetMs = n.createdAtMs;
    if (n.parentId case final p?) (children[p] ??= []).add(n.id);
  }
  final desc = <String>{};
  for (final stack = [turnNodeId]; stack.isNotEmpty;) {
    final id = stack.removeLast();
    if (desc.add(id)) stack.addAll(children[id] ?? const []);
  }
  return {
    for (final cp in ctrl.checkpoints)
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

  EngineRewindTarget? get _target => _isCheckpointMode
      ? EngineRewindTarget.checkpoint(widget.checkpointId)
      : _selectedTurnId != null
      ? EngineRewindTarget.turn(_selectedTurnId)
      : null;

  @override
  void initState() {
    super.initState();
    if (!_isCheckpointMode) _selectedTurnId = _userTurns().firstOrNull?.id;
    if (_target case final t?) unawaited(_loadPreview(t));
  }

  Future<void> _loadPreview(EngineRewindTarget target) async {
    final c = widget.controller, active = c.activeThread;
    if (active == null) return;
    final seq = ++_requestSeq;
    setState(() {
      _loading = true;
      _overwriteConflicts.clear();
    });
    EngineRewindPreview? next;
    try {
      next = await c.gateway.previewRewind(
        threadId: active.id,
        workspaceRoot: c.workspaceRootPath,
        target: target,
      );
    } catch (e) {
      c.fail(e, threadId: active.id);
    }
    if (!mounted || seq != _requestSeq) return;
    setState(() {
      _preview = next;
      _loading = false;
    });
  }

  Future<void> _confirm(EngineRewindMode mode) async {
    final c = widget.controller, active = c.activeThread, target = _target;
    if (_submitting || active == null || target == null) return;
    final skips = <String>[], overwrites = <String>[];
    for (final f in _preview?.files ?? const <EngineRewindFilePreview>[]) {
      if (!f.hasExternalConflict) continue;
      (_overwriteConflicts.contains(f.filePath) ? overwrites : skips).add(
        f.filePath,
      );
    }
    setState(() => _submitting = true);
    try {
      await c.applyRewindResult(
        await c.gateway.executeRewind(
          threadId: active.id,
          workspaceRoot: c.workspaceRootPath,
          target: target,
          mode: mode,
          overwriteConflictPaths: overwrites,
          skipPaths: skips,
        ),
      );
    } catch (e) {
      c.fail(e, threadId: active.id);
    }
    if (mounted) setState(() => _submitting = false);
  }

  Widget _padB(double b, Widget c) => BistreSpacing.only(b: b).pad(c);
  Widget _body(String s, Color c, {bool ellip = false}) => InkText.compact(
    s,
    color: c,
    maxLines: ellip ? 1 : null,
    overflow: ellip ? TextOverflow.ellipsis : null,
  );
  Widget _meta(String s, Color c) => InkText.caption(s, color: c);
  Widget _btn(
    String lbl,
    VoidCallback? fn, {
    String? key,
    bool prim = false,
    bool? selected,
  }) => EngravedButton(
    key: key == null ? null : ValueKey<String>(key),
    label: lbl,
    compact: true,
    primary: prim,
    selected: selected,
    inMutuallyExclusiveGroup: selected != null ? true : null,
    onPressed: fn,
  );

  String _statusAnnouncement(
    BistreLocalizationController l,
    bool blocked,
    List<EngineRewindFilePreview> files,
  ) {
    final previewStatus = _loading
        ? l.t(L10nKey.asyncPanelLoading)
        : files.isEmpty
        ? l.t(L10nKey.rewindNoFileChanges)
        : l.t(L10nKey.rewindFilesCount, {'count': '${files.length}'});
    return blocked
        ? l.joinMeta([l.t(L10nKey.rewindActiveRunWarning), previewStatus])
        : previewStatus;
  }

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context), l = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final turns = _isCheckpointMode ? const <EngineNode>[] : _userTurns();
    final blocked = ctrl.isStreaming || (_preview?.activeRunBlocking ?? false);
    final files = _preview?.files ?? const <EngineRewindFilePreview>[];
    final statusAnnouncement = _statusAnnouncement(l, blocked, files);
    const sep = Column(
      children: [SizedBox(height: 12), FolioDivider(), SizedBox(height: 12)],
    );

    return BistreModalDialog(
      key: const ValueKey<String>('turn_rewind_modal'),
      title: l.t(
        _isCheckpointMode ? L10nKey.rewindCheckpointTitle : L10nKey.rewindTitle,
      ),
      closeLabel: l.t(L10nKey.settingsClose),
      onClose: widget.onClose,
      maxWidth: 720,
      maxHeight: 620,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          BistreLiveStatus.announcer(announcement: statusAnnouncement),
          if (blocked)
            _padB(
              12,
              FolioSurface(
                child: Row(
                  spacing: 8,
                  children: [
                    _body(l.t(L10nKey.rewindActiveRunWarning), t.statusErr).exp,
                    _btn(
                      l.t(L10nKey.toolStop),
                      () => unawaited(ctrl.cancelStreaming()),
                    ),
                  ],
                ),
              ),
            ),
          ScrollEdgeFade.singleChild(
            fadeColor: t.bgElevated,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (!_isCheckpointMode) ...[
                  if (turns.isEmpty)
                    _body(l.t(L10nKey.rewindEmptyTurns), t.inkMuted)
                  else ...[
                    _padB(
                      8,
                      InkText.label(
                        l.t(L10nKey.rewindTurnsHeading),
                        color: t.inkSecondary,
                      ),
                    ),
                    for (final turn in turns) _buildTurnRow(t, l, turn),
                  ],
                  sep,
                ],
                if (_loading)
                  const SizedBox(height: 24)
                else if (files.isEmpty)
                  _body(l.t(L10nKey.rewindNoFileChanges), t.inkMuted)
                else
                  for (final f in files) _buildFileCard(t, l, f),
              ],
            ),
          ).exp,
          sep,
          _buildActionBar(l, blocked, files),
        ],
      ),
    );
  }

  Widget _buildTurnRow(
    BistreThemeData t,
    BistreLocalizationController l,
    EngineNode turn,
  ) {
    final sel = _selectedTurnId == turn.id;
    final summary = plainPreview(turn.content);
    final count = _countFilesForTurn(turn.id, widget.controller);
    final accent = sel ? t.accentBrass : t.inkMuted;
    return _padB(
      4,
      BistreInteractive(
        onTap: () {
          setState(() => _selectedTurnId = turn.id);
          unawaited(_loadPreview(EngineRewindTarget.turn(turn.id)));
        },
        semanticsLabel: summary,
        selected: sel,
        builder: (_, hovered, _) => Container(
          padding: BistreSpacing.xy(10, 8),
          decoration: BoxDecoration(
            color: sel
                ? t.accentBrass.withValues(alpha: 0.14)
                : (hovered ? t.bgElevated : t.bgSurface),
            borderRadius: BistreRadius.control,
            border: Border.all(color: sel ? t.accentBrass : t.borderHairline),
          ),
          child: Row(
            spacing: 8,
            children: [
              BistreUiIcon.rewind.glyph(13, accent),
              _body(
                summary,
                sel ? t.inkPrimary : t.inkSecondary,
                ellip: true,
              ).exp,
              if (count > 0)
                _meta(
                  l.t(L10nKey.rewindFilesCount, {'count': '$count'}),
                  accent,
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildFileCard(
    BistreThemeData t,
    BistreLocalizationController l,
    EngineRewindFilePreview file,
  ) {
    final (key, color) = switch (file.action) {
      EngineRewindFileAction.restore => (
        L10nKey.rewindActionRestore,
        t.accentBrass,
      ),
      EngineRewindFileAction.delete => (
        L10nKey.rewindActionDelete,
        t.statusErr,
      ),
      EngineRewindFileAction.recreate => (
        L10nKey.rewindActionRecreate,
        t.statusOk,
      ),
    };
    final ow = _overwriteConflicts.contains(file.filePath);
    return _padB(
      8,
      FolioSurface(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8,
          children: [
            Row(
              spacing: 6,
              children: [
                BistreUiIcon.document.glyph(13, color),
                InkText.label(file.filePath, singleLine: true).exp,
                _meta(l.t(key), color),
              ],
            ),
            if (file.hasExternalConflict)
              Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  _meta(l.t(L10nKey.rewindConflictWarning), t.statusErr),
                  for (final (lbl, prim, add) in [
                    (L10nKey.rewindConflictSkip, !ow, false),
                    (L10nKey.rewindConflictOverwrite, ow, true),
                  ])
                    _btn(
                      l.t(lbl),
                      () => setState(
                        () => add
                            ? _overwriteConflicts.add(file.filePath)
                            : _overwriteConflicts.remove(file.filePath),
                      ),
                      prim: prim,
                      selected: prim,
                    ),
                ],
              ),
            if (file.isBinary)
              _meta(l.t(L10nKey.rewindBinaryDiffNote), t.inkMuted)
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
    BistreLocalizationController l,
    bool blocked,
    List<EngineRewindFilePreview> files,
  ) {
    final canAct =
        !blocked &&
        !_loading &&
        !_submitting &&
        (_isCheckpointMode || _selectedTurnId != null);
    Widget act(
      String k,
      L10nKey lbl,
      EngineRewindMode m, [
      bool p = false,
      bool on = true,
    ]) => _btn(
      l.t(lbl),
      canAct && on ? () => unawaited(_confirm(m)) : null,
      key: k,
      prim: p,
    );
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      alignment: WrapAlignment.end,
      children: _isCheckpointMode
          ? [
              _btn(l.t(L10nKey.settingsClose), widget.onClose),
              act(
                'rewind_confirm_code_only',
                L10nKey.rewindRestoreCode,
                EngineRewindMode.codeOnly,
                true,
              ),
            ]
          : [
              act(
                'rewind_action_conversation_only',
                L10nKey.rewindRestoreConversation,
                EngineRewindMode.conversationOnly,
              ),
              act(
                'rewind_action_code_only',
                L10nKey.rewindRestoreCode,
                EngineRewindMode.codeOnly,
                false,
                files.isNotEmpty,
              ),
              act(
                'rewind_action_both',
                L10nKey.rewindRestoreBoth,
                EngineRewindMode.codeAndConversation,
                true,
              ),
            ],
    );
  }
}
