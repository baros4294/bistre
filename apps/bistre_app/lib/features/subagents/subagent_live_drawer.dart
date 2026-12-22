import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/motion/scroll_edge_fade.dart';
import '../../design/overlays/popover_placement.dart';
import '../../design/primitives/bistre_live_status.dart';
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

  List<EngineSubagentTranscriptIndexRow> _indexRows =
      const <EngineSubagentTranscriptIndexRow>[];
  final Map<int, List<EngineSubagentTranscriptEntry>> _loadedSlices =
      <int, List<EngineSubagentTranscriptEntry>>{};
  final Set<int> _expandedSteps = <int>{};
  final Set<int> _loadingSteps = <int>{};
  bool _loadingIndex = true;
  bool _sendingControl = false;
  String? _statusNote;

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

  void _setErrorNote(Object error, [VoidCallback? before]) {
    if (!mounted) return;
    setState(() {
      before?.call();
      _statusNote = FolioControllerBase.extractDiagKey(error);
    });
  }

  Future<void> _loadIndex({bool quiet = false}) async {
    if (!quiet && mounted) setState(() => _loadingIndex = true);
    try {
      final slice = await widget.controller.gateway.listSubagentTranscript(
        subRunId: _subRunId,
      );
      if (!mounted) return;
      setState(() {
        _indexRows = slice.indexRows;
        _loadingIndex = false;
      });
    } catch (e) {
      _setErrorNote(e, () => _loadingIndex = false);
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
      await _loadIndex(quiet: true);
    } catch (e) {
      _setErrorNote(e);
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
    final note = _statusNote?.trim() ?? '';
    final statusAnnouncement = note.isNotEmpty
        ? note
        : (_indexRows.isEmpty && !_loadingIndex
              ? l10n.t(L10nKey.subagentDrawerEmptySteps)
              : '');

    return modalRouteSemantics(
      child: Stack(
        children: [
          Positioned.fill(
            child: overlayDismissBackdrop(
              context,
              onDismiss: widget.onClose,
              color: theme.scrim,
            ),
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
  ) => ScrollEdgeFade(
    fadeColor: theme.bgElevated,
    child: SingleChildScrollView(
      controller: _scroll,
      padding: const EdgeInsetsDirectional.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (run.partialThinkingBuffer.isNotEmpty) ...[
            InkText(
              run.partialThinkingBuffer,
              role: InkTextRole.captionMeta,
              color: theme.inkMuted,
            ),
            const SizedBox(height: 8),
          ],
          if (run.partialTextBuffer.isNotEmpty) ...[
            InkText(
              run.partialTextBuffer,
              role: InkTextRole.bodyCompact,
              color: theme.inkPrimary,
            ),
            const SizedBox(height: 10),
          ],
          if (_indexRows.isEmpty && !_loadingIndex)
            InkText(
              l10n.t(L10nKey.subagentDrawerEmptySteps),
              role: InkTextRole.bodyCompact,
              color: theme.inkMuted,
            )
          else
            for (final row in _indexRows)
              SubagentStepRow(
                row: row,
                open: _expandedSteps.contains(row.step),
                entries: _loadedSlices[row.step],
                onToggle: () => unawaited(_toggleStep(row.step)),
              ),
          if (_statusNote case final note?) ...[
            const SizedBox(height: 8),
            InkText(
              note,
              role: InkTextRole.captionMeta,
              color: theme.inkSecondary,
            ),
          ],
        ],
      ),
    ),
  );
}
