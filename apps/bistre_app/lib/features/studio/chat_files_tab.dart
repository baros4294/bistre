import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_dropdown.dart';
import '../../design/controls/bistre_interactive.dart';
import '../../design/motion/disclosure_reveal.dart';
import '../../design/motion/folio_loading_shimmer.dart';
import '../../design/motion/scroll_edge_fade.dart';
import '../../design/motion/sliding_rubric_rail.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/folio_async_panel.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../chat/timeline/tool_timeline_view.dart';
import '../shell/controller/folio_controller.dart';
import 'chat_files_helpers.dart';

export 'chat_files_helpers.dart' show resolveCheckpointLineRange;

/// Pre-image digest sentinel written by core `fs_write` for newly created workspace files.
const String kAbsentFileDigest = 'absent';

/// Which files the Files tab shows.
enum ChatFileFilter { all, sent, made, edited }

typedef _FileChangesetGroup = ({
  String filePath,
  List<EngineCheckpoint> checkpoints,
  EngineCheckpoint latest,
  bool allCreated,
  int added,
  int removed,
  String combinedDiff,
});

typedef _ChatFilesData = ({
  List<EngineChatFile> files,
  List<EngineCheckpoint> checkpoints,
});

/// Studio > Files: hairline-separated list of sent files, generated files, and edited
/// workspace changesets, newest first, filtered by kind via a compact vertical dropdown.
class ChatFilesTab extends StatefulWidget {
  const ChatFilesTab({
    super.key,
    required this.controller,
    this.embedded = false,
  });

  final FolioController controller;
  final bool embedded;

  @override
  State<ChatFilesTab> createState() => _ChatFilesTabState();
}

class _ChatFilesTabState extends State<ChatFilesTab> {
  final Set<String> _expandedDiffIds = <String>{};
  final Map<String, String?> _loadedDiffs = <String, String?>{};
  final Set<String> _loadingDiffIds = <String>{};

  ChatFileFilter get _filter =>
      ChatFileFilter.values.asNameMap()[widget.controller.studioFilesFilter] ??
      ChatFileFilter.all;

  @override
  void initState() {
    super.initState();
    if (widget.controller.libraryController.chatFiles.isEmpty &&
        widget.controller.checkpoints.isEmpty) {
      _refresh();
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _refresh();
      });
    }
  }

  void _refresh() {
    unawaited(widget.controller.refreshChatFiles());
    unawaited(widget.controller.refreshCheckpoints());
  }

  String? _diffForCheckpoint(EngineCheckpoint cp) {
    for (final e
        in widget.controller.toolApprovalController.toolActivities.reversed) {
      if (e.checkpointId == cp.id && (e.diffText?.trim().isNotEmpty ?? false)) {
        return e.diffText;
      }
    }
    if (_loadedDiffs.containsKey(cp.id)) return _loadedDiffs[cp.id];
    if (_loadingDiffIds.length < 20 && _loadingDiffIds.add(cp.id)) {
      unawaited(_fetchCheckpointDiff(cp.id));
    }
    return null;
  }

  Future<void> _fetchCheckpointDiff(String checkpointId) async {
    try {
      final diff = await widget.controller.threadWorkspaceController
          .loadCheckpointDiff(checkpointId);
      _loadedDiffs[checkpointId] = diff;
      if (mounted && diff != null && diff.trim().isNotEmpty) setState(() {});
    } catch (e) {
      widget.controller.noteNonFatal('checkpoint_diff', e);
      _loadedDiffs[checkpointId] = null;
    } finally {
      _loadingDiffIds.remove(checkpointId);
    }
  }

  List<_FileChangesetGroup> _groupCheckpoints(List<EngineCheckpoint> list) {
    final byPath = <String, List<EngineCheckpoint>>{};
    for (final cp in list) {
      final path = cp.filePath.trim();
      (byPath[path] ??= <EngineCheckpoint>[]).add(cp);
    }
    return [
      for (final entry in byPath.entries)
        _buildFileGroup(entry.key, entry.value),
    ];
  }

  _FileChangesetGroup _buildFileGroup(
    String filePath,
    List<EngineCheckpoint> checkpoints,
  ) {
    var added = 0, removed = 0;
    final diffs = <String>[];
    for (final cp in checkpoints.reversed) {
      final diff = _diffForCheckpoint(cp);
      if (diff != null && diff.trim().isNotEmpty) {
        final counts = memoizedDiffLineCounts(cp.id, diff);
        added += counts.added;
        removed += counts.removed;
        diffs.add(diff.trimRight());
      }
    }
    return (
      filePath: filePath,
      checkpoints: checkpoints,
      latest: checkpoints.first,
      allCreated: checkpoints.every(
        (c) => c.preHashBlake3 == kAbsentFileDigest,
      ),
      added: added,
      removed: removed,
      combinedDiff: diffs.join('\n'),
    );
  }

  void _openGroupDiff(_FileChangesetGroup group) {
    if (group.combinedDiff.isEmpty) return;
    setState(() {
      if (!_expandedDiffIds.remove(group.latest.id)) {
        _expandedDiffIds.add(group.latest.id);
      }
    });
  }

  Widget _buildItems(
    BuildContext context,
    FolioController ctrl,
    _ChatFilesData data,
  ) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final groups = _groupCheckpoints(data.checkpoints);
    final rows = <Widget>[
      for (final f in data.files)
        buildChatFileRow(
          theme,
          l10n,
          f,
          onOpen: () =>
              ctrl.threadTransferController.openSentAttachment(f.attachment),
          onShowInChat: () {
            if (ctrl.activeThread?.id case final threadId?) {
              unawaited(ctrl.revealNode(threadId, f.nodeId));
            }
          },
        ),
      for (final group in groups) _buildFileGroupRow(context, group),
    ];
    return bistreColumn([
      for (var i = 0; i < rows.length; i++) ...[
        if (i > 0) const FolioDivider(),
        rows[i],
      ],
    ], max: true);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final shown = switch (_filter) {
      ChatFileFilter.all => ctrl.libraryController.chatFiles,
      ChatFileFilter.sent =>
        ctrl.libraryController.chatFiles.where((f) => f.fromUser).toList(),
      ChatFileFilter.made =>
        ctrl.libraryController.chatFiles.where((f) => !f.fromUser).toList(),
      ChatFileFilter.edited => const <EngineChatFile>[],
    };
    final checkpoints = switch (_filter) {
      ChatFileFilter.all => ctrl.checkpoints,
      ChatFileFilter.sent => const <EngineCheckpoint>[],
      ChatFileFilter.made => [
        for (final cp in ctrl.checkpoints)
          if (cp.preHashBlake3 == kAbsentFileDigest) cp,
      ],
      ChatFileFilter.edited => [
        for (final cp in ctrl.checkpoints)
          if (cp.preHashBlake3 != kAbsentFileDigest) cp,
      ],
    };
    final isLoading =
        ctrl.libraryController.chatFilesLoading ||
        ctrl.libraryController.checkpointsLoading;
    final error =
        ctrl.libraryController.chatFilesError ??
        ctrl.libraryController.checkpointsError;
    final hasAnyRaw =
        ctrl.libraryController.chatFiles.isNotEmpty ||
        ctrl.checkpoints.isNotEmpty;
    final payload = (files: shown, checkpoints: checkpoints);
    final totalShown = shown.length + _groupCheckpoints(checkpoints).length;
    final emptyLabel = l10n.t(
      _filter == ChatFileFilter.all
          ? L10nKey.studioFilesEmpty
          : L10nKey.studioFilesNoneOfKind,
    );
    final AsyncPanelState<_ChatFilesData> panelState = isLoading
        ? (hasAnyRaw
              ? AsyncPanelState.refreshing(payload)
              : const AsyncPanelState.loading())
        : error != null && !hasAnyRaw
        ? AsyncPanelState.error(error)
        : shown.isEmpty && checkpoints.isEmpty
        ? const AsyncPanelState.empty()
        : AsyncPanelState.ready(payload);

    Widget emptyView() => FolioEmptyState.compact(
      icon: BistreUiIcon.document,
      title: emptyLabel,
      actionLabel: _filter == ChatFileFilter.all
          ? null
          : l10n.t(L10nKey.studioFilesAll),
      actionKey: _filter == ChatFileFilter.all
          ? null
          : const ValueKey<String>('studio_files_reset_filter'),
      onAction: _filter == ChatFileFilter.all
          ? null
          : () => ctrl.setStudioFilesFilter(ChatFileFilter.all.name),
      padding: BistreSpacing.symV(6),
    );
    final content = bistreColumn(
      [
        bistreRow(
          [
            BistreDropdown<ChatFileFilter>(
              key: const ValueKey<String>('studio_files_filter_dropdown'),
              alignStart: true,
              semanticsLabel: l10n.t(L10nKey.studioTabFiles),
              reduceMotionOverride: ctrl.reduceMotionOverride,
              selected: _filter,
              onSelected: (v) => ctrl.setStudioFilesFilter(v.name),
              options: [
                for (final (v, k) in const [
                  (ChatFileFilter.all, L10nKey.studioFilesAll),
                  (ChatFileFilter.sent, L10nKey.studioFilesSent),
                  (ChatFileFilter.made, L10nKey.studioFilesMade),
                  (ChatFileFilter.edited, L10nKey.studioFilesEdited),
                ])
                  BistreDropdownOption(value: v, label: l10n.t(k)),
              ],
            ).align(AlignmentDirectional.centerStart).exp,
            if (totalShown > 0)
              InkText.caption(
                '$totalShown',
                color: theme.inkMuted,
                tabularFigures: true,
                singleLine: true,
              ),
          ],
          spacing: 8,
          max: true,
        ),
        FolioAsyncPanel<_ChatFilesData>(
          state: panelState,
          reduceMotionOverride: ctrl.reduceMotionOverride,
          skeletonVariant: FolioSkeletonVariant.listRows,
          emptyAnnouncement: emptyLabel,
          onRetry: _refresh,
          emptyBuilder: (_) => emptyView(),
          builder: (ctx, data) => data.files.isEmpty && data.checkpoints.isEmpty
              ? emptyView()
              : _buildItems(ctx, ctrl, data),
        ),
      ],
      spacing: BistreSpacing.s12,
      max: true,
    );
    if (widget.embedded) return content;
    return ScrollEdgeFade.singleChild(
      fadeColor: theme.bgSurface,
      padding: const EdgeInsetsDirectional.all(14),
      child: content,
    );
  }

  Widget _buildFileGroupRow(BuildContext context, _FileChangesetGroup group) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final cp = group.latest;
    final accent = group.allCreated ? theme.statusOk : theme.accentBrass;
    final range = resolveCheckpointLineRange(
      cp,
      ctrl.toolApprovalController.toolActivities,
      ctrl.visibleBranchNodes,
    );
    final meta = l10n.joinMeta(<String>[
      if (group.checkpoints.length > 1) '${group.checkpoints.length}x',
      if (cp.createdAtMs > 0)
        l10n.formatClockTime(
          DateTime.fromMillisecondsSinceEpoch(cp.createdAtMs),
          use24Hour: MediaQuery.maybeAlwaysUse24HourFormatOf(context) ?? false,
        ),
      if (range.isNotEmpty) range,
    ]);
    final hasDiff = group.combinedDiff.isNotEmpty;
    final expanded = hasDiff && _expandedDiffIds.contains(cp.id);

    final headerContent = BistreSpacing.xy(4, 6).pad(
      bistreColumn(
        [
          bistreRow(
            [
              (group.allCreated ? BistreUiIcon.document : BistreUiIcon.edit)
                  .glyph(13, accent),
              InkText(
                group.filePath,
                role: InkTextRole.labelStrong,
                fontWeight: expanded ? FontWeight.w600 : FontWeight.w500,
                color: theme.inkPrimary,
                singleLine: true,
                textDirection: TextDirection.ltr,
              ).exp,
              if (hasDiff) ...[
                InkText.caption(
                  l10n.t(L10nKey.toolDiffAdded, {'count': group.added}),
                  color: theme.statusOk,
                  tabularFigures: true,
                  singleLine: true,
                ),
                InkText.caption(
                  l10n.t(L10nKey.toolDiffRemoved, {'count': group.removed}),
                  color: theme.statusErr,
                  tabularFigures: true,
                  singleLine: true,
                ),
                VSyncDisclosureChevron(
                  open: expanded,
                  size: 11,
                  color: expanded ? theme.inkSecondary : theme.inkMuted,
                  reduceMotionOverride: ctrl.reduceMotionOverride,
                ),
              ],
            ],
            spacing: 7,
            max: true,
          ),
          BistreSpacing.only(s: 20).pad(
            bistreWrap(
              [
                InkText.caption(
                  l10n.t(
                    group.allCreated
                        ? L10nKey.studioFilesMade
                        : L10nKey.studioFilesEdited,
                  ),
                  color: accent,
                ),
                if (meta.isNotEmpty)
                  InkText.caption(
                    meta,
                    color: theme.inkMuted,
                    tabularFigures: true,
                  ),
              ],
              spacing: 8,
              runSpacing: 2,
              center: true,
            ),
          ),
        ],
        spacing: 3,
        max: true,
        start: true,
      ),
    );

    final header = hasDiff
        ? BistreInteractive(
            key: ValueKey<String>('checkpoint_diff_toggle_${cp.id}'),
            semanticsLabel: group.filePath,
            selected: expanded,
            expanded: expanded,
            onTap: () => _openGroupDiff(group),
            builder: (_, hovered, _) => bistrePanel(
              hovered
                  ? theme.hoverTint
                  : (expanded
                        ? (theme.reducedEffects
                              ? theme.bgElevated
                              : theme.bgElevated.withValues(alpha: 0.55))
                        : null),
              radius: BistreRadius.control,
              child: headerContent,
            ),
          )
        : headerContent;

    return BistreSpacing.symV(4).pad(
      bistreColumn(
        [
          header,
          BistreSpacing.only(s: 24, t: 2, b: 4).pad(
            bistreWrap([
              EngravedButton(
                label: l10n.t(L10nKey.studioCommentAdd),
                compact: true,
                onPressed: () => ctrl.attachmentController
                    .attachInlineFileComment(group.filePath, range),
              ),
              EngravedButton(
                key: ValueKey<String>('checkpoint_rewind_${cp.id}'),
                label: l10n.t(L10nKey.toolRewind),
                compact: true,
                leading: BistreUiIcon.rewind.glyph(12, theme.inkSecondary),
                onPressed: () => ctrl.openRewindMenu(checkpointId: cp.id),
              ),
            ], spacing: 6),
          ),
          DisclosureReveal(
            open: expanded,
            reduceMotionOverride: ctrl.reduceMotionOverride,
            childBuilder: (_) => BistreSpacing.only(t: 4, b: 4).pad(
              DecoratedBox(
                decoration: BoxDecoration(
                  border: BorderDirectional(
                    start: BorderSide(color: theme.accentBrass, width: 2),
                  ),
                ),
                child: BistreSpacing.only(s: 8).pad(
                  ToolDiffViewer(
                    diffText: group.combinedDiff,
                    callId: cp.id,
                    maxHeight: 240,
                  ),
                ),
              ),
            ),
          ),
        ],
        spacing: 2,
        max: true,
        start: true,
      ),
    );
  }
}
