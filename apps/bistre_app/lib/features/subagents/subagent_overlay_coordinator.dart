import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/overlays/overlay_focus_trap.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../chat/timeline/tool_timeline_view.dart';
import '../shell/controller/folio_controller.dart';
import 'subagent_conflict_sheet.dart';
import 'subagent_inspector_section.dart';
import 'subagent_live_drawer.dart';
import 'subagent_models.dart';

export 'subagent_models.dart';

/// Direct drawer/conflict actions attached to a helper tool row or wakeup note.
typedef SubagentRowActions = ({
  VoidCallback onInspect,
  VoidCallback? onReviewConflict,
});

/// Inherited scope exposing [FolioController] to descendant timeline & wakeup widgets.
class SubagentActionsScope extends InheritedWidget {
  const SubagentActionsScope({
    super.key,
    required this.controller,
    required super.child,
  });

  final FolioController controller;

  static FolioController? maybeOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<SubagentActionsScope>()
      ?.controller;

  static SubagentRowActions? actionsFor(
    BuildContext context,
    ToolActivityEntry entry,
  ) {
    final ctrl = maybeOf(context);
    final run = ctrl == null ? null : resolveSubagentRunForTool(ctrl, entry);
    return run == null
        ? null
        : (
            onInspect: () =>
                SubagentOverlayCoordinator.openDrawer(context, ctrl!, run),
            onReviewConflict: run.isConflictPreserved
                ? () => unawaited(
                    SubagentOverlayCoordinator.openConflictSheet(
                      context,
                      ctrl!,
                      run,
                    ),
                  )
                : null,
          );
  }

  @override
  bool updateShouldNotify(SubagentActionsScope oldWidget) =>
      !identical(oldWidget.controller, controller);
}

/// Small status indicator dot shared by helper strip, inspector, and drawer steps.
Widget subagentStatusDot(Color color, [double size = 8]) => Container(
  width: size,
  height: size,
  decoration: BoxDecoration(color: color, shape: BoxShape.circle),
);

/// Shared modal scrim + focus trap wrapper for [SubagentLiveDrawer] and [SubagentConflictSheet].
Widget buildSubagentModalShell({
  required BistreThemeData theme,
  required String closeLabel,
  required String debugLabel,
  required VoidCallback onClose,
  required Widget child,
}) => modalRouteSemantics(
  child: Stack(
    children: [
      Positioned.fill(
        child: Semantics(
          button: true,
          label: closeLabel,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onClose,
            child: ColoredBox(color: theme.scrim),
          ),
        ),
      ),
      BistreOverlayFocusTrap(
        debugLabel: debugLabel,
        registerInPopoverRegistry: true,
        onDismiss: onClose,
        child: child,
      ),
    ],
  ),
);

/// Shared controller/busy-state lifecycle for subagent strip and Studio inspector.
mixin SubagentRunControlMixin<T extends StatefulWidget> on State<T> {
  FolioController get subagentController;
  final Set<String> _busyIds = <String>{};

  bool isSubagentBusy(EngineAgentRun run) =>
      _busyIds.contains(effectiveSubRunId(run));

  @override
  void dispose() {
    SubagentOverlayCoordinator.closeFor(subagentController);
    super.dispose();
  }

  Future<void> runSubagentControl(EngineAgentRun run, String action) async {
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
  bool conflictFirst = true,
}) {
  final inspect = EngravedButton(
    label: l10n.t(L10nKey.subagentActionInspect),
    compact: true,
    onPressed: onInspect,
  );
  if (onReviewConflict == null) return [inspect];
  final conflict = EngravedButton(
    label: l10n.t(L10nKey.subagentConflictOpen),
    compact: true,
    primary: true,
    onPressed: onReviewConflict,
  );
  return conflictFirst ? [conflict, inspect] : [inspect, conflict];
}

/// Shared Inspect + optional Review conflict buttons bound directly to [run].
List<Widget> buildSubagentRunButtons(
  BuildContext context,
  FolioController ctrl,
  EngineAgentRun run, {
  bool conflictFirst = true,
}) => buildSubagentInspectButtons(
  BistreLocalizations.of(context),
  () => SubagentOverlayCoordinator.openDrawer(context, ctrl, run),
  conflictFirst: conflictFirst,
  onReviewConflict: run.isConflictPreserved
      ? () => unawaited(
          SubagentOverlayCoordinator.openConflictSheet(context, ctrl, run),
        )
      : null,
);

/// Splits [subagents] into active-thread Helpers and a collapsed `Helpers in other chats` section.
List<Widget> buildStudioSubagentSections(
  FolioController ctrl,
  List<EngineAgentRun> subagents, {
  required Widget Function(Widget) padded,
  required Widget Function(
    String id,
    String title,
    Widget child, {
    int? count,
    bool defaultOpen,
  })
  section,
  required BistreLocalizationController l10n,
}) {
  final tid = ctrl.activeThread?.id;
  final active = [
    for (final r in subagents)
      if (tid != null && r.threadId == tid) r,
  ];
  final other = [
    for (final r in subagents)
      if (tid == null || r.threadId != tid) r,
  ];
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

/// Shared warm-amber `Semantics(liveRegion: true)` approval card.
Widget buildSubagentApprovalCard(
  BuildContext context,
  FolioController ctrl,
  String profile,
  ToolActivityEntry ap, {
  VoidCallback? onInspect,
}) {
  final theme = BistreTheme.of(context), l10n = BistreLocalizations.of(context);
  return BistreSpacing.only(t: 8).pad(
    Semantics(
      liveRegion: true,
      container: true,
      child: bistrePanel(
        theme.bgElevated,
        radius: BistreRadius.tiny,
        border: theme.statusWarn,
        child: BistreSpacing.xy(8, 8).pad(
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 6,
            children: [
              Row(
                spacing: 6,
                children: [
                  BistreUiIcon.shield.glyph(13, theme.statusWarn),
                  InkText.caption(
                    l10n.t(L10nKey.subagentApprovalBanner, {
                      'name': profile,
                      'tool': bidiIsolateLtr(ap.toolName),
                    }),
                    color: theme.inkPrimary,
                  ).exp,
                ],
              ),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final (k, dec, pri, dst) in const [
                    (L10nKey.toolApproveOnce, 'approve_once', true, false),
                    (L10nKey.toolDeny, 'deny', false, false),
                    (L10nKey.toolStop, 'stop', false, true),
                  ])
                    EngravedButton(
                      label: l10n.t(k),
                      compact: true,
                      primary: pri,
                      destructive: dst,
                      onPressed: () => unawaited(
                        ctrl.respondToolApproval(
                          ap.id,
                          dec,
                          threadId: ap.threadId,
                          runId: ap.runId,
                          scoped: true,
                        ),
                      ),
                    ),
                  if (onInspect != null)
                    EngravedButton(
                      label: l10n.t(L10nKey.subagentActionInspect),
                      compact: true,
                      onPressed: onInspect,
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

/// Shared overlay launcher for `SubagentLiveDrawer` and `SubagentConflictSheet`.
abstract final class SubagentOverlayCoordinator {
  static OverlayEntry? _drawerEntry, _conflictEntry;
  static FolioController? _drawerOwner, _conflictOwner;

  static void closeDrawer() {
    _drawerEntry?.remove();
    _drawerEntry = _drawerOwner = null;
  }

  static void closeConflict() {
    _conflictEntry?.remove();
    _conflictEntry = _conflictOwner = null;
  }

  static void closeFor(FolioController ctrl) {
    if (identical(_drawerOwner, ctrl)) closeDrawer();
    if (identical(_conflictOwner, ctrl)) closeConflict();
  }

  static void openDrawer(
    BuildContext context,
    FolioController ctrl,
    EngineAgentRun run,
  ) {
    closeDrawer();
    final overlay = Overlay.maybeOf(context);
    if (overlay == null) return;
    _drawerOwner = ctrl;
    overlay.insert(
      _drawerEntry = OverlayEntry(
        builder: (_) => SubagentLiveDrawer(
          controller: ctrl,
          run: run,
          onClose: closeDrawer,
          onOpenConflict: run.isConflictPreserved
              ? () => unawaited(openConflictSheet(context, ctrl, run))
              : null,
        ),
      ),
    );
  }

  static Future<void> openConflictSheet(
    BuildContext context,
    FolioController ctrl,
    EngineAgentRun run,
  ) async {
    final id = effectiveSubRunId(run);
    var diff = run.partialTextBuffer;
    try {
      final slice = await ctrl.gateway.listSubagentTranscript(
        subRunId: id,
        mode: 'slice',
        maxChars: 4000,
      );
      diff =
          slice.entries.reversed
              .where(
                (e) => e.content.contains('--- ') && e.content.contains('+++ '),
              )
              .firstOrNull
              ?.content ??
          diff;
    } catch (e) {
      ctrl.noteNonFatal('subagent_conflict_diff', e);
    }
    if (!context.mounted) return;
    closeConflict();
    final overlay = Overlay.maybeOf(context);
    if (overlay == null) return;
    final prompt = BistreLocalizations.of(context)
        .t(L10nKey.subagentConflictResolvePrompt);
    Future<void> thenRefresh(Future<void> Function() fn) async {
      await fn();
      await ctrl.refreshAgentRuns();
    }

    _conflictOwner = ctrl;
    overlay.insert(
      _conflictEntry = OverlayEntry(
        builder: (_) => SubagentConflictSheet(
          details: SubagentConflictDetails(
            subRunId: id,
            unifiedDiff: diff,
            filesChanged: parseChangedFilesFromDiff(diff),
            testStatus: run.stopReason ?? run.status,
            worktreePath: run.worktreePath,
          ),
          onApply: () async {
            final res = await ctrl.gateway.applySubagentWorktree(id);
            await ctrl.refreshAgentRuns();
            return res;
          },
          onInspect: () {
            closeConflict();
            if (context.mounted) openDrawer(context, ctrl, run);
          },
          onContinueToResolve: () => thenRefresh(
            () => ctrl.gateway.controlSubagent(
              EngineSubagentControlRequest(
                subRunId: id,
                action: 'continue',
                message: prompt,
              ),
            ),
          ),
          onDiscardAndGc: () => thenRefresh(() async {
            await ctrl.gateway.discardSubagentWorktree(id);
            await ctrl.gateway.gcSubagentWorktrees();
          }),
          onClose: closeConflict,
        ),
      ),
    );
  }
}
