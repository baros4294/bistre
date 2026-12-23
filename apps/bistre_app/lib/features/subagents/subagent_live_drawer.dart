import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/motion/bistre_motion_widgets.dart';
import '../../design/motion/scroll_edge_fade.dart';
import '../../design/primitives/folio_async_panel.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../shell/controller/folio_controller.dart';
import 'subagent_live_drawer_parts.dart';
import 'subagent_overlay_coordinator.dart'
    show effectiveSubRunId, subagentControlMessageKey, subagentDiagKey;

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

  final _scroll = ScrollController();
  final _inputCtrl = TextEditingController();
  final _inputFocus = FocusNode(debugLabel: 'subagent_composer');

  AsyncPanelState<List<EngineSubagentTranscriptIndexRow>> _indexState =
      const AsyncPanelState.loading();
  final _loadedSlices = <int, List<EngineSubagentTranscriptEntry>>{};
  final Set<int> _expandedSteps = {};
  final Set<int> _loadingSteps = {};
  final Map<int, String> _stepErrors = {};
  bool _sendingControl = false;
  bool _indexInFlight = false, _indexReloadPending = false;
  int _indexRequestSeq = 0;
  Timer? _reloadThrottleTimer;
  Object? _lastRunSnapshot;
  L10nKey? _statusNoteKey;
  String? _controlErrorKey;

  String get _subRunId => effectiveSubRunId(widget.run);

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
    final ctrl = widget.controller;
    ctrl.subagentTranscriptRevision.addListener(_onTranscriptRevision);
    ctrl.session.addListener(_onSessionChanged);
    unawaited(_loadIndex());
  }

  @override
  void dispose() {
    _reloadThrottleTimer?.cancel();
    final ctrl = widget.controller;
    ctrl.subagentTranscriptRevision.removeListener(_onTranscriptRevision);
    ctrl.session.removeListener(_onSessionChanged);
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

  void _onSessionChanged() {
    if (!mounted) return;
    final next = _snapshotRun(_liveRun);
    if (next == _lastRunSnapshot) return;
    _lastRunSnapshot = next;
    setState(() {});
  }

  void _finishIndexRequest(int seq) {
    if (seq != _indexRequestSeq) return;
    _indexInFlight = false;
    if (!mounted || !_indexReloadPending) return;
    _indexReloadPending = false;
    _reloadThrottleTimer = Timer(_reloadThrottle, () {
      if (mounted) unawaited(_loadIndex(quiet: true));
    });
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
    if (!quiet && mounted && _indexState.dataOrNull == null) {
      setState(() => _indexState = const AsyncPanelState.loading());
    }
    try {
      final slice = await widget.controller.gateway.listSubagentTranscript(
        subRunId: _subRunId,
      );
      if (!mounted || seq != _indexRequestSeq) return;
      setState(() {
        _indexState = slice.indexRows.isEmpty
            ? const AsyncPanelState.empty()
            : AsyncPanelState.ready(slice.indexRows);
      });
    } catch (e) {
      if (!mounted || seq != _indexRequestSeq) return;
      final diagKey = subagentDiagKey(e).key;
      if (!quiet || _indexState.dataOrNull == null) {
        setState(
          () => _indexState = AsyncPanelState.error(e, message: diagKey),
        );
      }
    } finally {
      _finishIndexRequest(seq);
    }
  }

  Future<void> _toggleStep(int step) async {
    if (_expandedSteps.remove(step)) {
      setState(() {});
      return;
    }
    setState(() => _expandedSteps.add(step));
    if (_loadedSlices.containsKey(step) || _loadingSteps.contains(step)) return;
    await _loadStepSlice(step);
  }

  Future<void> _loadStepSlice(int step) async {
    if (_loadingSteps.contains(step)) return;
    setState(() {
      _loadingSteps.add(step);
      _stepErrors.remove(step);
    });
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
      if (!mounted) return;
      setState(() {
        _loadingSteps.remove(step);
        _stepErrors[step] = subagentDiagKey(e).key;
      });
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
      _controlErrorKey = null;
      _statusNoteKey = null;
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
      final msg = res.message.trim();
      if (res.ok && message != null) _inputCtrl.clear();
      setState(() {
        if (res.ok) {
          _statusNoteKey = msg.isNotEmpty
              ? subagentControlMessageKey(msg)
              : null;
        } else {
          _controlErrorKey = msg.isNotEmpty
              ? (L10nKey.byKey[msg]?.key ?? subagentControlMessageKey(msg).key)
              : L10nKey.asyncPanelLoadFailed.key;
        }
      });
      await widget.controller.refreshAgentRuns();
      await _loadIndex(quiet: true, force: true);
    } catch (e) {
      if (!mounted) return;
      setState(() => _controlErrorKey = subagentDiagKey(e).key);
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

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final run = _liveRun;

    return FolioModalBackdrop(
      debugLabel: 'subagent_live_drawer',
      registerInPopoverRegistry: true,
      alignment: AlignmentDirectional.centerEnd,
      duration: BistreMotion.travelling,
      slideBeginOffset: const Offset(1, 0),
      onDismiss: widget.onClose,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        excludeFromSemantics: true,
        onTap: () {},
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: theme.bgElevated,
            border: BorderDirectional(
              start: BorderSide(color: theme.borderControl),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              buildSubagentDrawerHeader(
                theme,
                l10n,
                run: run,
                sendingControl: _sendingControl,
                onControl: _sendControl,
                onClose: widget.onClose,
                onOpenConflict: widget.onOpenConflict,
              ),
              const FolioDivider(),
              _buildTranscriptBody(theme, l10n, run).exp,
              if (_statusNoteKey case final noteKey?)
                BistreSpacing.xy(14, 6).pad(
                  InkText.caption(
                    l10n.tRawKey(noteKey.key),
                    color: theme.inkSecondary,
                  ),
                ),
              if (_controlErrorKey case final err? when err.isNotEmpty)
                BistreSpacing.xy(12, 8).pad(
                  SubagentInlineErrorBanner(
                    message: l10n.tRawKey(err),
                    onDismiss: () => setState(() => _controlErrorKey = null),
                  ),
                ),
              const FolioDivider(),
              SubagentDirectComposer(
                run: run,
                controller: _inputCtrl,
                focusNode: _inputFocus,
                sendingControl: _sendingControl,
                onSubmit: _submitComposer,
              ),
            ],
          ),
        ).constrain(maxWidth: 460),
      ),
    );
  }

  AsyncPanelState<List<EngineSubagentTranscriptIndexRow>> _localizedIndexState(
    BistreLocalizationController l10n,
  ) => switch (_indexState) {
    AsyncPanelError(:final error, :final message) => AsyncPanelState.error(
      error,
      message: message == null ? null : l10n.tRawKey(message),
    ),
    final state => state,
  };

  Widget _buildTranscriptBody(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineAgentRun run,
  ) {
    final panel = FolioAsyncPanel(
      state: _localizedIndexState(l10n),
      onRetry: () => unawaited(_loadIndex()),
      emptyBuilder: (_) => const EdgeInsetsDirectional.all(14).pad(
        InkText.compact(
          l10n.t(L10nKey.subagentDrawerEmptySteps),
          color: theme.inkMuted,
        ),
      ),
      builder: (_, rows) => ScrollEdgeFade(
        fadeColor: theme.bgElevated,
        child: ListView.builder(
          controller: _scroll,
          padding: const EdgeInsetsDirectional.all(14),
          itemCount: rows.length,
          itemBuilder: (_, index) {
            final row = rows[index];
            final stepErr = _stepErrors[row.step];
            return SubagentStepRow(
              row: row,
              open: _expandedSteps.contains(row.step),
              loading: _loadingSteps.contains(row.step),
              errorMessage: stepErr == null ? null : l10n.tRawKey(stepErr),
              entries: _loadedSlices[row.step],
              onToggle: () => unawaited(_toggleStep(row.step)),
              onRetry: () => unawaited(_loadStepSlice(row.step)),
            );
          },
        ),
      ).exp,
    );
    final thinking = run.partialThinkingBuffer;
    final text = run.partialTextBuffer;
    if (thinking.isEmpty && text.isEmpty) return panel;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (thinking.isNotEmpty)
          BistreSpacing.only(
            s: 14,
            t: 14,
            e: 14,
          ).pad(InkText.caption(thinking, color: theme.inkMuted)),
        if (text.isNotEmpty)
          BistreSpacing.only(
            s: 14,
            t: 8,
            e: 14,
          ).pad(InkText.compact(text, color: theme.inkPrimary)),
        panel.exp,
      ],
    );
  }
}
