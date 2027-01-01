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
import 'studio_telemetry_widgets.dart';

export 'chat_files_helpers.dart'
    show ChatFileFilter, kAbsentFileDigest, resolveCheckpointLineRange;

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
      ChatFileFilter.values.asNameMap()[widget
          .controller
          .settingsController
          .studioFilesFilter] ??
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
    unawaited(widget.controller.libraryController.refreshChatFiles());
    unawaited(widget.controller.libraryController.refreshCheckpoints());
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

  void _toggleGroupDiff(FileChangesetGroup group) {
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
    List<EngineChatFile> files,
    List<FileChangesetGroup> groups,
  ) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final rows = <Widget>[
      for (final f in files)
        buildChatFileRow(
          theme,
          l10n,
          f,
          onOpen: () =>
              ctrl.threadTransferController.openSentAttachment(f.attachment),
          onShowInChat: () {
            if (ctrl.activeThread?.id case final threadId?) {
              unawaited(
                ctrl.threadBranchController.revealNode(threadId, f.nodeId),
              );
            }
          },
        ),
      for (final group in groups)
        _FileChangesetRow(
          controller: ctrl,
          group: group,
          expanded:
              group.combinedDiff.isNotEmpty &&
              _expandedDiffIds.contains(group.latest.id),
          onToggle: () => _toggleGroupDiff(group),
        ),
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
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final lib = ctrl.libraryController;
    final shown = filterStudioChatFiles(lib.chatFiles, _filter);
    final groups = groupStudioCheckpoints(
      filterStudioCheckpoints(ctrl.checkpoints, _filter),
      _diffForCheckpoint,
    );
    final isLoading = lib.chatFilesLoading || lib.checkpointsLoading;
    final error = lib.chatFilesError ?? lib.checkpointsError;
    final hasAnyRaw = lib.chatFiles.isNotEmpty || ctrl.checkpoints.isNotEmpty;
    final payload = (files: shown, groups: groups);
    final totalShown = shown.length + groups.length;
    final emptyLabel = l10n.t(
      _filter == ChatFileFilter.all
          ? L10nKey.studioFilesEmpty
          : L10nKey.studioFilesNoneOfKind,
    );
    final AsyncPanelState<
      ({List<EngineChatFile> files, List<FileChangesetGroup> groups})
    >
    panelState = isLoading
        ? (hasAnyRaw
              ? AsyncPanelState.refreshing(payload)
              : const AsyncPanelState.loading())
        : error != null && !hasAnyRaw
        ? AsyncPanelState.error(error)
        : totalShown == 0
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
          : () => ctrl.settingsController.setStudioFilesFilter(
              ChatFileFilter.all.name,
            ),
      padding: BistreSpacing.symV(6),
    );

    final content = RepaintBoundary(
      child: bistreColumn(
        [
          bistreRow(
            [
              BistreDropdown<ChatFileFilter>(
                key: const ValueKey<String>('studio_files_filter_dropdown'),
                alignStart: true,
                searchable: true,
                semanticsLabel: l10n.t(L10nKey.studioTabFiles),
                reduceMotionOverride: ctrl.reduceMotionOverride,
                selected: _filter,
                onSelected: (v) =>
                    ctrl.settingsController.setStudioFilesFilter(v.name),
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
                StudioLtrMetricText('$totalShown', color: theme.inkMuted),
            ],
            spacing: 8,
            max: true,
          ),
          FolioAsyncPanel<
            ({List<EngineChatFile> files, List<FileChangesetGroup> groups})
          >(
            state: panelState,
            reduceMotionOverride: ctrl.reduceMotionOverride,
            skeletonVariant: FolioSkeletonVariant.listRows,
            emptyAnnouncement: emptyLabel,
            onRetry: _refresh,
            emptyBuilder: (_) => emptyView(),
            builder: (ctx, data) => data.files.isEmpty && data.groups.isEmpty
                ? emptyView()
                : _buildItems(ctx, ctrl, data.files, data.groups),
          ),
        ],
        spacing: BistreSpacing.s12,
        max: true,
      ),
    );
    if (widget.embedded) return content;
    return ScrollEdgeFade.singleChild(
      fadeColor: theme.bgSurface,
      padding: const EdgeInsetsDirectional.all(14),
      child: content,
    );
  }
}

class _FileChangesetRow extends StatelessWidget {
  const _FileChangesetRow({
    required this.controller,
    required this.group,
    required this.expanded,
    required this.onToggle,
  });

  final FolioController controller;
  final FileChangesetGroup group;
  final bool expanded;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final cp = group.latest;
    final accent = group.allCreated ? theme.statusOk : theme.accentBrass;
    final range = resolveCheckpointLineRange(
      cp,
      controller.toolApprovalController.toolActivities,
      controller.visibleBranchNodes,
    );
    final meta = l10n.joinMeta(<String>[
      if (group.checkpoints.length > 1) '${group.checkpoints.length}x',
      if (cp.createdAtMs > 0)
        formatStudioClockTime(context, l10n, cp.createdAtMs),
      if (range.isNotEmpty) range,
    ]);
    final hasDiff = group.combinedDiff.isNotEmpty;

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
                StudioLtrMetricText(
                  l10n.t(L10nKey.toolDiffAdded, {'count': group.added}),
                  color: theme.statusOk,
                ),
                StudioLtrMetricText(
                  l10n.t(L10nKey.toolDiffRemoved, {'count': group.removed}),
                  color: theme.statusErr,
                ),
                VSyncDisclosureChevron(
                  open: expanded,
                  size: 16,
                  color: expanded ? theme.inkSecondary : theme.inkMuted,
                  reduceMotionOverride: controller.reduceMotionOverride,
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
                  StudioLtrMetricText(meta, color: theme.inkMuted),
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
            onTap: onToggle,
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
            bistreWrap(
              [
                EngravedButton(
                  label: l10n.t(L10nKey.studioCommentAdd),
                  compact: true,
                  onPressed: () => controller.attachmentController
                      .attachInlineFileComment(group.filePath, range),
                ),
                EngravedButton(
                  key: ValueKey<String>('checkpoint_rewind_${cp.id}'),
                  label: l10n.t(L10nKey.toolRewind),
                  compact: true,
                  leading: BistreUiIcon.rewind.glyph(12, theme.inkSecondary),
                  onPressed: () => controller.settingsController.openRewindMenu(
                    checkpointId: cp.id,
                  ),
                ),
              ],
              spacing: 6,
              center: true,
            ),
          ),
          DisclosureReveal(
            open: expanded,
            reduceMotionOverride: controller.reduceMotionOverride,
            childBuilder: (_) => BistreSpacing.only(t: 4, b: 4).pad(
              DecoratedBox(
                decoration: BoxDecoration(
                  color: theme.bgSurface,
                  borderRadius: BistreRadius.chip,
                  border: Border.all(
                    color: theme.reducedEffects
                        ? theme.borderControl
                        : theme.borderHairline,
                  ),
                ),
                child: BistreSpacing.xy(8, 6).pad(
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
