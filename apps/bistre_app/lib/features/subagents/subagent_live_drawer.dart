import 'dart:async';

import 'package:flutter/services.dart';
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
import '../shell/controller/folio_controller_base.dart';
import 'subagent_live_drawer_parts.dart';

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
  final ScrollController _scroll = ScrollController();
  final TextEditingController _inputCtrl = TextEditingController();
  final FocusNode _inputFocus = FocusNode(debugLabel: 'subagent_composer');

  AsyncPanelState<List<EngineSubagentTranscriptIndexRow>> _indexState =
      const AsyncPanelState<List<EngineSubagentTranscriptIndexRow>>.loading();
  final Map<int, List<EngineSubagentTranscriptEntry>> _loadedSlices =
      <int, List<EngineSubagentTranscriptEntry>>{};
  final Set<int> _expandedSteps = <int>{};
  final Set<int> _loadingSteps = <int>{};
  final Map<int, String> _stepErrors = <int, String>{};
  bool _sendingControl = false;
  String? _controlErrorKey;

  String get _subRunId =>
      (widget.run.subRunId != null && widget.run.subRunId!.isNotEmpty)
      ? widget.run.subRunId!
      : widget.run.id;

  EngineAgentRun get _liveRun =>
      widget.controller.agentRuns
          .where((r) => r.id == widget.run.id || r.subRunId == _subRunId)
          .firstOrNull ??
      widget.run;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onControllerChanged);
    unawaited(_loadIndex());
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerChanged);
    _scroll.dispose();
    _inputCtrl.dispose();
    _inputFocus.dispose();
    super.dispose();
  }

  void _onControllerChanged() {
    if (!mounted) return;
    setState(() {});
    unawaited(_loadIndex(quiet: true));
  }

  Future<void> _loadIndex({bool quiet = false}) async {
    if (!quiet && mounted) {
      final prior = _indexState.dataOrNull;
      setState(() {
        _indexState = (prior != null && prior.isNotEmpty)
            ? AsyncPanelState.refreshing(prior)
            : const AsyncPanelState.loading();
      });
    }
    try {
      final slice = await widget.controller.gateway.listSubagentTranscript(
        subRunId: _subRunId,
      );
      if (!mounted) return;
      setState(() {
        _indexState = slice.indexRows.isEmpty
            ? const AsyncPanelState.empty()
            : AsyncPanelState.ready(slice.indexRows);
      });
    } catch (e) {
      if (!mounted) return;
      final diagKey = FolioControllerBase.extractDiagKey(e);
      setState(() {
        if (!quiet || _indexState.dataOrNull == null) {
          _indexState = AsyncPanelState.error(e, message: diagKey);
        }
      });
    }
  }

  Future<void> _toggleStep(int step) async {
    if (_expandedSteps.contains(step)) {
      setState(() => _expandedSteps.remove(step));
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
        _stepErrors[step] = FolioControllerBase.extractDiagKey(e);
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
      if (res.ok) {
        if (message != null) _inputCtrl.clear();
      } else {
        final msg = res.message.trim();
        setState(() {
          _controlErrorKey = msg.isNotEmpty
              ? msg
              : L10nKey.asyncPanelLoadFailed.key;
        });
      }
      await widget.controller.refreshAgentRuns();
      await _loadIndex(quiet: true);
    } catch (e) {
      if (!mounted) return;
      setState(() => _controlErrorKey = FolioControllerBase.extractDiagKey(e));
    } finally {
      if (mounted) setState(() => _sendingControl = false);
    }
  }

  void _submitComposer({bool interrupt = false}) {
    final text = _inputCtrl.text.trim();
    if (text.isEmpty || _sendingControl) return;
    final run = _liveRun;
    if (run.isActive) {
      unawaited(_sendControl('steer', message: text, interrupt: interrupt));
    } else {
      unawaited(_sendControl('continue', message: text));
    }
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

    return FolioModalBackdrop(
      onDismiss: widget.onClose,
      alignment: AlignmentDirectional.centerEnd,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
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
              SubagentDrawerHeader(
                run: run,
                sendingControl: _sendingControl,
                onControl: _sendControl,
                onClose: widget.onClose,
                onOpenConflict: widget.onOpenConflict,
              ),
              const FolioDivider(),
              _buildTranscriptBody(theme, l10n, run).exp,
              if (_controlErrorKey case final err? when err.isNotEmpty)
                SubagentInlineErrorBanner(
                  message: l10n.tRawKey(err),
                  onDismiss: () => setState(() => _controlErrorKey = null),
                  margin: BistreSpacing.steb(12, 8, 12, 8),
                ),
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
  ) => ScrollEdgeFade(
    fadeColor: theme.bgElevated,
    child: SingleChildScrollView(
      controller: _scroll,
      padding: const EdgeInsetsDirectional.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8,
        children: [
          if (run.partialThinkingBuffer.isNotEmpty)
            InkText.caption(run.partialThinkingBuffer, color: theme.inkMuted),
          if (run.partialTextBuffer.isNotEmpty)
            InkText.compact(run.partialTextBuffer, color: theme.inkPrimary),
          FolioAsyncPanel<List<EngineSubagentTranscriptIndexRow>>(
            state: _localizedIndexState(l10n),
            onRetry: () => unawaited(_loadIndex()),
            emptyBuilder: (_) => InkText.compact(
              l10n.t(L10nKey.subagentDrawerEmptySteps),
              color: theme.inkMuted,
            ),
            builder: (_, rows) => Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final row in rows)
                  SubagentStepRow(
                    row: row,
                    open: _expandedSteps.contains(row.step),
                    loading: _loadingSteps.contains(row.step),
                    errorMessage: _stepErrors[row.step] == null
                        ? null
                        : l10n.tRawKey(_stepErrors[row.step]!),
                    entries: _loadedSlices[row.step],
                    onToggle: () => unawaited(_toggleStep(row.step)),
                    onRetry: () => unawaited(_loadStepSlice(row.step)),
                  ),
              ],
            ),
          ),
        ],
      ),
    ),
  );
}
