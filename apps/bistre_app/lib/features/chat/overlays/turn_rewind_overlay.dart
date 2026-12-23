import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'turn_rewind_cards.dart';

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

enum _PreviewPhase { loading, ready, error }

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
  late BistreThemeData _t;
  late BistreLocalizationController _l;
  String? _selectedTurnId;
  _PreviewPhase _phase = _PreviewPhase.ready;
  EngineRewindPreview? _preview = const EngineRewindPreview();
  RewindDiag? _previewError, _executeError;
  EngineRewindMode? _lastExecuteMode;
  bool _submitting = false;
  int _requestSeq = 0;
  final _overwriteConflicts = <String>{};

  FolioController get _ctrl => widget.controller;
  bool get _isCheckpointMode => widget.checkpointId?.isNotEmpty ?? false;
  EngineRewindPreview? get _readyPreview =>
      _phase == _PreviewPhase.ready ? _preview : null;
  String? get _targetTag => _isCheckpointMode
      ? 'checkpoint=${widget.checkpointId}'
      : _selectedTurnId != null
      ? 'turn=$_selectedTurnId'
      : null;
  List<EngineNode> _userTurns() => [
    for (final n in _ctrl.visibleBranchNodes.reversed)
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
    if (_target case final t?) {
      _phase = _PreviewPhase.loading;
      _preview = null;
      unawaited(_loadPreview(t));
    }
  }

  Future<void> _loadPreview(EngineRewindTarget target) async {
    final active = _ctrl.activeThread;
    if (active == null) return;
    final seq = ++_requestSeq;
    setState(() {
      _phase = _PreviewPhase.loading;
      _preview = null;
      _previewError = _executeError = null;
      _overwriteConflicts.clear();
    });
    try {
      final next = await _ctrl.gateway.previewRewind(
        threadId: active.id,
        workspaceRoot: _ctrl.workspaceRootPath,
        target: target,
      );
      if (mounted && seq == _requestSeq) {
        setState(() {
          _phase = _PreviewPhase.ready;
          _preview = next;
        });
      }
    } catch (e) {
      _ctrl.noteNonFatal('rewind_preview', e);
      if (mounted && seq == _requestSeq) {
        setState(() {
          _phase = _PreviewPhase.error;
          _previewError = rewindDiagFrom(e);
        });
      }
    }
  }

  Future<void> _confirm(EngineRewindMode mode) async {
    final active = _ctrl.activeThread, target = _target, prev = _readyPreview;
    if (_submitting || active == null || target == null || prev == null) return;
    final skips = <String>[], overwrites = <String>[];
    for (final f in prev.files) {
      if (!f.hasExternalConflict) continue;
      (_overwriteConflicts.contains(f.filePath) ? overwrites : skips).add(
        f.filePath,
      );
    }
    setState(() {
      _submitting = true;
      _lastExecuteMode = mode;
      _executeError = null;
    });
    try {
      await _ctrl.applyRewindResult(
        await _ctrl.gateway.executeRewind(
          threadId: active.id,
          workspaceRoot: _ctrl.workspaceRootPath,
          target: target,
          mode: mode,
          overwriteConflictPaths: overwrites,
          skipPaths: skips,
        ),
      );
    } catch (e) {
      _ctrl.noteNonFatal('rewind_execute', e);
      if (mounted) setState(() => _executeError = rewindDiagFrom(e));
    }
    if (mounted) setState(() => _submitting = false);
  }

  Widget _col(List<Widget> children, {double gap = 0, bool min = false}) =>
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: min ? MainAxisSize.min : MainAxisSize.max,
        spacing: gap,
        children: children,
      );
  Widget _scroll(String key, Widget child) => ScrollEdgeFade.singleChild(
    key: ValueKey(key),
    fadeColor: _t.bgElevated,
    child: child,
  );
  Widget _progress(L10nKey lbl, String key, {bool compact = false}) => Column(
    key: ValueKey(key),
    mainAxisAlignment: MainAxisAlignment.center,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: compact ? 4 : 10,
    children: [
      compact
          ? InkText.caption(_l.t(lbl), color: _t.inkSecondary)
          : InkText.compact(_l.t(lbl), color: _t.inkSecondary),
      FolioProgressBar(
        progress: null,
        reduceMotionOverride: _ctrl.reduceMotionOverride,
        semanticsLabel: _l.t(lbl),
      ),
    ],
  );

  String _statusAnnouncement(bool blocked, int fileCount) {
    final preview = switch (_phase) {
      _PreviewPhase.loading => _l.t(L10nKey.asyncPanelLoading),
      _PreviewPhase.error => _l.t(L10nKey.rewindPreviewError),
      _PreviewPhase.ready =>
        fileCount == 0
            ? _l.t(L10nKey.rewindNoFileChanges)
            : _l.t(L10nKey.rewindFilesCount, {'count': '$fileCount'}),
    };
    return blocked
        ? _l.joinMeta([_l.t(L10nKey.rewindActiveRunWarning), preview])
        : preview;
  }

  @override
  Widget build(BuildContext context) {
    _t = BistreTheme.of(context);
    _l = BistreLocalizations.of(context);
    final turns = _isCheckpointMode ? const <EngineNode>[] : _userTurns();
    final ready = _readyPreview;
    final blocked = _ctrl.isStreaming || (ready?.activeRunBlocking ?? false);
    final split =
        !_isCheckpointMode &&
        MediaQuery.sizeOf(context).width >= kPhoneBreakpoint;
    final sep = BistreSpacing.symV(12).pad(const FolioDivider());
    return BistreModalDialog(
      key: const ValueKey('turn_rewind_modal'),
      title: _l.t(
        _isCheckpointMode ? L10nKey.rewindCheckpointTitle : L10nKey.rewindTitle,
      ),
      closeLabel: _l.t(L10nKey.settingsClose),
      onClose: widget.onClose,
      maxWidth: split ? 960 : 720,
      maxHeight: 620,
      reduceMotionOverride: _ctrl.reduceMotionOverride,
      child: _col([
        BistreLiveStatus.announcer(
          announcement: _statusAnnouncement(blocked, ready?.files.length ?? 0),
        ),
        if (split)
          Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 12,
            children: [
              _buildTurnRail(turns).exp,
              const FolioDivider(vertical: true),
              Expanded(flex: 2, child: _buildPreviewPane(blocked)),
            ],
          ).exp
        else ...[
          if (!_isCheckpointMode) ...[_buildTurnRail(turns, maxH: 168), sep],
          _buildPreviewPane(blocked).exp,
        ],
        sep,
        _buildActionBar(blocked, ready),
      ]),
    );
  }

  Widget _buildTurnRail(List<EngineNode> turns, {double? maxH}) {
    if (turns.isEmpty) {
      return InkText.compact(
        _l.t(L10nKey.rewindEmptyTurns),
        color: _t.inkMuted,
      );
    }
    final list = _scroll(
      'rewind_turn_rail',
      _col([
        for (final turn in turns)
          buildRewindTurnRow(
            _t,
            _l,
            _ctrl,
            turn,
            _selectedTurnId == turn.id,
            _submitting
                ? null
                : () {
                    setState(() => _selectedTurnId = turn.id);
                    unawaited(_loadPreview(EngineRewindTarget.turn(turn.id)));
                  },
          ),
      ]),
    );
    return _col(
      [
        InkText.label(_l.t(L10nKey.rewindTurnsHeading), color: _t.inkSecondary),
        maxH != null ? list.constrain(maxHeight: maxH) : list.exp,
      ],
      gap: 8,
      min: maxH != null,
    );
  }

  Widget _buildPreviewPane(bool blocked) => _col([
    if (blocked)
      FolioSurface(
        child: Row(
          spacing: 8,
          children: [
            InkText.compact(
              _l.t(L10nKey.rewindActiveRunWarning),
              color: _t.statusErr,
            ).exp,
            EngravedButton(
              label: _l.t(L10nKey.toolStop),
              compact: true,
              onPressed: () => unawaited(_ctrl.cancelStreaming()),
            ),
          ],
        ),
      ),
    _scroll('rewind_diff_pane', _buildPreviewBody()).exp,
    if (_executeError case final err?)
      buildRewindErrorBanner(
        _t,
        _l,
        _ctrl,
        'execute',
        err,
        L10nKey.rewindExecuteError,
        targetTag: _targetTag,
        onRetry: _submitting || _lastExecuteMode == null
            ? null
            : () => unawaited(_confirm(_lastExecuteMode!)),
        onDismiss: () => setState(() => _executeError = null),
      ),
  ], gap: 12);

  Widget _buildPreviewBody() => switch (_phase) {
    _PreviewPhase.loading => FolioSurface(
      child: _progress(
        L10nKey.rewindPreviewLoading,
        'rewind_preview_loading',
      ).constrain(minHeight: 72),
    ),
    _PreviewPhase.error => buildRewindErrorBanner(
      _t,
      _l,
      _ctrl,
      'preview',
      _previewError!,
      L10nKey.rewindPreviewError,
      targetTag: _targetTag,
      onRetry: _target == null ? null : () => unawaited(_loadPreview(_target!)),
    ),
    _PreviewPhase.ready =>
      (_preview?.files ?? const []).isEmpty
          ? InkText.compact(
              _l.t(L10nKey.rewindNoFileChanges),
              color: _t.inkMuted,
            )
          : _col([
              for (final f in _preview!.files)
                buildRewindFileCard(
                  _t,
                  _l,
                  f,
                  _overwriteConflicts.contains(f.filePath),
                  (add) => setState(
                    () => add
                        ? _overwriteConflicts.add(f.filePath)
                        : _overwriteConflicts.remove(f.filePath),
                  ),
                ),
            ]),
  };

  Widget _buildActionBar(bool blocked, EngineRewindPreview? ready) {
    final files = ready?.files ?? const <EngineRewindFilePreview>[];
    final canAct =
        !blocked &&
        !_submitting &&
        ready != null &&
        (_isCheckpointMode || _selectedTurnId != null);
    final acts = _isCheckpointMode
        ? [
            (
              'rewind_confirm_code_only',
              L10nKey.rewindRestoreCode,
              EngineRewindMode.codeOnly,
              true,
              true,
            ),
          ]
        : [
            (
              'rewind_action_conversation_only',
              L10nKey.rewindRestoreConversation,
              EngineRewindMode.conversationOnly,
              false,
              true,
            ),
            (
              'rewind_action_code_only',
              L10nKey.rewindRestoreCode,
              EngineRewindMode.codeOnly,
              false,
              files.isNotEmpty,
            ),
            (
              'rewind_action_both',
              L10nKey.rewindRestoreBoth,
              EngineRewindMode.codeAndConversation,
              true,
              true,
            ),
          ];
    return _col([
      if (_submitting)
        _progress(
          L10nKey.rewindSubmitting,
          'rewind_submitting_indicator',
          compact: true,
        ),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        alignment: WrapAlignment.end,
        children: [
          if (_isCheckpointMode)
            EngravedButton(
              label: _l.t(L10nKey.settingsClose),
              compact: true,
              onPressed: widget.onClose,
            ),
          for (final (k, lbl, m, prim, en) in acts)
            EngravedButton(
              key: ValueKey(k),
              label: _l.t(lbl),
              compact: true,
              primary: prim,
              onPressed: canAct && en ? () => unawaited(_confirm(m)) : null,
            ),
        ],
      ),
    ], gap: 8);
  }
}
