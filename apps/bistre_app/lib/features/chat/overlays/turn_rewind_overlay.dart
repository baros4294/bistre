import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/bistre_modal_dialog.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../feed/plain_preview.dart';
import 'turn_rewind_parts.dart';

/// Unified turn rewind menu and single-checkpoint diff confirmation sheet.
/// Opened via `/rewind`, double-Esc on an empty composer, or Rewind in `Studio > Files`.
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
  EngineRewindPreview? _preview;
  bool _loading = false;
  bool _submitting = false;
  int _requestSeq = 0;
  final Set<String> _overwriteConflicts = <String>{};

  bool get _isCheckpointMode =>
      widget.checkpointId != null && widget.checkpointId!.isNotEmpty;

  @override
  void initState() {
    super.initState();
    final cpId = widget.checkpointId;
    if (cpId != null && cpId.isNotEmpty) {
      unawaited(_loadPreview(EngineRewindTarget.checkpoint(cpId)));
    } else {
      final turns = _userTurns();
      if (turns.isNotEmpty) {
        _selectedTurnId = turns.first.id;
        unawaited(_loadPreview(EngineRewindTarget.turn(turns.first.id)));
      }
    }
  }

  List<EngineNode> _userTurns() => widget.controller.visibleBranchNodes.reversed
      .where((n) => n.role == 'user')
      .toList(growable: false);

  Future<void> _loadPreview(EngineRewindTarget target) async {
    final active = widget.controller.activeThread;
    if (active == null) return;
    final seq = ++_requestSeq;
    setState(() {
      _loading = true;
      _overwriteConflicts.clear();
    });
    EngineRewindPreview? next;
    try {
      next = await widget.controller.gateway.previewRewind(
        threadId: active.id,
        workspaceRoot: widget.controller.workspaceRootPath,
        target: target,
      );
    } catch (e) {
      widget.controller.fail(e, threadId: active.id);
    }
    if (!mounted || seq != _requestSeq) return;
    setState(() {
      _preview = next;
      _loading = false;
    });
  }

  Future<void> _confirm(EngineRewindMode mode) async {
    if (_submitting) return;
    final cpId = widget.checkpointId;
    final turnId = _selectedTurnId;
    final target = cpId != null && cpId.isNotEmpty
        ? EngineRewindTarget.checkpoint(cpId)
        : turnId != null
        ? EngineRewindTarget.turn(turnId)
        : null;
    if (target == null) return;
    final files = _preview?.files ?? const <EngineRewindFilePreview>[];
    final skipPaths = <String>[
      for (final f in files)
        if (f.hasExternalConflict && !_overwriteConflicts.contains(f.filePath))
          f.filePath,
    ];
    final overwritePaths = <String>[
      for (final f in files)
        if (f.hasExternalConflict && _overwriteConflicts.contains(f.filePath))
          f.filePath,
    ];
    final active = widget.controller.activeThread;
    if (active == null) return;
    setState(() => _submitting = true);
    try {
      final res = await widget.controller.gateway.executeRewind(
        threadId: active.id,
        workspaceRoot: widget.controller.workspaceRootPath,
        target: target,
        mode: mode,
        overwriteConflictPaths: overwritePaths,
        skipPaths: skipPaths,
      );
      await widget.controller.applyRewindResult(res);
    } catch (e) {
      widget.controller.fail(e, threadId: active.id);
    }
    if (mounted) setState(() => _submitting = false);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final turns = _isCheckpointMode ? const <EngineNode>[] : _userTurns();
    final activeBlocked =
        ctrl.isStreaming || (_preview?.activeRunBlocking ?? false);
    final files = _preview?.files ?? const <EngineRewindFilePreview>[];

    return BistreModalDialog(
      key: const ValueKey<String>('turn_rewind_modal'),
      title: l10n.t(
        _isCheckpointMode ? L10nKey.rewindCheckpointTitle : L10nKey.rewindTitle,
      ),
      closeLabel: l10n.t(L10nKey.settingsClose),
      onClose: widget.onClose,
      maxWidth: 720,
      maxHeight: 620,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (activeBlocked) _buildActiveRunBanner(theme, l10n, ctrl),
          Expanded(
            child: ScrollEdgeFade.singleChild(
              fadeColor: theme.bgElevated,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (!_isCheckpointMode) ...[
                    _buildTurnList(theme, l10n, ctrl, turns),
                    const SizedBox(height: BistreSpacing.s12),
                    const FolioDivider(),
                    const SizedBox(height: BistreSpacing.s12),
                  ],
                  _buildPreviewSection(theme, l10n, files),
                ],
              ),
            ),
          ),
          const SizedBox(height: BistreSpacing.s12),
          const FolioDivider(),
          const SizedBox(height: BistreSpacing.s12),
          _buildActionBar(l10n, activeBlocked, files),
        ],
      ),
    );
  }

  Widget _buildActiveRunBanner(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) => Padding(
    padding: const EdgeInsetsDirectional.only(bottom: BistreSpacing.s12),
    child: FolioSurface(
      child: Row(
        children: [
          Expanded(
            child: InkText(
              l10n.t(L10nKey.rewindActiveRunWarning),
              role: InkTextRole.bodyCompact,
              color: theme.statusErr,
            ),
          ),
          const SizedBox(width: BistreSpacing.s8),
          EngravedButton(
            label: l10n.t(L10nKey.toolStop),
            compact: true,
            onPressed: () => unawaited(ctrl.cancelStreaming()),
          ),
        ],
      ),
    ),
  );

  Widget _buildTurnList(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
    List<EngineNode> turns,
  ) {
    if (turns.isEmpty) {
      return InkText(
        l10n.t(L10nKey.rewindEmptyTurns),
        role: InkTextRole.bodyCompact,
        color: theme.inkMuted,
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkText(
          l10n.t(L10nKey.rewindTurnsHeading),
          role: InkTextRole.labelStrong,
          color: theme.inkSecondary,
        ),
        const SizedBox(height: BistreSpacing.s8),
        for (final turn in turns)
          RewindTurnRow(
            summary: plainPreview(turn.content),
            fileCount: countFilesForTurn(
              turn.id,
              ctrl.allThreadNodes,
              ctrl.checkpoints,
            ),
            selected: _selectedTurnId == turn.id,
            onSelect: () {
              setState(() => _selectedTurnId = turn.id);
              unawaited(_loadPreview(EngineRewindTarget.turn(turn.id)));
            },
          ),
      ],
    );
  }

  Widget _buildPreviewSection(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    List<EngineRewindFilePreview> files,
  ) {
    if (_loading) {
      return const SizedBox(height: 24);
    }
    if (files.isEmpty) {
      return InkText(
        l10n.t(L10nKey.rewindNoFileChanges),
        role: InkTextRole.bodyCompact,
        color: theme.inkMuted,
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final file in files)
          RewindFilePreviewCard(
            file: file,
            overwriteConfirmed: _overwriteConflicts.contains(file.filePath),
            onSetOverwrite: (overwrite) => setState(() {
              if (overwrite) {
                _overwriteConflicts.add(file.filePath);
              } else {
                _overwriteConflicts.remove(file.filePath);
              }
            }),
          ),
      ],
    );
  }

  Widget _buildActionBar(
    BistreLocalizationController l10n,
    bool activeBlocked,
    List<EngineRewindFilePreview> files,
  ) {
    final canAct = !activeBlocked && !_loading && !_submitting;
    final hasTarget = _isCheckpointMode || _selectedTurnId != null;
    if (_isCheckpointMode) {
      return Wrap(
        spacing: BistreSpacing.s8,
        runSpacing: BistreSpacing.s8,
        alignment: WrapAlignment.end,
        children: [
          EngravedButton(
            label: l10n.t(L10nKey.settingsClose),
            compact: true,
            onPressed: widget.onClose,
          ),
          EngravedButton(
            key: const ValueKey<String>('rewind_confirm_code_only'),
            label: l10n.t(L10nKey.rewindRestoreCode),
            primary: true,
            compact: true,
            onPressed: canAct && hasTarget
                ? () => unawaited(_confirm(EngineRewindMode.codeOnly))
                : null,
          ),
        ],
      );
    }
    return Wrap(
      spacing: BistreSpacing.s8,
      runSpacing: BistreSpacing.s8,
      alignment: WrapAlignment.end,
      children: [
        EngravedButton(
          key: const ValueKey<String>('rewind_action_conversation_only'),
          label: l10n.t(L10nKey.rewindRestoreConversation),
          compact: true,
          onPressed: canAct && hasTarget
              ? () => unawaited(_confirm(EngineRewindMode.conversationOnly))
              : null,
        ),
        EngravedButton(
          key: const ValueKey<String>('rewind_action_code_only'),
          label: l10n.t(L10nKey.rewindRestoreCode),
          compact: true,
          onPressed: canAct && hasTarget && files.isNotEmpty
              ? () => unawaited(_confirm(EngineRewindMode.codeOnly))
              : null,
        ),
        EngravedButton(
          key: const ValueKey<String>('rewind_action_both'),
          label: l10n.t(L10nKey.rewindRestoreBoth),
          primary: true,
          compact: true,
          onPressed: canAct && hasTarget
              ? () => unawaited(_confirm(EngineRewindMode.codeAndConversation))
              : null,
        ),
      ],
    );
  }
}
