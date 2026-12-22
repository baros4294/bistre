import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/scroll_edge_fade.dart';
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
  String? _selectedTurnId;
  _PreviewPhase _phase = _PreviewPhase.ready;
  EngineRewindPreview? _preview = const EngineRewindPreview();
  RewindDiag? _previewError, _executeError;
  EngineRewindMode? _lastExecuteMode;
  bool _submitting = false;
  int _requestSeq = 0;
  final _overwriteConflicts = <String>{};

  bool get _isCheckpointMode => widget.checkpointId?.isNotEmpty ?? false;
  EngineRewindPreview? get _readyPreview =>
      _phase == _PreviewPhase.ready ? _preview : null;
  String? get _targetTag => _isCheckpointMode
      ? 'checkpoint=${widget.checkpointId}'
      : _selectedTurnId != null
      ? 'turn=$_selectedTurnId'
      : null;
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
    if (_target case final t?) {
      _phase = _PreviewPhase.loading;
      _preview = null;
      unawaited(_loadPreview(t));
    }
  }

  Future<void> _loadPreview(EngineRewindTarget target) async {
    final c = widget.controller, active = c.activeThread;
    if (active == null) return;
    final seq = ++_requestSeq;
    setState(() {
      _phase = _PreviewPhase.loading;
      _preview = null;
      _previewError = null;
      _executeError = null;
      _overwriteConflicts.clear();
    });
    try {
      final next = await c.gateway.previewRewind(
        threadId: active.id,
        workspaceRoot: c.workspaceRootPath,
        target: target,
      );
      if (mounted && seq == _requestSeq) {
        setState(() {
          _phase = _PreviewPhase.ready;
          _preview = next;
        });
      }
    } catch (e) {
      c.noteNonFatal('rewind_preview', e);
      if (mounted && seq == _requestSeq) {
        setState(() {
          _phase = _PreviewPhase.error;
          _previewError = rewindDiagFrom(e);
        });
      }
    }
  }

  Future<void> _confirm(EngineRewindMode mode) async {
    final c = widget.controller, active = c.activeThread, target = _target;
    final preview = _readyPreview;
    if (_submitting || active == null || target == null || preview == null) {
      return;
    }
    final skips = <String>[], overwrites = <String>[];
    for (final f in preview.files) {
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
      c.noteNonFatal('rewind_execute', e);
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
  Widget _scroll(BistreThemeData t, String key, Widget child) =>
      ScrollEdgeFade.singleChild(
        key: ValueKey<String>(key),
        fadeColor: t.bgElevated,
        child: child,
      );
  Widget _progress(
    BistreThemeData t,
    BistreLocalizationController l,
    L10nKey lbl,
    String key, {
    bool compact = false,
  }) => Column(
    key: ValueKey<String>(key),
    mainAxisAlignment: MainAxisAlignment.center,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: compact ? 4 : 10,
    children: [
      compact
          ? InkText.caption(l.t(lbl), color: t.inkSecondary)
          : InkText.compact(l.t(lbl), color: t.inkSecondary),
      FolioProgressBar(
        progress: null,
        reduceMotionOverride: widget.controller.reduceMotionOverride,
        semanticsLabel: l.t(lbl),
      ),
    ],
  );

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context), l = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final turns = _isCheckpointMode ? const <EngineNode>[] : _userTurns();
    final ready = _readyPreview;
    final blocked = ctrl.isStreaming || (ready?.activeRunBlocking ?? false);
    final splitPane =
        !_isCheckpointMode &&
        MediaQuery.sizeOf(context).width >= kPhoneBreakpoint;
    final sep = BistreSpacing.symV(12).pad(const FolioDivider());

    return BistreModalDialog(
      key: const ValueKey<String>('turn_rewind_modal'),
      title: l.t(
        _isCheckpointMode ? L10nKey.rewindCheckpointTitle : L10nKey.rewindTitle,
      ),
      closeLabel: l.t(L10nKey.settingsClose),
      onClose: widget.onClose,
      maxWidth: splitPane ? 960 : 720,
      maxHeight: 620,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      child: _col([
        if (splitPane)
          Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 12,
            children: [
              _buildTurnRail(t, l, turns).exp,
              const FolioDivider(vertical: true),
              Expanded(flex: 2, child: _buildPreviewPane(t, l, ctrl, blocked)),
            ],
          ).exp
        else ...[
          if (!_isCheckpointMode) ...[
            _buildTurnRail(t, l, turns, maxHeight: 168),
            sep,
          ],
          _buildPreviewPane(t, l, ctrl, blocked).exp,
        ],
        sep,
        _buildActionBar(t, l, blocked, ready),
      ]),
    );
  }

  Widget _buildTurnRail(
    BistreThemeData t,
    BistreLocalizationController l,
    List<EngineNode> turns, {
    double? maxHeight,
  }) {
    if (turns.isEmpty) {
      return InkText.compact(l.t(L10nKey.rewindEmptyTurns), color: t.inkMuted);
    }
    final list = _scroll(
      t,
      'rewind_turn_rail',
      _col([
        for (final turn in turns)
          buildRewindTurnRow(
            t,
            l,
            widget.controller,
            turn,
            selected: _selectedTurnId == turn.id,
            onTap: _submitting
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
        InkText.label(l.t(L10nKey.rewindTurnsHeading), color: t.inkSecondary),
        if (maxHeight != null)
          list.constrain(maxHeight: maxHeight)
        else
          list.exp,
      ],
      gap: 8,
      min: maxHeight != null,
    );
  }

  Widget _buildPreviewPane(
    BistreThemeData t,
    BistreLocalizationController l,
    FolioController ctrl,
    bool blocked,
  ) => _col([
    if (blocked)
      FolioSurface(
        child: Row(
          spacing: 8,
          children: [
            InkText.compact(
              l.t(L10nKey.rewindActiveRunWarning),
              color: t.statusErr,
            ).exp,
            EngravedButton(
              label: l.t(L10nKey.toolStop),
              compact: true,
              onPressed: () => unawaited(ctrl.cancelStreaming()),
            ),
          ],
        ),
      ),
    _scroll(t, 'rewind_diff_pane', _buildPreviewBody(t, l, ctrl)).exp,
    if (_executeError case final err?)
      buildRewindErrorBanner(
        t,
        l,
        ctrl,
        scope: 'execute',
        diag: err,
        msg: L10nKey.rewindExecuteError,
        targetTag: _targetTag,
        onRetry: _submitting || _lastExecuteMode == null
            ? null
            : () => unawaited(_confirm(_lastExecuteMode!)),
        onDismiss: () => setState(() => _executeError = null),
      ),
  ], gap: 12);

  Widget _buildPreviewBody(
    BistreThemeData t,
    BistreLocalizationController l,
    FolioController ctrl,
  ) => switch (_phase) {
    _PreviewPhase.loading => FolioSurface(
      child: _progress(
        t,
        l,
        L10nKey.rewindPreviewLoading,
        'rewind_preview_loading',
      ).constrain(minHeight: 72),
    ),
    _PreviewPhase.error => buildRewindErrorBanner(
      t,
      l,
      ctrl,
      scope: 'preview',
      diag: _previewError!,
      msg: L10nKey.rewindPreviewError,
      targetTag: _targetTag,
      onRetry: _target == null ? null : () => unawaited(_loadPreview(_target!)),
    ),
    _PreviewPhase.ready =>
      (_preview?.files ?? const []).isEmpty
          ? InkText.compact(l.t(L10nKey.rewindNoFileChanges), color: t.inkMuted)
          : _col([
              for (final f in _preview!.files)
                buildRewindFileCard(
                  t,
                  l,
                  f,
                  overwrite: _overwriteConflicts.contains(f.filePath),
                  onToggle: (add) => setState(
                    () => add
                        ? _overwriteConflicts.add(f.filePath)
                        : _overwriteConflicts.remove(f.filePath),
                  ),
                ),
            ]),
  };

  Widget _buildActionBar(
    BistreThemeData t,
    BistreLocalizationController l,
    bool blocked,
    EngineRewindPreview? ready,
  ) {
    final files = ready?.files ?? const <EngineRewindFilePreview>[];
    final canAct =
        !blocked &&
        !_submitting &&
        ready != null &&
        (_isCheckpointMode || _selectedTurnId != null);
    Widget action(
      String key,
      L10nKey lbl,
      EngineRewindMode m, {
      bool primary = false,
      bool enabled = true,
    }) => EngravedButton(
      key: ValueKey<String>(key),
      label: l.t(lbl),
      compact: true,
      primary: primary,
      onPressed: canAct && enabled ? () => unawaited(_confirm(m)) : null,
    );
    return _col([
      if (_submitting)
        _progress(
          t,
          l,
          L10nKey.rewindSubmitting,
          'rewind_submitting_indicator',
          compact: true,
        ),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        alignment: WrapAlignment.end,
        children: [
          if (_isCheckpointMode) ...[
            EngravedButton(
              label: l.t(L10nKey.settingsClose),
              compact: true,
              onPressed: widget.onClose,
            ),
            action(
              'rewind_confirm_code_only',
              L10nKey.rewindRestoreCode,
              EngineRewindMode.codeOnly,
              primary: true,
            ),
          ] else ...[
            action(
              'rewind_action_conversation_only',
              L10nKey.rewindRestoreConversation,
              EngineRewindMode.conversationOnly,
            ),
            action(
              'rewind_action_code_only',
              L10nKey.rewindRestoreCode,
              EngineRewindMode.codeOnly,
              enabled: files.isNotEmpty,
            ),
            action(
              'rewind_action_both',
              L10nKey.rewindRestoreBoth,
              EngineRewindMode.codeAndConversation,
              primary: true,
            ),
          ],
        ],
      ),
    ], gap: 8);
  }
}
