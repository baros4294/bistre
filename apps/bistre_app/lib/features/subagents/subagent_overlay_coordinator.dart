import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/press_feedback.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/bistre_live_status.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../chat/timeline/tool_approval_controls.dart';
import '../chat/timeline/tool_timeline_view.dart';
import '../shell/controller/folio_controller.dart';
import 'subagent_conflict_sheet.dart';
import 'subagent_inspector_section.dart';
import 'subagent_live_drawer.dart';
import 'subagent_live_drawer_parts.dart' show subagentSurfaceBox;
import 'subagent_models.dart';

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

  static FolioController? maybeOf(BuildContext context) => context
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
Widget subagentStatusDot(Color color, [double size = 8]) => Container(
  width: size,
  height: size,
  decoration: BoxDecoration(color: color, shape: BoxShape.circle),
);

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

  EngravedButton subagentControlBtn(
    BistreLocalizationController l10n,
    EngineAgentRun run,
  ) => buildSubagentControlButton(
    l10n,
    run,
    busy: _busyIds.contains(effectiveSubRunId(run)),
    onPressed: () =>
        unawaited(_runControl(run, run.isActive ? 'stop' : 'continue')),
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

/// Splits [subagents] into active-thread Helpers and a collapsed `Helpers in other chats` section.
List<Widget> buildStudioSubagentSections(
  FolioController ctrl,
  List<EngineAgentRun> subagents, {
  required Widget Function(Widget) padded,
  required Widget Function(String, String, Widget, {int? count}) section,
  required BistreLocalizationController l10n,
}) {
  final tid = ctrl.activeThread?.id;
  final active = subagents.where((r) => r.threadId == tid).toList();
  final other = subagents.where((r) => r.threadId != tid).toList();
  return [
    if (active.isNotEmpty)
      padded(SubagentInspectorSection(controller: ctrl, subagents: active)),
    if (other.isNotEmpty)
      section(
        'other_subagents',
        l10n.t(L10nKey.subagentOtherChatsTitle),
        SubagentInspectorSection(
          controller: ctrl,
          subagents: other,
          showHeader: false,
        ),
        count: other.length,
      ),
  ];
}

/// Renders a subagent wakeup note with direct Inspect and Review conflict actions.
Widget? buildSubagentWakeupNote(
  BuildContext context,
  FolioController ctrl,
  EngineNode node,
) {
  final run = resolveSubagentRunForWakeup(ctrl, node);
  if (run == null) return null;
  final l10n = BistreLocalizations.of(context);
  final theme = BistreTheme.of(context);
  return BistreSpacing.symV(BistreSpacing.s8).pad(
    Wrap(
      spacing: BistreSpacing.s8,
      runSpacing: BistreSpacing.s4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        BistreUiIcon.check.glyph(12, theme.accentBrass),
        InkText.caption(
          l10n.t(L10nKey.subagentWakeupFinished, {
            'name': l10n.t(subagentProfileKey(run)),
          }),
          color: theme.inkSecondary,
        ),
        ...buildSubagentRunButtons(context, ctrl, run),
      ],
    ),
  );
}

/// Shared warm-amber approval card paired with a sibling [BistreLiveStatus.announcer].
Widget buildSubagentApprovalCard(
  BuildContext context,
  FolioController ctrl,
  String profile,
  ToolActivityEntry ap, {
  VoidCallback? onInspect,
}) {
  final theme = BistreTheme.of(context), l10n = BistreLocalizations.of(context);
  final inspectLbl = l10n.t(L10nKey.subagentActionInspect);
  final banner = l10n.t(L10nKey.subagentApprovalBanner, {
    'name': profile,
    'tool': bidiIsolateLtr(ap.toolName),
  });
  return BistreSpacing.only(t: 8).pad(
    BistreLiveStatus.beside(
      announcement: banner,
      child: subagentSurfaceBox(
        theme,
        color: theme.bgElevated,
        radius: BistreRadius.tiny,
        borderColor: theme.statusWarn,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 6,
          children: [
            Row(
              spacing: 6,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                BistreUiIcon.shield.glyph(13, theme.statusWarn),
                InkText.caption(banner, color: theme.inkPrimary).exp,
              ],
            ),
            ToolApprovalPreview(entry: ap, compact: true),
            ToolApprovalControls(
              entry: ap,
              isActiveApproval: false,
              onToolApproval: (id, d, {feedback, saveAllowlist = false}) =>
                  ctrl.respondToolApproval(
                    id,
                    d,
                    threadId: ap.threadId,
                    runId: ap.runId,
                    scoped: true,
                    feedback: feedback,
                    saveAllowlist: saveAllowlist,
                  ),
            ),
            if (onInspect != null)
              PressableArea(
                label: inspectLbl,
                onPressed: onInspect,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 4,
                  children: [
                    InkText.caption(inspectLbl, color: theme.accentWax),
                    BistreUiIcon.chevronEnd.glyph(11, theme.accentWax),
                  ],
                ),
              ).align(AlignmentDirectional.centerEnd),
          ],
        ),
      ),
    ),
  );
}

/// `FolioOverlay`-backed host for [SubagentLiveDrawer] and [SubagentConflictSheet].
class SubagentOverlayHost extends StatefulWidget {
  const SubagentOverlayHost({
    super.key,
    required this.controller,
    required this.child,
  });

  final FolioController controller;
  final Widget child;

  @override
  State<SubagentOverlayHost> createState() => _SubagentOverlayHostState();
}

class _SubagentOverlayHostState extends State<SubagentOverlayHost> {
  final _drawerCtrl = OverlayPortalController(),
      _conflictCtrl = OverlayPortalController();
  EngineAgentRun? _drawerRun;
  ({EngineAgentRun run, SubagentConflictDetails details, String resolvePrompt})?
  _conflictState;

  void _close(OverlayPortalController c, VoidCallback clear) {
    if (c.isShowing) c.hide();
    if (mounted) setState(clear);
  }

  void _closeDrawer() => _close(_drawerCtrl, () => _drawerRun = null);
  void _closeConflict() => _close(_conflictCtrl, () => _conflictState = null);

  void openDrawer(EngineAgentRun run) {
    setState(() => _drawerRun = run);
    if (!_drawerCtrl.isShowing) _drawerCtrl.show();
  }

  Future<void> openConflictSheet(EngineAgentRun run) async {
    final ctrl = widget.controller, id = effectiveSubRunId(run);
    var unifiedDiff = '';
    var filesChanged = const <String>[];
    var worktreePath = run.worktreePath;
    try {
      if (run.isReviewPending) {
        final preview = await ctrl.gateway.previewSubagentWorktree(id);
        unifiedDiff = preview.unifiedDiff;
        filesChanged = preview.filesChanged;
        worktreePath = preview.worktreePath ?? worktreePath;
      } else {
        final fetched = await ctrl.gateway.getSubagentConflictDiff(id);
        if (fetched.isNotEmpty) {
          unifiedDiff = fetched;
        } else {
          final preview = await ctrl.gateway.previewSubagentWorktree(id);
          unifiedDiff = preview.unifiedDiff;
          filesChanged = preview.filesChanged;
          worktreePath = preview.worktreePath ?? worktreePath;
        }
      }
    } catch (e) {
      ctrl.noteNonFatal('subagent_worktree_preview', e);
    }
    if (!mounted) return;
    final prompt = BistreLocalizations.of(context)
        .t(L10nKey.subagentConflictResolvePrompt);
    setState(
      () => _conflictState = (
        run: run,
        details: SubagentConflictDetails(
          subRunId: id,
          unifiedDiff: unifiedDiff,
          filesChanged: filesChanged.isNotEmpty
              ? filesChanged
              : parseChangedFilesFromDiff(unifiedDiff),
          testStatus: run.stopReason ?? run.status,
          worktreePath: worktreePath,
          isReviewPending: run.isReviewPending,
        ),
        resolvePrompt: prompt,
      ),
    );
    if (!_conflictCtrl.isShowing) _conflictCtrl.show();
  }

  Widget _buildDrawerOverlay(BuildContext _) => switch (_drawerRun) {
    final run? => SubagentLiveDrawer(
      controller: widget.controller,
      run: run,
      onClose: _closeDrawer,
      onOpenConflict: run.hasPendingWorktreeReview
          ? () => unawaited(openConflictSheet(run))
          : null,
    ),
    null => const SizedBox.shrink(),
  };

  Widget _buildConflictOverlay(BuildContext _) {
    final state = _conflictState;
    if (state == null) return const SizedBox.shrink();
    final ctrl = widget.controller, id = state.details.subRunId;
    Future<void> thenRefresh(Future<void> Function() fn) async {
      await fn();
      await ctrl.refreshAgentRuns();
    }

    return SubagentConflictSheet(
      details: state.details,
      onApply: () async {
        final res = await ctrl.gateway.applySubagentWorktree(id);
        await ctrl.refreshAgentRuns();
        return res;
      },
      onInspect: () {
        _closeConflict();
        openDrawer(state.run);
      },
      onContinueToResolve: () => thenRefresh(
        () => ctrl.gateway.controlSubagent(
          EngineSubagentControlRequest(
            subRunId: id,
            action: 'continue',
            message: state.resolvePrompt,
          ),
        ),
      ),
      onDiscardAndGc: () => thenRefresh(() async {
        await ctrl.gateway.discardSubagentWorktree(id);
        await ctrl.gateway.gcSubagentWorktrees();
      }),
      onClose: _closeConflict,
    );
  }

  @override
  Widget build(BuildContext context) => FolioOverlay(
    controller: _drawerCtrl,
    overlayBuilder: _buildDrawerOverlay,
    child: FolioOverlay(
      controller: _conflictCtrl,
      overlayBuilder: _buildConflictOverlay,
      child: widget.child,
    ),
  );
}

/// Shared overlay launcher for `SubagentLiveDrawer` and `SubagentConflictSheet`.
abstract final class SubagentOverlayCoordinator {
  static _SubagentOverlayHostState? _host(BuildContext ctx) =>
      ctx.findAncestorStateOfType<_SubagentOverlayHostState>();

  static void openDrawer(BuildContext ctx, EngineAgentRun r) =>
      _host(ctx)?.openDrawer(r);

  static Future<void> openConflictSheet(
    BuildContext ctx,
    EngineAgentRun r,
  ) async => _host(ctx)?.openConflictSheet(r);
}
