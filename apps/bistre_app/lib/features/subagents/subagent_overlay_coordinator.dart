import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../chat/timeline/tool_timeline_view.dart';
import '../shell/controller/folio_controller.dart';
import 'subagent_conflict_sheet.dart';
import 'subagent_live_drawer.dart';
import 'subagent_models.dart';

export 'subagent_live_drawer_parts.dart' show buildSubagentApprovalCard;
export 'subagent_models.dart';

/// Direct drawer/conflict actions attached to a helper tool row or wakeup note.
typedef SubagentRowActions = ({
  VoidCallback onInspect,
  VoidCallback? onReviewConflict,
});

SubagentRowActions _runActions(BuildContext ctx, EngineAgentRun run) => (
  onInspect: () => SubagentOverlayCoordinator.openDrawer(ctx, run),
  onReviewConflict: run.hasPendingWorktreeReview
      ? () => unawaited(SubagentOverlayCoordinator.openConflictSheet(ctx, run))
      : null,
);

/// Inherited scope exposing [FolioController] and [SubagentOverlayHost] to descendant
/// timeline & wakeup widgets.
class SubagentActionsScope extends StatelessWidget {
  const SubagentActionsScope({
    super.key,
    required this.controller,
    required this.child,
  });

  final FolioController controller;
  final Widget child;

  static FolioController? maybeOf(BuildContext c) => c
      .dependOnInheritedWidgetOfExactType<_SubagentActionsInherited>()
      ?.controller;

  static SubagentRowActions? actionsFor(BuildContext ctx, ToolActivityEntry e) {
    final c = maybeOf(ctx);
    final run = c == null ? null : resolveSubagentRunForTool(c, e);
    return run == null ? null : _runActions(ctx, run);
  }

  @override
  Widget build(BuildContext context) => SubagentOverlayHost(
    controller: controller,
    child: _SubagentActionsInherited(controller: controller, child: child),
  );
}

class _SubagentActionsInherited extends InheritedWidget {
  const _SubagentActionsInherited({
    required this.controller,
    required super.child,
  });

  final FolioController controller;

  @override
  bool updateShouldNotify(_SubagentActionsInherited oldWidget) =>
      !identical(oldWidget.controller, controller);
}

/// Small status indicator dot shared by helper strip, inspector, and drawer steps.
Widget subagentStatusDot(Color color, [double size = 8]) =>
    bistreDot(color, size);

/// Shared controller/busy-state lifecycle for subagent strip and Studio inspector.
mixin SubagentRunControlMixin<T extends StatefulWidget> on State<T> {
  FolioController get subagentController;
  final Set<String> _busyIds = <String>{};

  Future<void> _runControl(EngineAgentRun run, String action) async {
    final id = effectiveSubRunId(run);
    if (!_busyIds.add(id)) return;
    if (mounted) setState(() {});
    try {
      await subagentController.gateway.controlSubagent(
        EngineSubagentControlRequest(subRunId: id, action: action),
      );
      await subagentController.refreshAgentRuns();
    } catch (e) {
      subagentController.fail(e, threadId: run.threadId);
    } finally {
      _busyIds.remove(id);
      if (mounted) setState(() {});
    }
  }

  bool isSubagentBusy(EngineAgentRun run) =>
      _busyIds.contains(effectiveSubRunId(run));

  void triggerSubagentControl(EngineAgentRun run) =>
      unawaited(_runControl(run, run.isActive ? 'stop' : 'continue'));

  EngravedButton subagentControlBtn(
    BistreLocalizationController l10n,
    EngineAgentRun run,
  ) => buildSubagentControlButton(
    l10n,
    run,
    busy: isSubagentBusy(run),
    onPressed: () => triggerSubagentControl(run),
  );
}

/// Shared Stop / Continue button for helper strip, Studio inspector, and Live Drawer.
EngravedButton buildSubagentControlButton(
  BistreLocalizationController l10n,
  EngineAgentRun run, {
  required bool busy,
  required VoidCallback onPressed,
}) => EngravedButton(
  label: l10n.t(
    run.isActive ? L10nKey.subagentActionStop : L10nKey.subagentActionContinue,
  ),
  compact: true,
  destructive: run.isActive,
  onPressed: busy ? null : onPressed,
);

/// Shared Inspect + optional Review conflict buttons for timeline, wakeup, strip, and Studio rows.
List<Widget> buildSubagentInspectButtons(
  BistreLocalizationController l10n,
  VoidCallback onInspect, {
  VoidCallback? onReviewConflict,
  L10nKey reviewLabelKey = L10nKey.subagentConflictOpen,
  bool conflictFirst = true,
}) {
  EngravedButton btn(L10nKey k, VoidCallback fn, [bool pri = false]) =>
      EngravedButton(
        label: l10n.t(k),
        compact: true,
        primary: pri,
        onPressed: fn,
      );
  final inspect = btn(L10nKey.subagentActionInspect, onInspect);
  final conflict = onReviewConflict == null
      ? null
      : btn(reviewLabelKey, onReviewConflict, true);
  return conflictFirst ? [?conflict, inspect] : [inspect, ?conflict];
}

/// Shared Inspect + optional Review conflict buttons bound directly to [run].
List<Widget> buildSubagentRunButtons(
  BuildContext context,
  FolioController ctrl,
  EngineAgentRun run, {
  bool conflictFirst = true,
}) {
  final a = _runActions(context, run);
  return buildSubagentInspectButtons(
    BistreLocalizations.of(context),
    a.onInspect,
    conflictFirst: conflictFirst,
    onReviewConflict: a.onReviewConflict,
    reviewLabelKey: run.isReviewPending
        ? L10nKey.subagentReviewOpen
        : L10nKey.subagentConflictOpen,
  );
}

/// Renders a subagent wakeup note with direct Inspect and Review conflict actions.
Widget? buildSubagentWakeupNote(
  BuildContext context,
  FolioController ctrl,
  EngineNode node,
) {
  final run = resolveSubagentRunForWakeup(ctrl, node);
  if (run == null) return null;
  final l10n = BistreLocalizations.of(context), theme = BistreTheme.of(context);
  return BistreSpacing.symV(BistreSpacing.s8).pad(
    bistreWrap(
      [
        BistreUiIcon.check.glyph(12, theme.accentBrass),
        InkText.caption(
          l10n.t(L10nKey.subagentWakeupFinished, {
            'name': l10n.t(subagentProfileKey(run)),
          }),
          color: theme.inkSecondary,
        ),
        ...buildSubagentRunButtons(context, ctrl, run),
      ],
      spacing: BistreSpacing.s8,
      runSpacing: BistreSpacing.s4,
      center: true,
    ),
  );
}

/// `FolioOverlay`-backed host for [SubagentConflictSheet] and standalone [SubagentLiveDrawer] fallback.
class SubagentOverlayHost extends StatefulWidget {
  const SubagentOverlayHost({
    super.key,
    required this.controller,
    required this.child,
    this.hostDrawerFallback = true,
  });

  final FolioController controller;
  final Widget child;
  final bool hostDrawerFallback;

  @override
  State<SubagentOverlayHost> createState() => _SubagentOverlayHostState();
}

class _SubagentOverlayHostState extends State<SubagentOverlayHost> {
  late final _drawerCtrl = FolioOverlayController(onHidden: _onDrawerHidden);
  late final _conflictCtrl = FolioOverlayController(
    onHidden: _onConflictHidden,
  );
  bool _ownsDrawerOverlay = false;
  EngineAgentRun? _lastDrawerRun;
  ({EngineAgentRun run, SubagentConflictDetails details, String resolvePrompt})?
  _conflictState;
  int _conflictSeq = 0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncDrawerListener();
  }

  @override
  void didUpdateWidget(covariant SubagentOverlayHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.stores.panes.removeListener(_onPanesChanged);
      _ownsDrawerOverlay = false;
    }
    _syncDrawerListener();
  }

  void _syncDrawerListener() {
    final owns =
        widget.hostDrawerFallback &&
        context.findAncestorWidgetOfExactType<SubagentOverlayHost>() == null;
    if (owns == _ownsDrawerOverlay) return;
    _ownsDrawerOverlay = owns;
    final panes = widget.controller.stores.panes;
    if (owns) {
      panes.addListener(_onPanesChanged);
      _syncDrawerPortal();
    } else {
      panes.removeListener(_onPanesChanged);
      if (_drawerCtrl.isShowing) _drawerCtrl.hideNow();
      _lastDrawerRun = null;
    }
  }

  void _onPanesChanged() {
    if (!mounted || !_ownsDrawerOverlay) return;
    _syncDrawerPortal();
    setState(() {});
  }

  void _syncDrawerPortal() {
    final run = widget.controller.inspectedSubagentRun;
    if (run != null) {
      _lastDrawerRun = run;
      if (!_drawerCtrl.openListenable.value || !_drawerCtrl.isShowing) {
        _drawerCtrl.show();
      }
    } else if (_drawerCtrl.openListenable.value || _drawerCtrl.isShowing) {
      _drawerCtrl.hide();
    }
  }

  void _onDrawerHidden() {
    if (!mounted || _drawerCtrl.isShowing) return;
    if (widget.controller.inspectedSubagentRun != null) {
      widget.controller.closeSubagentDrawer();
    }
    if (_lastDrawerRun != null) setState(() => _lastDrawerRun = null);
  }

  void _onConflictHidden() {
    if (!mounted || _conflictCtrl.isShowing) return;
    if (_conflictState != null) setState(() => _conflictState = null);
  }

  @override
  void dispose() {
    if (_ownsDrawerOverlay) {
      widget.controller.stores.panes.removeListener(_onPanesChanged);
    }
    super.dispose();
  }

  void _closeConflict() {
    _conflictSeq++;
    if (_conflictCtrl.isShowing) {
      _conflictCtrl.hide();
    } else if (mounted && _conflictState != null) {
      setState(() => _conflictState = null);
    }
  }

  void openDrawer(EngineAgentRun run) =>
      widget.controller.openSubagentDrawer(run);

  Future<void> openConflictSheet(EngineAgentRun run) async {
    final seq = ++_conflictSeq, ctrl = widget.controller;
    final id = effectiveSubRunId(run);
    var (diff, files, wt) = ('', const <String>[], run.worktreePath);
    L10nKey? previewErrorKey;
    try {
      if (!run.isReviewPending) {
        diff = await ctrl.gateway.getSubagentConflictDiff(id);
      }
      if (diff.isEmpty) {
        final p = await ctrl.gateway.previewSubagentWorktree(id);
        (diff, files, wt) = (
          p.unifiedDiff,
          p.filesChanged,
          p.worktreePath ?? wt,
        );
      }
    } catch (e) {
      ctrl.noteNonFatal('subagent_worktree_preview', e);
      previewErrorKey = subagentDiagKey(e);
    }
    if (!mounted || seq != _conflictSeq) return;
    final l10n = BistreLocalizations.of(context);
    final rawStatus = (run.stopReason?.trim().isNotEmpty ?? false)
        ? run.stopReason!
        : run.status.wireValue;
    setState(() {
      _conflictState = (
        run: run,
        details: SubagentConflictDetails(
          subRunId: id,
          unifiedDiff: diff,
          filesChanged: files.isNotEmpty
              ? files
              : parseChangedFilesFromDiff(diff),
          testStatus: rawStatus,
          worktreePath: wt,
          isReviewPending: run.isReviewPending,
          previewErrorKey: previewErrorKey,
        ),
        resolvePrompt: l10n.t(L10nKey.subagentConflictResolvePrompt),
      );
    });
    _conflictCtrl.show();
  }

  Widget _buildDrawerOverlay(BuildContext _) =>
      switch (widget.controller.inspectedSubagentRun ?? _lastDrawerRun) {
        final run? => SubagentLiveDrawer(
          key: ValueKey<String>(effectiveSubRunId(run)),
          controller: widget.controller,
          run: run,
          onClose: widget.controller.closeSubagentDrawer,
          onOpenConflict: (liveRun) => unawaited(openConflictSheet(liveRun)),
        ),
        null => const SizedBox.shrink(),
      };

  Widget _buildConflictOverlay(BuildContext _) {
    final s = _conflictState;
    if (s == null) return const SizedBox.shrink();
    final c = widget.controller, id = s.details.subRunId;
    Future<T> refresh<T>(Future<T> Function() fn) async {
      final r = await fn();
      await c.refreshAgentRuns();
      return r;
    }

    return SubagentConflictSheet(
      details: s.details,
      reduceMotionOverride: c.reduceMotionOverride,
      onReload: () => openConflictSheet(s.run),
      onApply: () => refresh(() => c.gateway.applySubagentWorktree(id)),
      onInspect: () {
        _closeConflict();
        openDrawer(s.run);
      },
      onContinueToResolve: () => refresh(
        () => c.gateway.controlSubagent(
          EngineSubagentControlRequest(
            subRunId: id,
            action: 'continue',
            message: s.resolvePrompt,
          ),
        ),
      ),
      onDiscardAndGc: () => refresh(() async {
        await c.gateway.discardSubagentWorktree(id);
        await c.gateway.gcSubagentWorktrees();
      }),
      onClose: _closeConflict,
    );
  }

  @override
  Widget build(BuildContext context) {
    final reduceMotion = widget.controller.reduceMotionOverride;
    final conflictOverlay = FolioOverlay(
      controller: _conflictCtrl,
      reduceMotionOverride: reduceMotion,
      overlayBuilder: _buildConflictOverlay,
      child: widget.child,
    );
    return !_ownsDrawerOverlay
        ? conflictOverlay
        : FolioOverlay(
            controller: _drawerCtrl,
            reduceMotionOverride: reduceMotion,
            overlayBuilder: _buildDrawerOverlay,
            child: conflictOverlay,
          );
  }
}

/// Shared overlay launcher for `SubagentLiveDrawer` and `SubagentConflictSheet`.
abstract final class SubagentOverlayCoordinator {
  static _SubagentOverlayHostState? _host(BuildContext ctx) =>
      ctx.findAncestorStateOfType<_SubagentOverlayHostState>();

  static void openDrawer(BuildContext c, EngineAgentRun r) =>
      _host(c)?.openDrawer(r);
  static Future<void> openConflictSheet(
    BuildContext c,
    EngineAgentRun r,
  ) async => _host(c)?.openConflictSheet(r);
}
