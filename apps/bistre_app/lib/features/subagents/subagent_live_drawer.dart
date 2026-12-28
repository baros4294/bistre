import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/motion/bistre_motion_widgets.dart';
import '../../design/motion/scroll_edge_fade.dart';
import '../../design/overlays/hover_hint.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/bistre_live_status.dart';
import '../../design/primitives/folio_async_panel.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../chat/timeline/live_hairline_rule.dart';
import '../shell/controller/folio_controller.dart';
import 'subagent_live_drawer_parts.dart';
import 'subagent_models.dart';

/// Interactive Live Subagent Drawer:
/// - Two-stage bounded transcript (`listSubagentTranscript(mode: 'index')` -> targeted `slice`)
/// - Live streaming thinking/output + `You` vs `Orchestrator` attribution
/// - 1-click `Stop` / `Continue` and IME-safe Direct Subagent Composer
/// - WCAG 2.2 AA (`BistreOverlayFocusTrap` + `AnchoredPopoverRegistry`, TalkBack barrier,
///   `ScrollEdgeFade`, `DisclosureReveal`, UAX #9 FSI/LRI isolation).
class SubagentLiveDrawer extends StatefulWidget {
  const SubagentLiveDrawer({
    super.key,
    required this.controller,
    required this.run,
    required this.onClose,
    this.onOpenConflict,
    this.docked = false,
    this.dockedWidth,
  });

  final FolioController controller;
  final EngineAgentRun run;
  final VoidCallback onClose;
  final ValueChanged<EngineAgentRun>? onOpenConflict;
  final bool docked;
  final double? dockedWidth;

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
  final _expandedSteps = <int>{},
      _loadingSteps = <int>{},
      _seenSteps = <int>{},
      _newlyArrivedSteps = <int>{};
  final Map<int, L10nKey> _stepErrors = {};
  L10nKey? _indexErrorKey;
  bool _sendingControl = false,
      _indexInFlight = false,
      _indexReloadPending = false,
      _initialIndexLoaded = false;
  int _indexRequestSeq = 0;
  Timer? _reloadThrottleTimer;
  Object? _lastRunSnapshot;
  L10nKey? _statusNoteKey;
  L10nKey? _controlErrorKey;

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
    run.hasPendingWorktreeReview,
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
  void didUpdateWidget(covariant SubagentLiveDrawer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (effectiveSubRunId(oldWidget.run) == _subRunId) return;
    _loadedSlices.clear();
    _expandedSteps.clear();
    _loadingSteps.clear();
    _seenSteps.clear();
    _newlyArrivedSteps.clear();
    _initialIndexLoaded = false;
    _stepErrors.clear();
    _indexErrorKey = _statusNoteKey = _controlErrorKey = null;
    _indexState = const AsyncPanelState.loading();
    _lastRunSnapshot = _snapshotRun(_liveRun);
    unawaited(_loadIndex(force: true));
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
    final id = widget.controller.subagentTranscriptRevision.value.subRunId;
    if (!mounted || (id != null && id != _subRunId)) return;
    if (!(_reloadThrottleTimer?.isActive ?? false)) {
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
        _indexErrorKey = null;
        if (!_initialIndexLoaded) {
          _seenSteps.addAll(slice.indexRows.map((r) => r.step));
          _initialIndexLoaded = true;
        } else {
          for (final r in slice.indexRows) {
            if (_seenSteps.add(r.step)) _newlyArrivedSteps.add(r.step);
          }
        }
        _indexState = slice.indexRows.isEmpty
            ? const AsyncPanelState.empty()
            : AsyncPanelState.ready(slice.indexRows);
      });
    } catch (e) {
      if (!mounted || seq != _indexRequestSeq) return;
      if (!quiet || _indexState.dataOrNull == null) {
        final errKey = subagentDiagKey(e);
        setState(() {
          _indexErrorKey = errKey;
          _indexState = AsyncPanelState.error(e);
        });
      }
    } finally {
      _finishIndexRequest(seq);
    }
  }

  Future<void> _toggleStep(int step) async {
    if (_expandedSteps.remove(step)) return setState(() {});
    setState(() => _expandedSteps.add(step));
    if (!_loadedSlices.containsKey(step)) await _loadStepSlice(step);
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
        _stepErrors[step] = subagentDiagKey(e);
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
      _controlErrorKey = _statusNoteKey = null;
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
          _statusNoteKey = msg.isEmpty ? null : subagentControlMessageKey(msg);
        } else {
          _controlErrorKey =
              L10nKey.tryFromKey(msg) ?? L10nKey.asyncPanelLoadFailed;
        }
      });
      await widget.controller.refreshAgentRuns();
      await _loadIndex(quiet: true, force: true);
    } catch (e) {
      if (!mounted) return;
      setState(() => _controlErrorKey = subagentDiagKey(e));
    } finally {
      if (mounted) setState(() => _sendingControl = false);
    }
  }

  void _submitComposer({bool interrupt = false}) {
    final msg = _inputCtrl.text.trim(), a = _liveRun.isActive;
    if (msg.isEmpty || _sendingControl) return;
    unawaited(
      _sendControl(
        a ? 'steer' : 'continue',
        message: msg,
        interrupt: a && interrupt,
      ),
    );
  }

  Widget _buildDrawerPanel(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineAgentRun run,
    String controlError,
  ) => bistreColumn([
    BistreLiveStatus.announcer(announcement: controlError),
    buildSubagentDrawerHeader(
      theme,
      l10n,
      context: context,
      now: widget.controller.now(),
      run: run,
      sendingControl: _sendingControl,
      reduceMotionOverride: widget.controller.reduceMotionOverride,
      onControl: _sendControl,
      onClose: widget.onClose,
      onOpenConflict:
          run.hasPendingWorktreeReview && widget.onOpenConflict != null
          ? () => widget.onOpenConflict!(run)
          : null,
    ),
    LiveHairlineActivityRule(
      active: run.isActive,
      color: subagentStatusColor(theme, run.status),
      reduceMotionOverride: widget.controller.reduceMotionOverride,
    ),
    _buildTranscriptBody(theme, l10n, run).exp,
    if (_statusNoteKey case final k?)
      BistreSpacing.xy(
        16,
        6,
      ).pad(InkText.caption(l10n.t(k), color: theme.inkSecondary)),
    if (controlError.isNotEmpty)
      BistreSpacing.xy(14, 8).pad(
        SubagentInlineErrorBanner(
          message: controlError,
          announce: false,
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
  ], max: true);

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final run = _liveRun;
    final controlError = _controlErrorKey == null
        ? ''
        : l10n.t(_controlErrorKey!);
    final panel = _buildDrawerPanel(context, theme, l10n, run, controlError);
    if (widget.docked) {
      final dockedBody = FocusTraversalGroup(
        child: Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onKeyEvent: (_, event) {
            if (event is KeyDownEvent &&
                event.logicalKey == LogicalKeyboardKey.escape &&
                !isPrimaryFocusImeComposing()) {
              if (HoverHint.dismissActive()) return KeyEventResult.handled;
              widget.onClose();
              return KeyEventResult.handled;
            }
            return KeyEventResult.ignored;
          },
          child: ColoredBox(color: theme.bgElevated, child: panel),
        ),
      );
      final explicitWidth = widget.dockedWidth;
      if (explicitWidth != null) {
        return SizedBox(width: explicitWidth, child: dockedBody);
      }
      final dockedWidth = (MediaQuery.sizeOf(context).width - 32.0).clamp(
        280.0,
        400.0,
      );
      return dockedBody.constrain(maxWidth: dockedWidth);
    }

    return FolioModalBackdrop(
      debugLabel: 'subagent_live_drawer',
      registerInPopoverRegistry: true,
      reduceMotionOverride: widget.controller.reduceMotionOverride,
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
            boxShadow: theme.reducedEffects ? null : theme.floatingShadow,
            border: BorderDirectional(
              start: BorderSide(
                color: theme.reducedEffects
                    ? theme.borderControl
                    : theme.borderHairline,
              ),
            ),
          ),
          child: panel,
        ).constrain(maxWidth: 460),
      ),
    );
  }

  Widget _buildStreamBlock(BistreThemeData t, String th, String tx) =>
      BistreSpacing.steb(16, 12, 16, 12).pad(
        bistreColumn(
          [
            if (th.isNotEmpty)
              DecoratedBox(
                decoration: BoxDecoration(
                  border: BorderDirectional(
                    start: BorderSide(
                      color: t.reducedEffects
                          ? t.borderControl
                          : t.borderHairline,
                      width: 1.5,
                    ),
                  ),
                ),
                child: BistreSpacing.only(s: 10)
                    .pad(InkText.caption(th, color: t.inkMuted)),
              ),
            if (tx.isNotEmpty) InkText.compact(tx, color: t.inkPrimary),
          ],
          spacing: 8,
          start: true,
        ),
      );

  Widget _buildTranscriptBody(
    BistreThemeData t,
    BistreLocalizationController l,
    EngineAgentRun run,
  ) {
    final emptyText = l.t(L10nKey.subagentDrawerEmptySteps);
    final th = run.partialThinkingBuffer, tx = run.partialTextBuffer;
    final hasStream = th.isNotEmpty || tx.isNotEmpty;
    final streamItems = hasStream
        ? <Widget>[_buildStreamBlock(t, th, tx), const FolioDivider()]
        : const <Widget>[];
    final panel = FolioAsyncPanel<List<EngineSubagentTranscriptIndexRow>>(
      state: switch (_indexState) {
        AsyncPanelError(:final error) => AsyncPanelState.error(
          error,
          message: _indexErrorKey == null ? null : l.t(_indexErrorKey!),
        ),
        final s => s,
      },
      onRetry: () => unawaited(_loadIndex()),
      reduceMotionOverride: widget.controller.reduceMotionOverride,
      skeletonVariant: FolioSkeletonVariant.listRows,
      emptyAnnouncement: emptyText,
      emptyBuilder: (_) => FolioEmptyState.compact(
        icon: BistreUiIcon.terminal,
        title: emptyText,
        padding: const EdgeInsetsDirectional.fromSTEB(16, 14, 16, 14),
      ),
      builder: (_, rows) => ScrollEdgeFade(
        fadeColor: t.bgElevated,
        child: ListView.builder(
          controller: _scroll,
          padding: BistreSpacing.only(b: 12),
          itemCount: streamItems.length + rows.length,
          itemBuilder: (_, i) {
            if (i < streamItems.length) return streamItems[i];
            final rowIndex = i - streamItems.length;
            final row = rows[rowIndex], err = _stepErrors[row.step];
            final stepWidget = SubagentStepReveal(
              key: ValueKey<int>(row.step),
              animateOnMount: _newlyArrivedSteps.contains(row.step),
              reduceMotionOverride: widget.controller.reduceMotionOverride,
              child: SubagentStepRow(
                row: row,
                open: _expandedSteps.contains(row.step),
                loading: _loadingSteps.contains(row.step),
                reduceMotionOverride: widget.controller.reduceMotionOverride,
                errorMessage: err == null ? null : l.t(err),
                entries: _loadedSlices[row.step],
                onToggle: () => unawaited(_toggleStep(row.step)),
                onRetry: () => unawaited(_loadStepSlice(row.step)),
              ),
            );
            return rowIndex == 0
                ? stepWidget
                : bistreColumn([const FolioDivider(), stepWidget]);
          },
        ),
      ).exp,
    );
    if (!hasStream || _indexState.dataOrNull != null) return panel;
    return ScrollEdgeFade(
      fadeColor: t.bgElevated,
      child: SingleChildScrollView(
        controller: _scroll,
        child: bistreColumn([...streamItems, panel]),
      ),
    );
  }
}
