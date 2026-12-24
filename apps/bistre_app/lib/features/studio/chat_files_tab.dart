import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_dropdown.dart';
import '../../design/controls/press_feedback.dart';
import '../../design/motion/scroll_edge_fade.dart';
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

/// Studio > Files: every file of the open chat (the ones you sent, the ones replies and
/// tools made, and the workspace files the agent edited), newest first, filtered by kind.
/// A sent or made file opens its preview and can be found in the chat; an edited file
/// keeps its status, timestamp, Comment in chat, and Rewind. Web pages stay in Sources.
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
    if (widget.controller.chatFiles.isEmpty &&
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
    for (final e in widget.controller.toolActivities.reversed) {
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
      final diff = await widget.controller.loadCheckpointDiff(checkpointId);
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

  void _openGroupDiff(BuildContext context, _FileChangesetGroup group) {
    if (group.combinedDiff.isEmpty) return;
    final ctrl = widget.controller;
    final wide =
        MediaQuery.sizeOf(context).width >= BistreBreakpoints.inspectorDock;
    if (wide) {
      ctrl.openSplitDiff(
        SplitDiffTarget(
          filePath: group.filePath,
          diffText: group.combinedDiff,
          callId: group.latest.id,
          checkpointId: group.latest.id,
        ),
      );
      return;
    }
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
    final groups = _groupCheckpoints(data.checkpoints);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      spacing: BistreSpacing.s8,
      children: [
        for (final f in data.files)
          buildChatFileRow(
            BistreTheme.of(context),
            BistreLocalizations.of(context),
            f,
            onOpen: () => ctrl.openSentAttachment(f.attachment),
            onShowInChat: () {
              if (ctrl.activeThread?.id case final threadId?) {
                unawaited(ctrl.revealNode(threadId, f.nodeId));
              }
            },
          ),
        for (final group in groups) _buildFileGroupCard(context, group),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final shown = switch (_filter) {
      ChatFileFilter.all => ctrl.chatFiles,
      ChatFileFilter.sent => ctrl.chatFiles.where((f) => f.fromUser).toList(),
      ChatFileFilter.made => ctrl.chatFiles.where((f) => !f.fromUser).toList(),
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
    final isLoading = ctrl.chatFilesLoading || ctrl.checkpointsLoading;
    final error = ctrl.chatFilesError ?? ctrl.checkpointsError;
    final hasAnyRaw = ctrl.chatFiles.isNotEmpty || ctrl.checkpoints.isNotEmpty;
    final payload = (files: shown, checkpoints: checkpoints);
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

    Widget emptyCard() => FolioSurface(
      tone: FolioTone.elevated,
      padding: const EdgeInsetsDirectional.all(14),
      child: InkText.compact(emptyLabel, color: theme.inkSecondary),
    );
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: BistreSpacing.s12,
      children: [
        BistreDropdown<ChatFileFilter>(
          key: const ValueKey<String>('studio_files_filter_dropdown'),
          alignStart: true,
          semanticsLabel: l10n.t(L10nKey.studioTabFiles),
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
        ).align(AlignmentDirectional.centerStart),
        FolioAsyncPanel<_ChatFilesData>(
          state: panelState,
          skeletonStyle: FolioSkeletonStyle.cards,
          reduceMotionOverride: ctrl.reduceMotionOverride,
          wrapErrorInSurface: true,
          emptyAnnouncement: emptyLabel,
          onRetry: _refresh,
          emptyBuilder: (_) => emptyCard(),
          builder: (ctx, data) => data.files.isEmpty && data.checkpoints.isEmpty
              ? emptyCard()
              : _buildItems(ctx, ctrl, data),
        ),
      ],
    );
    if (widget.embedded) return content;
    return ScrollEdgeFade.singleChild(
      fadeColor: theme.bgSurface,
      padding: const EdgeInsetsDirectional.all(14),
      child: content,
    );
  }

  Widget _buildFileGroupCard(BuildContext context, _FileChangesetGroup group) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final cp = group.latest;
    final accent = group.allCreated ? theme.statusOk : theme.accentBrass;
    final range = resolveCheckpointLineRange(
      cp,
      ctrl.toolActivities,
      ctrl.visibleBranchNodes,
    );
    final meta = l10n.joinMeta(<String>[
      if (cp.createdAtMs > 0)
        l10n.formatClockTime(
          DateTime.fromMillisecondsSinceEpoch(cp.createdAtMs),
          use24Hour: MediaQuery.maybeAlwaysUse24HourFormatOf(context) ?? false,
        ),
      if (range.isNotEmpty) range,
    ]);
    final hasDiff = group.combinedDiff.isNotEmpty;
    final selected =
        ctrl.splitViewOpen && ctrl.splitDiffTarget?.filePath == group.filePath;
    final expanded = hasDiff && _expandedDiffIds.contains(cp.id);

    Widget btn(
      L10nKey k,
      VoidCallback onPressed, {
      Key? key,
      BistreUiIcon? icon,
    }) => EngravedButton(
      key: key,
      label: l10n.t(k),
      compact: true,
      leading: icon?.glyph(12, theme.inkSecondary),
      onPressed: onPressed,
    );

    final headerContent = BistreSpacing.xy(2, 2).pad(
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 4,
        children: [
          Row(
            spacing: 7,
            children: [
              (group.allCreated ? BistreUiIcon.document : BistreUiIcon.edit)
                  .glyph(13, accent),
              InkText.label(
                group.filePath,
                singleLine: true,
                textDirection: TextDirection.ltr,
              ).exp,
              if (hasDiff) ...[
                InkText.caption(
                  l10n.t(L10nKey.toolDiffAdded, {'count': group.added}),
                  color: theme.statusOk,
                ),
                InkText.caption(
                  l10n.t(L10nKey.toolDiffRemoved, {'count': group.removed}),
                  color: theme.statusErr,
                ),
              ],
            ],
          ),
          Wrap(
            spacing: 8,
            runSpacing: 2,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              InkText.caption(
                l10n.t(
                  group.allCreated
                      ? L10nKey.studioFilesMade
                      : L10nKey.studioFilesEdited,
                ),
                color: accent,
              ),
              if (meta.isNotEmpty) InkText.caption(meta),
            ],
          ),
        ],
      ),
    );
    final header = hasDiff
        ? PressableArea(
            key: ValueKey<String>('checkpoint_diff_toggle_${cp.id}'),
            label: group.filePath,
            selected: selected,
            onPressed: () => _openGroupDiff(context, group),
            child: headerContent,
          )
        : headerContent;

    final card = FolioSurface(
      tone: FolioTone.elevated,
      bordered: !selected,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 6,
        children: [
          header,
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              btn(
                L10nKey.studioCommentAdd,
                () => ctrl.attachInlineFileComment(group.filePath, range),
              ),
              btn(
                L10nKey.toolRewind,
                () => ctrl.openRewindMenu(checkpointId: cp.id),
                key: ValueKey<String>('checkpoint_rewind_${cp.id}'),
                icon: BistreUiIcon.rewind,
              ),
            ],
          ),
          if (expanded)
            ToolDiffViewer(
              diffText: group.combinedDiff,
              callId: cp.id,
              maxHeight: 240,
            ),
        ],
      ),
    );
    if (!selected) return card;
    return DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: bistreBox(
        radius: BistreRadius.circular(BistreRadius.r10),
        borderColor: theme.accentBrass,
      ),
      child: card,
    );
  }
}
