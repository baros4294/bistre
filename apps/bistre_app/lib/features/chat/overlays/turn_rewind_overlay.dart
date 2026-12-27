import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'diff_review_workbench.dart';
import 'turn_rewind_cards.dart';
import 'turn_rewind_counts.dart';

export 'turn_rewind_cards.dart' show EmptyComposerEscapeTracker;
export 'turn_rewind_counts.dart'
    show
        debugRewindPrecomputeCount,
        debugRewindPreviewCount,
        precomputeTurnFileCounts;

enum _PreviewPhase { loading, ready, error }

/// Unified borderless turn rewind and single-checkpoint diff workbench.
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
  String? _selectedTurnId, _selectedFilePath;
  EngineRewindMode _selectedMode = EngineRewindMode.codeAndConversation;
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
    final v = c.visibleBranchNodes, p = c.checkpoints;
    return (v, v.length, p, p.length);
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
      final files = r?.files ?? const <EngineRewindFilePreview>[];
      if (files.isEmpty) {
        _selectedFilePath = null;
        if (_selectedMode == EngineRewindMode.codeOnly) {
          _selectedMode = EngineRewindMode.codeAndConversation;
        }
      } else if (_selectedFilePath == null ||
          !files.any((f) => f.filePath == _selectedFilePath)) {
        _selectedFilePath = files.first.filePath;
      }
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

  (L10nKey, Color) _actionStyle(EngineRewindFileAction a) => switch (a) {
    EngineRewindFileAction.restore => (
      L10nKey.rewindActionRestore,
      _t.accentBrass,
    ),
    EngineRewindFileAction.delete => (L10nKey.rewindActionDelete, _t.statusErr),
    EngineRewindFileAction.recreate => (
      L10nKey.rewindActionRecreate,
      _t.statusOk,
    ),
  };

  @override
  Widget build(BuildContext context) {
    _t = BistreTheme.of(context);
    _l = BistreLocalizations.of(context);
    final turns = _ensureTurnCache();
    final ready = _readyPreview;
    final blocked = _ctrl.isStreaming || (ready?.activeRunBlocking ?? false);
    final files = ready?.files ?? const <EngineRewindFilePreview>[];
    final items = <DiffReviewFileItem>[
      for (final f in files)
        DiffReviewFileItem(
          path: f.filePath,
          diffText: f.diffText,
          callId: 'rewind:${f.filePath}',
          badgeLabel: _l.t(_actionStyle(f.action).$1),
          badgeColor: _actionStyle(f.action).$2,
          hasConflict: f.hasExternalConflict,
          isBinary: f.isBinary,
        ),
    ];
    final selectedPreview = files.isEmpty
        ? null
        : files.firstWhere(
            (f) => f.filePath == _selectedFilePath,
            orElse: () => files.first,
          );
    final singleTurn = !_isCheckpointMode && turns.length == 1;

    return DiffReviewWorkbench(
      modalKey: const ValueKey<String>('turn_rewind_modal'),
      diffPaneKey: const ValueKey<String>('rewind_diff_pane'),
      fileRailKey: const ValueKey<String>('rewind_file_rail'),
      searchFieldKey: const ValueKey<String>('rewind_file_search'),
      debugLabel: 'turn_rewind',
      icon: BistreUiIcon.rewind,
      title: _l.t(
        _isCheckpointMode ? L10nKey.rewindCheckpointTitle : L10nKey.rewindTitle,
      ),
      closeLabel: _l.t(L10nKey.shellClose),
      onClose: widget.onClose,
      reduceMotionOverride: _ctrl.reduceMotionOverride,
      liveAnnouncement: _statusAnnouncement(blocked, files.length),
      headerMeta: singleTurn
          ? _buildCollapsedTurnPill(turns.first, ready)
          : null,
      railHeader: !_isCheckpointMode && turns.length > 1
          ? _buildTurnList(turns, ready)
          : null,
      files: items,
      selectedFilePath: selectedPreview?.filePath,
      onSelectFile: (p) => setState(() => _selectedFilePath = p),
      stageBanner: _buildStageBanner(blocked, selectedPreview),
      stageOverlay: files.isEmpty
          ? _buildEmptyOrStatusStage(
              emptyTurns: !_isCheckpointMode && turns.isEmpty,
            )
          : null,
      stageFooterBanner: _executeError == null
          ? null
          : buildRewindErrorBanner(
              _t,
              _l,
              _ctrl,
              'execute',
              _executeError!,
              L10nKey.rewindExecuteError,
              targetTag: _targetTag,
              onRetry: _submitting || _lastExecuteMode == null
                  ? null
                  : () => unawaited(_confirm(_lastExecuteMode!)),
              onDismiss: () => setState(() => _executeError = null),
            ),
      submittingBar: _submitting
          ? _progress(
              L10nKey.rewindSubmitting,
              'rewind_submitting_indicator',
              compact: true,
            )
          : null,
      footer: _buildFooter(blocked, ready, turns),
    );
  }

  Widget _buildCollapsedTurnPill(
    RewindTurnEntry entry,
    EngineRewindPreview? ready,
  ) {
    final count = ready?.files.length ?? entry.fileCount;
    final filesLabel = count > 0
        ? _l.t(L10nKey.rewindFilesCount, {'count': '$count'})
        : null;
    return BistreInteractive(
      key: const ValueKey<String>('rewind_collapsed_turn_pill'),
      onTap: () {},
      selected: true,
      semanticsLabel: joinSemanticsLabel(entry.summary, filesLabel),
      builder: (_, _, _) => ExcludeSemantics(
        child: bistreRow([
          bistreDot(_t.accentBrass, 6),
          InkText.caption(
            entry.summary,
            color: _t.inkSecondary,
            singleLine: true,
          ).constrain(maxWidth: 280).flexible,
          if (filesLabel != null) ...[
            InkText.caption('\u00B7', color: _t.inkMuted),
            InkText.caption(
              filesLabel,
              color: _t.accentBrass,
              fontWeight: FontWeight.w600,
              tabularFigures: true,
            ),
          ],
        ], spacing: 6),
      ),
    );
  }

  KeyEventResult _handleTurnRailKey(
    List<RewindTurnEntry> turns,
    KeyEvent event,
  ) {
    if (_submitting || turns.isEmpty) return KeyEventResult.ignored;
    final cur = turns.indexWhere((e) => e.turn.id == _selectedTurnId);
    final next = BistreListboxStep.nextIndex(
      event,
      currentIndex: cur < 0 ? 0 : cur,
      itemCount: turns.length,
      allowHomeEnd: true,
    );
    if (next == null) return KeyEventResult.ignored;
    final id = turns[next].turn.id;
    setState(() => _selectedTurnId = id);
    unawaited(_loadPreview(EngineRewindTarget.turn(id)));
    return KeyEventResult.handled;
  }

  Widget _buildTurnList(
    List<RewindTurnEntry> turns,
    EngineRewindPreview? ready,
  ) => Focus(
    canRequestFocus: false,
    skipTraversal: true,
    onKeyEvent: (_, event) => _handleTurnRailKey(turns, event),
    child: bistreColumn([
      BistreSpacing.steb(12, 10, 12, 4).pad(
        InkText(
          _l.t(L10nKey.rewindTurnsHeading),
          role: InkTextRole.sectionEyebrow,
          color: _t.inkMuted,
          isHeader: true,
        ),
      ),
      ScrollEdgeFade(
        key: const ValueKey<String>('rewind_turn_rail'),
        fadeColor: _t.bgSurface,
        child: ListView.builder(
          padding: BistreSpacing.xy(8, 2),
          itemCount: turns.length,
          itemBuilder: (_, idx) {
            final e = turns[idx], id = e.turn.id;
            final selected = _selectedTurnId == id;
            final count = selected && ready != null
                ? ready.files.length
                : e.fileCount;
            final filesLabel = count > 0
                ? _l.t(L10nKey.rewindFilesCount, {'count': '$count'})
                : null;
            final accent = selected ? _t.accentBrass : _t.inkMuted;
            return BistreInteractive(
              onTap: _submitting
                  ? null
                  : () {
                      setState(() => _selectedTurnId = id);
                      unawaited(_loadPreview(EngineRewindTarget.turn(id)));
                    },
              semanticsLabel: joinSemanticsLabel(e.summary, filesLabel),
              selected: selected,
              builder: (_, hov, _) => DecoratedBox(
                decoration: BoxDecoration(
                  color: selected
                      ? BistreHsv.blendOver(
                          _t.accentWax.withValues(
                            alpha: _t.isDark ? 0.16 : 0.09,
                          ),
                          _t.bgSurface,
                        )
                      : (hov ? _t.hoverTint : null),
                  borderRadius: BistreRadius.card,
                  border: selected
                      ? Border.all(
                          color: _t.reducedEffects
                              ? _t.accentBrass
                              : _t.accentWax.withValues(
                                  alpha: _t.isDark ? 0.28 : 0.20,
                                ),
                        )
                      : null,
                ),
                child: BistreSpacing.xy(10, 7).pad(
                  bistreRow(
                    [
                      if (selected)
                        DecoratedBox(
                          decoration: BoxDecoration(
                            color: _t.accentWax,
                            borderRadius: BistreRadius.full,
                          ),
                          child: const SizedBox(
                            width: kRubricMarkWidth,
                            height: 14,
                          ),
                        ),
                      InkText.compact(
                        e.summary,
                        color: selected ? _t.inkPrimary : _t.inkSecondary,
                        fontWeight: selected ? FontWeight.w600 : null,
                        singleLine: true,
                      ).exp,
                      if (filesLabel != null)
                        InkText.caption(
                          filesLabel,
                          color: accent,
                          tabularFigures: true,
                        ),
                    ],
                    spacing: 6,
                    max: true,
                  ),
                ),
              ),
            );
          },
        ),
      ).exp,
    ], max: true),
  );

  Widget? _buildStageBanner(bool blocked, EngineRewindFilePreview? selected) {
    final showConflict = selected != null && selected.hasExternalConflict;
    if (!blocked && !showConflict) return null;
    return bistreColumn([
      if (blocked)
        ColoredBox(
          color: BistreHsv.blendOver(
            _t.statusErr.withValues(alpha: _t.isDark ? 0.14 : 0.08),
            _t.bgCanvas,
          ),
          child: BistreSpacing.xy(14, 8).pad(
            bistreRow(
              [
                InkText.compact(
                  _l.t(L10nKey.rewindActiveRunWarning),
                  color: _t.statusErr,
                ).exp,
                EngravedButton(
                  label: _l.t(L10nKey.toolStop),
                  compact: true,
                  onPressed: () => unawaited(
                    _ctrl.composerDraftController.cancelStreaming(),
                  ),
                ),
              ],
              spacing: 8,
              max: true,
            ),
          ),
        ),
      if (blocked && showConflict) const FolioDivider(),
      if (showConflict)
        buildRewindConflictBar(
          _t,
          _l,
          overwrite: _overwriteConflicts.contains(selected.filePath),
          onToggle: (add) => setState(
            () => (add ? _overwriteConflicts.add : _overwriteConflicts.remove)(
              selected.filePath,
            ),
          ),
        ),
    ]);
  }

  Widget _buildEmptyOrStatusStage({required bool emptyTurns}) =>
      switch (_phase) {
        _PreviewPhase.loading => Center(
          child: BistreSpacing.xy(24, 24).pad(
            _progress(
              L10nKey.rewindPreviewLoading,
              'rewind_preview_loading',
            ).constrain(maxWidth: 360, minHeight: 72),
          ),
        ),
        _PreviewPhase.error => BistreSpacing.xy(16, 16).pad(
          buildRewindErrorBanner(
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
        ),
        _PreviewPhase.ready => Center(
          child: BistreSpacing.xy(BistreSpacing.s16, BistreSpacing.s24).pad(
            Column(
              key: const ValueKey<String>('rewind_empty_preview_state'),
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
                  _l.t(
                    emptyTurns
                        ? L10nKey.rewindEmptyTurns
                        : L10nKey.rewindNoFileChanges,
                  ),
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

  Widget _buildFooter(
    bool blocked,
    EngineRewindPreview? ready,
    List<RewindTurnEntry> turns,
  ) {
    final files = ready?.files ?? const <EngineRewindFilePreview>[];
    final canAct =
        !blocked &&
        !_submitting &&
        ready != null &&
        (_isCheckpointMode || _selectedTurnId != null);
    if (_isCheckpointMode) {
      return bistreWrap(
        [
          EngravedButton(
            label: _l.t(L10nKey.shellClose),
            compact: true,
            onPressed: widget.onClose,
          ),
          EngravedButton(
            key: const ValueKey<String>('rewind_confirm_code_only'),
            label: _l.t(L10nKey.rewindRestoreCode),
            compact: true,
            primary: true,
            onPressed: canAct
                ? () => unawaited(_confirm(EngineRewindMode.codeOnly))
                : null,
          ),
        ],
        spacing: 8,
        alignment: WrapAlignment.end,
      );
    }
    final selIdx = turns.indexWhere((e) => e.turn.id == _selectedTurnId);
    final turnsAffected = selIdx >= 0 ? selIdx + 1 : 0;
    final conflictCount = files.where((f) => f.hasExternalConflict).length;
    final overwriteCount = files
        .where(
          (f) =>
              f.hasExternalConflict && _overwriteConflicts.contains(f.filePath),
        )
        .length;
    return buildRewindBlastRadiusFooter(
      _t,
      _l,
      selectedMode: _selectedMode,
      onSelectMode: (m) => setState(() => _selectedMode = m),
      turnsAffected: turnsAffected,
      filesAffected: files.length,
      conflictCount: conflictCount,
      overwriteCount: overwriteCount,
      hasFiles: files.isNotEmpty,
      canAct:
          canAct &&
          (_selectedMode != EngineRewindMode.codeOnly || files.isNotEmpty),
      onConfirm: () => unawaited(_confirm(_selectedMode)),
    );
  }
}
