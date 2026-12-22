import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/motion/scroll_edge_fade.dart';
import '../../design/overlays/overlay_focus_trap.dart';
import '../../design/primitives/bistre_live_status.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../shell/controller/folio_controller.dart';
import '../shell/controller/folio_controller_base.dart';
import 'subagent_live_drawer_parts.dart';
import 'subagent_models.dart';

/// Interactive Live Subagent Drawer (`4A-3`):
/// - Two-stage bounded transcript (`listSubagentTranscript(mode: 'index')` -> targeted `slice`)
/// - Live streaming thinking/output + `You` vs `Orchestrator` attribution badges
/// - 1-click `Stop` / `Continue` and Direct Subagent Composer (IME composing safe)
/// - WCAG 2.2 AA (`BistreOverlayFocusTrap` + `AnchoredPopoverRegistry`, TalkBack barrier,
///   `ScrollEdgeFade`, `DisclosureReveal`, UAX #9 FSI/LRI isolation).
class SubagentLiveDrawer extends StatefulWidget {
  const SubagentLiveDrawer({
    super.key,
    required this.controller,
    required this.run,
    required this.onClose,
    this.onOpenConflict,
  });

  final FolioController controller;
  final EngineAgentRun run;
  final VoidCallback onClose;
  final VoidCallback? onOpenConflict;

  @override
  State<SubagentLiveDrawer> createState() => _SubagentLiveDrawerState();
}

class _SubagentLiveDrawerState extends State<SubagentLiveDrawer> {
  static const Duration _reloadThrottle = Duration(milliseconds: 80);

  final ScrollController _scroll = ScrollController();
  final TextEditingController _inputCtrl = TextEditingController();
  final FocusNode _inputFocus = FocusNode(debugLabel: 'subagent_composer');

  var _indexRows = const <EngineSubagentTranscriptIndexRow>[];
  final _loadedSlices = <int, List<EngineSubagentTranscriptEntry>>{};
  final _expandedSteps = <int>{}, _loadingSteps = <int>{};
  bool _loadingIndex = true, _sendingControl = false;
  bool _indexInFlight = false, _indexReloadPending = false;
  int _indexRequestSeq = 0;
  Timer? _reloadThrottleTimer;
  Object? _lastRunSnapshot;
  String? _statusNote;

  String get _subRunId => resolveSubRunId(widget.run);

  EngineAgentRun get _liveRun =>
      widget.controller.agentRuns
          .where((r) => r.id == widget.run.id || r.subRunId == _subRunId)
          .firstOrNull ??
      widget.run;

  Object _snapshotRun(EngineAgentRun run) => (
    run.status,
    run.heldBy,
    run.partialThinkingBuffer,
    run.partialTextBuffer,
    run.isConflictPreserved,
  );

  @override
  void initState() {
    super.initState();
    _lastRunSnapshot = _snapshotRun(_liveRun);
    widget.controller.subagentTranscriptRevision.addListener(
      _onTranscriptRevision,
    );
    widget.controller.session.addListener(_onSessionChanged);
    unawaited(_loadIndex());
  }

  @override
  void dispose() {
    _reloadThrottleTimer?.cancel();
    widget.controller.subagentTranscriptRevision.removeListener(
      _onTranscriptRevision,
    );
    widget.controller.session.removeListener(_onSessionChanged);
    _scroll.dispose();
    _inputCtrl.dispose();
    _inputFocus.dispose();
    super.dispose();
  }

  void _onTranscriptRevision() {
    if (!mounted) return;
    final id = widget.controller.subagentTranscriptRevision.value.subRunId;
    if (id != null && id != _subRunId) return;
    if (_indexInFlight) {
      _indexReloadPending = true;
    } else if (!(_reloadThrottleTimer?.isActive ?? false)) {
      unawaited(_loadIndex(quiet: true));
    }
  }

  void _setErrorNote(Object error, [VoidCallback? before]) {
    if (!mounted) return;
    setState(() {
      before?.call();
      _statusNote = FolioControllerBase.extractDiagKey(error);
    });
  }

  void _onSessionChanged() {
    if (!mounted) return;
    final next = _snapshotRun(_liveRun);
    if (next == _lastRunSnapshot) return;
    _lastRunSnapshot = next;
    setState(() {});
  }

  Future<void> _loadIndex({bool quiet = false, bool force = false}) async {
    if (!force && _indexInFlight) {
      _indexReloadPending = true;
      return;
    }
    _reloadThrottleTimer?.cancel();
    _reloadThrottleTimer = null;
    _indexInFlight = true;
    _indexReloadPending = false;
    final seq = ++_indexRequestSeq;
    if (!quiet && mounted) setState(() => _loadingIndex = true);
    try {
      final slice = await widget.controller.gateway.listSubagentTranscript(
        subRunId: _subRunId,
      );
      if (!mounted || seq != _indexRequestSeq) return;
      setState(() {
        _indexRows = slice.indexRows;
        _loadingIndex = false;
      });
    } catch (e) {
      if (!mounted || seq != _indexRequestSeq) return;
      _setErrorNote(e, () => _loadingIndex = false);
    } finally {
      if (seq == _indexRequestSeq) {
        _indexInFlight = false;
        if (mounted && _indexReloadPending) {
          _indexReloadPending = false;
          _reloadThrottleTimer = Timer(_reloadThrottle, () {
            if (mounted) unawaited(_loadIndex(quiet: true));
          });
        }
      }
    }
  }

  Future<void> _toggleStep(int step) async {
    if (_expandedSteps.contains(step)) {
      setState(() => _expandedSteps.remove(step));
      return;
    }
    setState(() => _expandedSteps.add(step));
    if (_loadedSlices.containsKey(step) || _loadingSteps.contains(step)) return;
    setState(() => _loadingSteps.add(step));
    try {
      final slice = await widget.controller.gateway.listSubagentTranscript(
        subRunId: _subRunId,
        mode: 'slice',
        stepRange: (step, step),
        maxChars: 2400,
      );
      if (!mounted) return;
      setState(() {
        _loadedSlices[step] = slice.entries;
        _loadingSteps.remove(step);
      });
    } catch (e) {
      _setErrorNote(e, () => _loadingSteps.remove(step));
    }
  }

  Future<void> _sendControl(
    String action, {
    String? message,
    bool interrupt = false,
  }) async {
    if (_sendingControl) return;
    setState(() {
      _sendingControl = true;
      _statusNote = null;
    });
    try {
      final res = await widget.controller.gateway.controlSubagent(
        EngineSubagentControlRequest(
          subRunId: _subRunId,
          action: action,
          message: message,
          interrupt: interrupt,
        ),
      );
      if (!mounted) return;
      if (message != null && res.ok) _inputCtrl.clear();
      setState(() {
        _statusNote = res.message.isNotEmpty ? res.message : null;
      });
      await widget.controller.refreshAgentRuns();
      await _loadIndex(quiet: true, force: true);
    } catch (e) {
      _setErrorNote(e);
    } finally {
      if (mounted) setState(() => _sendingControl = false);
    }
  }

  void _submitComposer({bool interrupt = false}) {
    final text = _inputCtrl.text.trim();
    if (text.isEmpty || _sendingControl) return;
    final active = _liveRun.isActive;
    unawaited(
      _sendControl(
        active ? 'steer' : 'continue',
        message: text,
        interrupt: active && interrupt,
      ),
    );
  }

  KeyEventResult _handleInputKey(FocusNode _, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final composing = _inputCtrl.value.composing;
    if (composing.isValid && !composing.isCollapsed) {
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.enter &&
        !HardwareKeyboard.instance.isShiftPressed) {
      _submitComposer();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final run = _liveRun;
    final note = _statusNote?.trim() ?? '';
    final statusAnnouncement = note.isNotEmpty
        ? note
        : _indexRows.isEmpty && !_loadingIndex
        ? l10n.t(L10nKey.subagentDrawerEmptySteps)
        : '';

    return modalRouteSemantics(
      child: Stack(
        children: [
          subagentOverlayScrim(
            theme,
            closeLabel: l10n.t(L10nKey.subagentDrawerClose),
            onClose: widget.onClose,
          ),
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: BistreOverlayFocusTrap(
              debugLabel: 'subagent_live_drawer',
              registerInPopoverRegistry: true,
              onDismiss: widget.onClose,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 460),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: theme.bgElevated,
                    border: BorderDirectional(
                      start: BorderSide(color: theme.borderControl),
                    ),
                  ),
                  child: SafeArea(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        BistreLiveStatus.announcer(
                          announcement: statusAnnouncement,
                        ),
                        SubagentDrawerHeader(
                          run: run,
                          sendingControl: _sendingControl,
                          onControl: _sendControl,
                          onClose: widget.onClose,
                          onOpenConflict: widget.onOpenConflict,
                        ),
                        const FolioDivider(),
                        Expanded(child: _buildTranscriptBody(theme, l10n, run)),
                        const FolioDivider(),
                        SubagentDirectComposer(
                          run: run,
                          controller: _inputCtrl,
                          focusNode: _inputFocus,
                          sendingControl: _sendingControl,
                          onKeyEvent: _handleInputKey,
                          onSubmit: _submitComposer,
                        ),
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

  Widget _buildTranscriptBody(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineAgentRun run,
  ) {
    final leading = <Widget>[
      if (run.partialThinkingBuffer.isNotEmpty)
        BistreSpacing.only(b: 8).pad(
          InkText.caption(run.partialThinkingBuffer, color: theme.inkMuted),
        ),
      if (run.partialTextBuffer.isNotEmpty)
        BistreSpacing.only(
          b: 10,
        ).pad(InkText.compact(run.partialTextBuffer, color: theme.inkPrimary)),
    ];
    final showEmpty = _indexRows.isEmpty && !_loadingIndex;
    final midCount = showEmpty ? 1 : _indexRows.length;
    final note = _statusNote;
    return ScrollEdgeFade(
      fadeColor: theme.bgElevated,
      child: ListView.builder(
        controller: _scroll,
        padding: const EdgeInsetsDirectional.all(14),
        itemCount: leading.length + midCount + (note != null ? 1 : 0),
        itemBuilder: (_, index) {
          if (index < leading.length) return leading[index];
          final rowIdx = index - leading.length;
          if (showEmpty && rowIdx == 0) {
            return InkText.compact(
              l10n.t(L10nKey.subagentDrawerEmptySteps),
              color: theme.inkMuted,
            );
          }
          if (!showEmpty && rowIdx < _indexRows.length) {
            final row = _indexRows[rowIdx];
            return SubagentStepRow(
              row: row,
              open: _expandedSteps.contains(row.step),
              entries: _loadedSlices[row.step],
              onToggle: () => unawaited(_toggleStep(row.step)),
            );
          }
          return BistreSpacing.only(t: 8)
              .pad(InkText.caption(note!, color: theme.inkSecondary));
        },
      ),
    );
  }
}
