import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'turn_rewind_cards.dart';
import 'turn_rewind_counts.dart';

export 'turn_rewind_cards.dart' show EmptyComposerEscapeTracker;
export 'turn_rewind_counts.dart'
    show
        debugRewindPrecomputeCount,
        debugRewindPreviewCount,
        precomputeTurnFileCounts;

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
  static final _sep = BistreSpacing.symV(12).pad(const FolioDivider());

  late BistreThemeData _t;
  late BistreLocalizationController _l;
  String? _selectedTurnId;
  _PreviewPhase _phase = _PreviewPhase.ready;
  EngineRewindPreview? _preview = const EngineRewindPreview();
  RewindDiag? _previewError, _executeError;
  EngineRewindMode? _lastExecuteMode;
  bool _submitting = false, _lastStreaming = false;
  int _requestSeq = 0;
  final _overwriteConflicts = <String>{};
  Object? _cacheKey;
  List<RewindTurnEntry> _cachedTurns = const [];

  FolioController get _ctrl => widget.controller;
  bool get _isCheckpointMode => widget.checkpointId?.isNotEmpty ?? false;
  EngineRewindPreview? get _readyPreview =>
      _phase == _PreviewPhase.ready ? _preview : null;
  String? get _targetTag => _isCheckpointMode
      ? 'checkpoint=${widget.checkpointId}'
      : _selectedTurnId != null
      ? 'turn=$_selectedTurnId'
      : null;

  Object _currentKey(FolioController c) {
    final a = c.visibleBranchNodes, v = c.visibleBranchNodes, p = c.checkpoints;
    return (a, a.length, v, v.length, p, p.length);
  }

  List<RewindTurnEntry> _ensureTurnCache() {
    if (_isCheckpointMode) return const [];
    final c = _ctrl, key = _currentKey(c);
    if (key == _cacheKey) return _cachedTurns;
    _cacheKey = key;
    return _cachedTurns = buildRewindTurnEntries(
      c.visibleBranchNodes,
      c.visibleBranchNodes,
      c.checkpoints,
    );
  }

  void _onControllerChanged() {
    if (!mounted) return;
    final c = _ctrl;
    if (_lastStreaming != c.isStreaming ||
        (!_isCheckpointMode && _currentKey(c) != _cacheKey)) {
      setState(() => _lastStreaming = c.isStreaming);
    }
  }

  EngineRewindTarget? get _target => _isCheckpointMode
      ? EngineRewindTarget.checkpoint(widget.checkpointId)
      : _selectedTurnId != null
      ? EngineRewindTarget.turn(_selectedTurnId)
      : null;

  void _bind(FolioController c, bool add) {
    for (final ChangeNotifier n in [c, c.threadStore]) {
      (add ? n.addListener : n.removeListener)(_onControllerChanged);
    }
  }

  @override
  void initState() {
    super.initState();
    _lastStreaming = _ctrl.isStreaming;
    _bind(_ctrl, true);
    final turns = _ensureTurnCache();
    if (!_isCheckpointMode) _selectedTurnId = turns.firstOrNull?.turn.id;
    if (_target case final t?) unawaited(_loadPreview(t));
  }

  @override
  void didUpdateWidget(covariant TurnRewindOverlay old) {
    super.didUpdateWidget(old);
    final changed = old.controller != _ctrl;
    if (changed) {
      _bind(old.controller, false);
      _bind(_ctrl, true);
      _lastStreaming = _ctrl.isStreaming;
    }
    if (changed || old.checkpointId != widget.checkpointId) _cacheKey = null;
  }

  @override
  void dispose() {
    _bind(_ctrl, false);
    super.dispose();
  }

  void _setPreview(_PreviewPhase p, {EngineRewindPreview? r, RewindDiag? err}) {
    setState(() {
      _phase = p;
      _preview = r;
      _previewError = err;
    });
  }

  Future<void> _loadPreview(EngineRewindTarget target) async {
    final active = _ctrl.activeThread;
    if (active == null) return;
    final seq = ++_requestSeq;
    _executeError = null;
    _overwriteConflicts.clear();
    _setPreview(_PreviewPhase.loading);
    try {
      final next = await _ctrl.gateway.previewRewind(
        threadId: active.id,
        workspaceRoot: _ctrl.workspaceRootPath,
        target: target,
      );
      if (mounted && seq == _requestSeq) {
        _setPreview(_PreviewPhase.ready, r: next);
      }
    } catch (e) {
      _ctrl.noteNonFatal('rewind_preview', e);
      if (mounted && seq == _requestSeq) {
        _setPreview(_PreviewPhase.error, err: rewindDiagFrom(e));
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
      await _ctrl.threadWorkspaceController.applyRewindResult(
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

  Widget _btn(L10nKey l, VoidCallback? fn, {String? k, bool p = false}) =>
      EngravedButton(
        key: k == null ? null : ValueKey(k),
        label: _l.t(l),
        compact: true,
        primary: p,
        onPressed: fn,
      );

  Widget _list(
    String k,
    int n,
    IndexedWidgetBuilder b, {
    bool shrink = false,
    Color? fadeColor,
  }) => ScrollEdgeFade(
    key: ValueKey(k),
    fadeColor: fadeColor ?? _t.bgElevated,
    child: ListView.builder(
      padding: EdgeInsets.zero,
      shrinkWrap: shrink,
      itemCount: n,
      itemBuilder: b,
    ),
  );

  Widget _progress(L10nKey lbl, String key, {bool compact = false}) => Column(
    key: ValueKey(key),
    mainAxisAlignment: MainAxisAlignment.center,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: compact ? 4 : 10,
    children: [
      (compact ? InkText.caption : InkText.compact)(
        _l.t(lbl),
        color: _t.inkSecondary,
      ),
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
    final turns = _ensureTurnCache();
    final ready = _readyPreview;
    final blocked = _ctrl.isStreaming || (ready?.activeRunBlocking ?? false);
    final split =
        !_isCheckpointMode &&
        MediaQuery.sizeOf(context).width >= kPhoneBreakpoint;
    return BistreModalDialog(
      key: const ValueKey('turn_rewind_modal'),
      icon: BistreUiIcon.rewind,
      title: _l.t(
        _isCheckpointMode ? L10nKey.rewindCheckpointTitle : L10nKey.rewindTitle,
      ),
      closeLabel: _l.t(L10nKey.shellClose),
      onClose: widget.onClose,
      showDivider: true,
      maxWidth: split ? 960 : 720,
      maxHeight: 620,
      reduceMotionOverride: _ctrl.reduceMotionOverride,
      child: bistreColumn([
        BistreLiveStatus.announcer(
          announcement: _statusAnnouncement(blocked, ready?.files.length ?? 0),
        ),
        if (split)
          bistreRow(
            [
              _buildTurnRail(turns, ready).exp,
              Expanded(flex: 2, child: _buildPreviewPane(blocked)),
            ],
            spacing: 12,
            max: true,
            crossAxisAlignment: CrossAxisAlignment.stretch,
          ).exp
        else ...[
          if (!_isCheckpointMode) ...[
            _buildTurnRail(turns, ready, maxH: 168),
            _sep,
          ],
          _buildPreviewPane(blocked).exp,
        ],
        _sep,
        _buildActionBar(blocked, ready),
      ], max: true),
    );
  }

  Widget _buildTurnRail(
    List<RewindTurnEntry> turns,
    EngineRewindPreview? ready, {
    double? maxH,
  }) {
    if (turns.isEmpty) {
      return InkText.compact(
        _l.t(L10nKey.rewindEmptyTurns),
        color: _t.inkMuted,
      );
    }
    final list = _list(
      'rewind_turn_rail',
      turns.length,
      shrink: maxH != null && turns.length <= 4,
      fadeColor: _t.bgSurface,
      (_, idx) {
        final e = turns[idx], id = e.turn.id;
        final isSelected = _selectedTurnId == id;
        return buildRewindTurnRow(
          _t,
          _l,
          e,
          isSelected,
          _submitting
              ? null
              : () {
                  setState(() => _selectedTurnId = id);
                  unawaited(_loadPreview(EngineRewindTarget.turn(id)));
                },
          fileCountOverride: isSelected && ready != null
              ? ready.files.length
              : null,
        );
      },
    );
    return bistrePanel(
      _t.bgSurface,
      radius: BistreRadius.card,
      border: _t.borderHairline,
      padding: BistreSpacing.xy(10, 10),
      child: bistreColumn(
        [
          InkText.caption(
            _l.t(L10nKey.rewindTurnsHeading),
            color: _t.inkMuted,
            fontWeight: FontWeight.w600,
            isHeader: true,
          ),
          maxH != null ? list.constrain(maxHeight: maxH) : list.exp,
        ],
        spacing: 8,
        max: maxH == null,
      ),
    );
  }

  Widget _buildPreviewPane(bool blocked) => bistreColumn(
    [
      if (blocked)
        FolioSurface(
          child: bistreRow(
            [
              InkText.compact(
                _l.t(L10nKey.rewindActiveRunWarning),
                color: _t.statusErr,
              ).exp,
              _btn(
                L10nKey.toolStop,
                () =>
                    unawaited(_ctrl.composerDraftController.cancelStreaming()),
              ),
            ],
            spacing: 8,
            max: true,
          ),
        ),
      _buildPreviewBody().exp,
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
    ],
    spacing: 12,
    max: true,
  );

  Widget _buildPreviewBody() {
    final files = _readyPreview?.files ?? const <EngineRewindFilePreview>[];
    if (files.isNotEmpty) {
      return bistrePanel(
        _t.bgCanvas,
        radius: BistreRadius.card,
        border: _t.borderHairline,
        padding: BistreSpacing.xy(12, 12),
        child: _list('rewind_diff_pane', files.length, fadeColor: _t.bgCanvas, (
          _,
          idx,
        ) {
          final f = files[idx];
          return buildRewindFileCard(
            _t,
            _l,
            f,
            _overwriteConflicts.contains(f.filePath),
            (add) => setState(
              () => (add
                  ? _overwriteConflicts.add
                  : _overwriteConflicts.remove)(f.filePath),
            ),
          );
        }),
      );
    }
    final content = switch (_phase) {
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
        onRetry: _target == null
            ? null
            : () => unawaited(_loadPreview(_target!)),
      ),
      _PreviewPhase.ready => Center(
        child: BistreSpacing.xy(BistreSpacing.s16, BistreSpacing.s24).pad(
          Column(
            key: const ValueKey('rewind_empty_preview_state'),
            mainAxisSize: MainAxisSize.min,
            children: [
              bistrePanel(
                _t.bgSurface,
                radius: BistreRadius.full,
                border: _t.borderHairline,
                padding: const EdgeInsetsDirectional.all(10),
                child: BistreUiIcon.document.glyph(18, _t.inkMuted),
              ),
              const SizedBox(height: BistreSpacing.s12),
              InkText.label(
                _l.t(L10nKey.rewindNoFileChanges),
                color: _t.inkPrimary,
              ),
              const SizedBox(height: BistreSpacing.s4),
              InkText.caption(
                _l.t(L10nKey.rewindNoFileChangesHint),
                color: _t.inkMuted,
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      ),
    };
    return bistrePanel(
      _t.bgCanvas,
      radius: BistreRadius.card,
      border: _t.borderHairline,
      padding: BistreSpacing.xy(12, 12),
      child: _phase == _PreviewPhase.ready
          ? KeyedSubtree(
              key: const ValueKey('rewind_diff_pane'),
              child: content,
            )
          : ScrollEdgeFade.singleChild(
              key: const ValueKey('rewind_diff_pane'),
              fadeColor: _t.bgCanvas,
              child: content,
            ),
    );
  }

  Widget _buildActionBar(bool blocked, EngineRewindPreview? ready) {
    final files = ready?.files ?? const <EngineRewindFilePreview>[];
    final canAct =
        !blocked &&
        !_submitting &&
        ready != null &&
        (_isCheckpointMode || _selectedTurnId != null);
    Widget act(
      EngineRewindMode m,
      String k,
      L10nKey l, [
      bool p = false,
      bool on = true,
    ]) =>
        _btn(l, canAct && on ? () => unawaited(_confirm(m)) : null, k: k, p: p);

    return bistreColumn(
      [
        if (_submitting)
          _progress(
            L10nKey.rewindSubmitting,
            'rewind_submitting_indicator',
            compact: true,
          ),
        bistreWrap(
          _isCheckpointMode
              ? [
                  _btn(L10nKey.shellClose, widget.onClose),
                  act(
                    EngineRewindMode.codeOnly,
                    'rewind_confirm_code_only',
                    L10nKey.rewindRestoreCode,
                    true,
                  ),
                ]
              : [
                  act(
                    EngineRewindMode.conversationOnly,
                    'rewind_action_conversation_only',
                    L10nKey.rewindRestoreConversation,
                  ),
                  act(
                    EngineRewindMode.codeOnly,
                    'rewind_action_code_only',
                    L10nKey.rewindRestoreCode,
                    false,
                    files.isNotEmpty,
                  ),
                  act(
                    EngineRewindMode.codeAndConversation,
                    'rewind_action_both',
                    L10nKey.rewindRestoreBoth,
                    true,
                  ),
                ],
          spacing: 8,
          alignment: WrapAlignment.end,
        ),
      ],
      spacing: 8,
      max: true,
    );
  }
}
