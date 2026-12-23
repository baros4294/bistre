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
import '../timeline/tool_timeline_view.dart';
import 'turn_rewind_counts.dart';

export 'turn_rewind_counts.dart'
    show
        debugRewindPrecomputeCount,
        debugRewindPreviewCount,
        precomputeTurnFileCounts;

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

  String? _selectedTurnId;
  EngineRewindPreview? _preview;
  bool _loading = false, _submitting = false, _lastStreaming = false;
  int _requestSeq = 0;
  final _overwriteConflicts = <String>{};
  Object? _cacheKey;
  List<RewindTurnEntry> _cachedTurns = const [];

  bool get _isCheckpointMode => widget.checkpointId?.isNotEmpty ?? false;

  Object _currentKey(FolioController c) {
    final a = c.allThreadNodes, v = c.visibleBranchNodes, p = c.checkpoints;
    return (a, a.length, v, v.length, p, p.length);
  }

  List<RewindTurnEntry> _ensureTurnCache() {
    if (_isCheckpointMode) return const [];
    final c = widget.controller, key = _currentKey(c);
    if (key == _cacheKey) return _cachedTurns;
    _cacheKey = key;
    return _cachedTurns = buildRewindTurnEntries(
      c.allThreadNodes,
      c.visibleBranchNodes,
      c.checkpoints,
    );
  }

  void _onControllerChanged() {
    if (!mounted) return;
    final c = widget.controller;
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
      add
          ? n.addListener(_onControllerChanged)
          : n.removeListener(_onControllerChanged);
    }
  }

  @override
  void initState() {
    super.initState();
    _lastStreaming = widget.controller.isStreaming;
    _bind(widget.controller, true);
    final turns = _ensureTurnCache();
    if (!_isCheckpointMode) _selectedTurnId = turns.firstOrNull?.turn.id;
    if (_target case final t?) unawaited(_loadPreview(t));
  }

  @override
  void didUpdateWidget(covariant TurnRewindOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      _bind(oldWidget.controller, false);
      _bind(widget.controller, true);
      _lastStreaming = widget.controller.isStreaming;
    }
    if (oldWidget.controller != widget.controller ||
        oldWidget.checkpointId != widget.checkpointId) {
      _cacheKey = null;
    }
  }

  @override
  void dispose() {
    _bind(widget.controller, false);
    super.dispose();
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
  Widget _body(String s, Color c, {bool ellip = false}) =>
      InkText.compact(s, color: c, singleLine: ellip);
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

  String _statusText(BistreLocalizationController l, bool blocked, int n) {
    final p = _loading
        ? l.t(L10nKey.asyncPanelLoading)
        : n == 0
        ? l.t(L10nKey.rewindNoFileChanges)
        : l.t(L10nKey.rewindFilesCount, {'count': '$n'});
    return blocked ? l.joinMeta([l.t(L10nKey.rewindActiveRunWarning), p]) : p;
  }

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context), l = BistreLocalizations.of(context);
    final ctrl = widget.controller, turns = _ensureTurnCache();
    final blocked = ctrl.isStreaming || (_preview?.activeRunBlocking ?? false);
    final files = _preview?.files ?? const <EngineRewindFilePreview>[];
    final items = buildRewindBodyItems(
      _isCheckpointMode,
      turns,
      _loading,
      files,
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
          BistreLiveStatus.announcer(
            announcement: _statusText(l, blocked, files.length),
          ),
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
          ScrollEdgeFade(
            fadeColor: t.bgElevated,
            child: ListView.builder(
              padding: EdgeInsets.zero,
              itemCount: items.length,
              itemBuilder: (_, idx) => _buildBodyItem(t, l, items[idx]),
            ),
          ).exp,
          _sep,
          _buildActionBar(l, blocked, files),
        ],
      ),
    );
  }

  Widget _buildBodyItem(
    BistreThemeData t,
    BistreLocalizationController l,
    Object item,
  ) => switch (item) {
    RewindBodySlot.turnsHeading => _padB(
      8,
      InkText.label(
        l.t(L10nKey.rewindTurnsHeading),
        color: t.inkSecondary,
        isHeader: true,
      ),
    ),
    RewindBodySlot.emptyTurns => _body(
      l.t(L10nKey.rewindEmptyTurns),
      t.inkMuted,
    ),
    RewindBodySlot.divider => _sep,
    RewindBodySlot.loading => const SizedBox(height: 24),
    RewindBodySlot.noFiles => _body(
      l.t(L10nKey.rewindNoFileChanges),
      t.inkMuted,
    ),
    final RewindTurnEntry entry => _buildTurnRow(t, l, entry),
    final EngineRewindFilePreview file => _buildFileCard(t, l, file),
    _ => const SizedBox.shrink(),
  };

  Widget _buildTurnRow(
    BistreThemeData t,
    BistreLocalizationController l,
    RewindTurnEntry entry,
  ) {
    final turn = entry.turn, sel = _selectedTurnId == turn.id;
    final accent = sel ? t.accentBrass : t.inkMuted;
    return _padB(
      4,
      BistreInteractive(
        onTap: () {
          setState(() => _selectedTurnId = turn.id);
          unawaited(_loadPreview(EngineRewindTarget.turn(turn.id)));
        },
        semanticsLabel: entry.summary,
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
                entry.summary,
                sel ? t.inkPrimary : t.inkSecondary,
                ellip: true,
              ).exp,
              if (entry.fileCount > 0)
                _meta(
                  l.t(L10nKey.rewindFilesCount, {
                    'count': '${entry.fileCount}',
                  }),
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
    final key = switch (file.action) {
      EngineRewindFileAction.restore => L10nKey.rewindActionRestore,
      EngineRewindFileAction.delete => L10nKey.rewindActionDelete,
      EngineRewindFileAction.recreate => L10nKey.rewindActionRecreate,
    };
    final color = switch (file.action) {
      EngineRewindFileAction.restore => t.accentBrass,
      EngineRewindFileAction.delete => t.statusErr,
      EngineRewindFileAction.recreate => t.statusOk,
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
    final ok =
        !blocked &&
        !_loading &&
        !_submitting &&
        (_isCheckpointMode || _selectedTurnId != null);
    Widget act(EngineRewindMode m, {bool p = false, bool on = true}) {
      final k = switch (m) {
        EngineRewindMode.conversationOnly => 'rewind_action_conversation_only',
        EngineRewindMode.codeOnly =>
          _isCheckpointMode
              ? 'rewind_confirm_code_only'
              : 'rewind_action_code_only',
        EngineRewindMode.codeAndConversation => 'rewind_action_both',
      };
      final lbl = switch (m) {
        EngineRewindMode.conversationOnly => L10nKey.rewindRestoreConversation,
        EngineRewindMode.codeOnly => L10nKey.rewindRestoreCode,
        EngineRewindMode.codeAndConversation => L10nKey.rewindRestoreBoth,
      };
      return _btn(
        l.t(lbl),
        ok && on ? () => unawaited(_confirm(m)) : null,
        key: k,
        prim: p,
      );
    }

    return Wrap(
      spacing: 8,
      runSpacing: 8,
      alignment: WrapAlignment.end,
      children: _isCheckpointMode
          ? [
              _btn(l.t(L10nKey.settingsClose), widget.onClose),
              act(EngineRewindMode.codeOnly, p: true),
            ]
          : [
              act(EngineRewindMode.conversationOnly),
              act(EngineRewindMode.codeOnly, on: files.isNotEmpty),
              act(EngineRewindMode.codeAndConversation, p: true),
            ],
    );
  }
}
