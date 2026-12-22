import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_dropdown.dart';
import '../../design/motion/scroll_edge_fade.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/folio_async_panel.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../chat/feed/folio_message_feed.dart'
    show attachmentIconFor, middleEllipsis;
import '../chat/timeline/tool_timeline_view.dart';
import '../shell/controller/folio_controller.dart';

/// Pre-image digest sentinel written by core `fs_write` for newly created workspace files.
const String kAbsentFileDigest = 'absent';

/// Which files the Files tab shows.
enum ChatFileFilter { all, sent, made, edited }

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

  ChatFileFilter get _filter => switch (widget.controller.studioFilesFilter) {
    'sent' => ChatFileFilter.sent,
    'made' => ChatFileFilter.made,
    'edited' => ChatFileFilter.edited,
    _ => ChatFileFilter.all,
  };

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
      if (mounted) setState(() => _loadedDiffs[checkpointId] = diff);
    } catch (e) {
      widget.controller.noteNonFatal('checkpoint_diff', e);
      if (mounted) setState(() => _loadedDiffs[checkpointId] = null);
    } finally {
      _loadingDiffIds.remove(checkpointId);
    }
  }

  Widget _buildItems(
    BuildContext context,
    FolioController ctrl,
    ({List<EngineChatFile> files, List<EngineCheckpoint> checkpoints}) data,
  ) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    mainAxisSize: MainAxisSize.min,
    children: [
      for (final f in data.files) ...[
        _chatFileRow(
          BistreTheme.of(context),
          BistreLocalizations.of(context),
          f,
          onOpen: () => ctrl.openSentAttachment(f.attachment),
          onShowInChat: () {
            final threadId = ctrl.activeThread?.id;
            if (threadId != null) {
              unawaited(ctrl.revealNode(threadId, f.nodeId));
            }
          },
        ),
        const SizedBox(height: BistreSpacing.s8),
      ],
      for (final cp in data.checkpoints) ...[
        _buildCheckpointCard(context, cp),
        const SizedBox(height: BistreSpacing.s8),
      ],
    ],
  );
  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final shown = <EngineChatFile>[
      for (final f in ctrl.chatFiles)
        if (switch (_filter) {
          ChatFileFilter.all => true,
          ChatFileFilter.sent => f.fromUser,
          ChatFileFilter.made => !f.fromUser,
          ChatFileFilter.edited => false,
        })
          f,
    ];
    final checkpoints = switch (_filter) {
      ChatFileFilter.all => ctrl.checkpoints,
      ChatFileFilter.sent => const <EngineCheckpoint>[],
      ChatFileFilter.made =>
        ctrl.checkpoints
            .where((cp) => cp.preHashBlake3 == kAbsentFileDigest)
            .toList(),
      ChatFileFilter.edited =>
        ctrl.checkpoints
            .where((cp) => cp.preHashBlake3 != kAbsentFileDigest)
            .toList(),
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
    final AsyncPanelState<
      ({List<EngineChatFile> files, List<EngineCheckpoint> checkpoints})
    >
    panelState;
    if (isLoading && !hasAnyRaw) {
      panelState = const AsyncPanelState.loading();
    } else if (isLoading && hasAnyRaw) {
      panelState = AsyncPanelState.refreshing(payload);
    } else if (error != null && !hasAnyRaw) {
      panelState = AsyncPanelState.error(error);
    } else if (shown.isEmpty && checkpoints.isEmpty) {
      panelState = const AsyncPanelState.empty();
    } else {
      panelState = AsyncPanelState.ready(payload);
    }

    Widget emptyCard() => FolioSurface(
      tone: FolioTone.elevated,
      padding: const EdgeInsetsDirectional.all(14),
      child: InkText.compact(emptyLabel, color: theme.inkSecondary),
    );
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        BistreDropdown<ChatFileFilter>(
          key: const ValueKey<String>('studio_files_filter_dropdown'),
          alignStart: true,
          semanticsLabel: l10n.t(L10nKey.studioTabFiles),
          selected: _filter,
          onSelected: (v) => ctrl.setStudioFilesFilter(v.name),
          options: <BistreDropdownOption<ChatFileFilter>>[
            for (final (v, k) in const <(ChatFileFilter, L10nKey)>[
              (ChatFileFilter.all, L10nKey.studioFilesAll),
              (ChatFileFilter.sent, L10nKey.studioFilesSent),
              (ChatFileFilter.made, L10nKey.studioFilesMade),
              (ChatFileFilter.edited, L10nKey.studioFilesEdited),
            ])
              BistreDropdownOption<ChatFileFilter>(value: v, label: l10n.t(k)),
          ],
        ).align(AlignmentDirectional.centerStart),
        const SizedBox(height: BistreSpacing.s12),
        FolioAsyncPanel<
          ({List<EngineChatFile> files, List<EngineCheckpoint> checkpoints})
        >(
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

  Widget _buildCheckpointCard(BuildContext context, EngineCheckpoint cp) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final isCreated = cp.preHashBlake3 == kAbsentFileDigest;
    final accent = isCreated ? theme.statusOk : theme.accentBrass;
    final range = resolveCheckpointLineRange(
      cp,
      widget.controller.toolActivities,
      widget.controller.visibleBranchNodes,
    );
    final meta = l10n.joinMeta(<String>[
      if (cp.createdAtMs > 0)
        l10n.formatClockTime(
          DateTime.fromMillisecondsSinceEpoch(cp.createdAtMs),
          use24Hour: MediaQuery.maybeAlwaysUse24HourFormatOf(context) ?? false,
        ),
      if (range.isNotEmpty) range,
    ]);
    final diff = _diffForCheckpoint(cp);
    final hasDiff = diff != null && diff.trim().isNotEmpty;
    final counts = hasDiff ? memoizedDiffLineCounts(cp.id, diff) : null;
    final expanded = hasDiff && _expandedDiffIds.contains(cp.id);
    return FolioSurface(
      tone: FolioTone.elevated,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              (isCreated ? BistreUiIcon.document : BistreUiIcon.edit).glyph(
                13,
                accent,
              ),
              const SizedBox(width: 7),
              InkText.label(
                cp.filePath,
                singleLine: true,
                textDirection: TextDirection.ltr,
              ).exp,
            ],
          ),
          const SizedBox(height: 4),
          Wrap(
            spacing: 8,
            runSpacing: 2,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              InkText.caption(
                l10n.t(
                  isCreated
                      ? L10nKey.studioFilesMade
                      : L10nKey.studioFilesEdited,
                ),
                color: accent,
              ),
              if (counts != null) ...[
                InkText.caption(
                  l10n.t(L10nKey.toolDiffAdded, {'count': counts.added}),
                  color: theme.statusOk,
                ),
                InkText.caption(
                  l10n.t(L10nKey.toolDiffRemoved, {'count': counts.removed}),
                  color: theme.statusErr,
                ),
              ],
              if (meta.isNotEmpty) InkText.caption(meta),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              if (hasDiff)
                EngravedButton(
                  key: ValueKey<String>('checkpoint_diff_toggle_${cp.id}'),
                  label: l10n.t(
                    expanded
                        ? L10nKey.studioFilesHideDiff
                        : L10nKey.studioFilesShowDiff,
                  ),
                  compact: true,
                  leading: BistreUiIcon.code.glyph(12, theme.inkSecondary),
                  onPressed: () => setState(() {
                    if (!_expandedDiffIds.remove(cp.id)) {
                      _expandedDiffIds.add(cp.id);
                    }
                  }),
                ),
              EngravedButton(
                label: l10n.t(L10nKey.studioCommentAdd),
                compact: true,
                onPressed: () => widget.controller.attachInlineFileComment(
                  cp.filePath,
                  range,
                ),
              ),
              EngravedButton(
                key: ValueKey<String>('checkpoint_rewind_${cp.id}'),
                label: l10n.t(L10nKey.toolRewind),
                compact: true,
                leading: BistreUiIcon.rewind.glyph(12, theme.inkSecondary),
                onPressed: () =>
                    widget.controller.openRewindMenu(checkpointId: cp.id),
              ),
            ],
          ),
          if (expanded) ...[
            const SizedBox(height: 8),
            ToolDiffViewer(diffText: diff, callId: cp.id, maxHeight: 240),
          ],
        ],
      ),
    );
  }
}

/// One sent or made file: its type, name, size and kind, Open, and Show in chat.
Widget _chatFileRow(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  EngineChatFile file, {
  required VoidCallback onOpen,
  required VoidCallback onShowInChat,
}) => FolioSurface(
  tone: FolioTone.elevated,
  borderRadius: 8,
  padding: BistreSpacing.steb(10, 6, 4, 6),
  child: Row(
    children: [
      attachmentIconFor(file.mimeType, file.name).glyph(14, theme.accentBrass),
      const SizedBox(width: 8),
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          InkText.label(middleEllipsis(file.name, max: 40), singleLine: true),
          InkText.caption(
            l10n.joinMeta(<String>[
              l10n.t(
                file.fromUser
                    ? L10nKey.studioFilesSent
                    : L10nKey.studioFilesMade,
              ),
              if (file.sizeBytes > 0) l10n.fileSize(file.sizeBytes),
            ]),
          ),
        ],
      ).exp,
      BistreIconButton(
        icon: BistreUiIcon.eye,
        size: 13,
        semanticsLabel: l10n.t(L10nKey.studioFilesOpen, {'name': file.name}),
        onPressed: onOpen,
      ),
      BistreIconButton(
        icon: BistreUiIcon.chat,
        size: 13,
        semanticsLabel: l10n.t(L10nKey.studioFilesShowInChat),
        onPressed: onShowInChat,
      ),
    ],
  ),
);

final RegExp _reUnifiedHunk = RegExp(r'@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@');

String _formatLineSpan(int start, int end) {
  final s = start < 1 ? 1 : start, e = end < s ? s : end;
  return s == e ? 'L$s' : 'L$s-L$e';
}

String? _rangeFromDiffText(String? diff) {
  final match = diff == null || diff.isEmpty
      ? null
      : _reUnifiedHunk.firstMatch(diff);
  final start = match == null ? null : int.tryParse(match.group(1) ?? '');
  if (start == null || start < 1) return null;
  final count = int.tryParse(match!.group(2) ?? '') ?? 1;
  return _formatLineSpan(start, count <= 1 ? start : start + count - 1);
}

String? _rangeFromArgsJson(String rawJson, {String? requiredPath}) {
  if (rawJson.trim().isEmpty) return null;
  Object? decoded;
  try {
    decoded = jsonDecode(rawJson);
  } on FormatException {
    return null;
  }
  if (decoded is! Map<String, Object?>) return null;
  final map = decoded;
  if (requiredPath != null) {
    final argPath = (map['path'] ?? map['file_path'] ?? map['file'])
        ?.toString()
        .replaceAll(r'\', '/');
    final normTarget = requiredPath.replaceAll(r'\', '/');
    if (argPath == null ||
        (argPath != normTarget && !argPath.endsWith('/$normTarget'))) {
      return null;
    }
  }
  int? numField(List<String> keys) {
    for (final k in keys) {
      final v = map[k];
      final n = v is num ? v.toInt() : (v is String ? int.tryParse(v) : null);
      if (n != null) return n;
    }
    return null;
  }

  final start = numField(const <String>[
    'start_line',
    'line_start',
    'startLine',
    'offset',
    'line',
  ]);
  if (start == null || start < 1) return null;
  final end = numField(const <String>['end_line', 'line_end', 'endLine']);
  if (end != null && end >= start) return _formatLineSpan(start, end);
  final limit = numField(const <String>['limit', 'lines', 'count']);
  if (limit != null && limit > 0) {
    return _formatLineSpan(start, start + limit - 1);
  }
  return _formatLineSpan(start, start);
}

/// Derives actual read/edited line bounds for [cp] from live tool activities or committed
/// tool nodes (`A-155`), returning `''` when no explicit line bounds exist.
String resolveCheckpointLineRange(
  EngineCheckpoint cp,
  List<ToolActivityEntry> activities,
  List<EngineNode> nodes,
) {
  for (final entry in activities.reversed) {
    if (entry.checkpointId == cp.id) {
      final r =
          _rangeFromDiffText(entry.diffText) ??
          _rangeFromArgsJson(entry.argumentsJson);
      if (r != null) return r;
    }
  }
  final normPath = cp.filePath.replaceAll(r'\', '/');
  for (final entry in activities.reversed) {
    final r =
        _rangeFromArgsJson(entry.argumentsJson, requiredPath: normPath) ??
        (entry.argumentsJson.replaceAll(r'\', '/').contains(normPath)
            ? _rangeFromDiffText(entry.diffText)
            : null);
    if (r != null) return r;
  }
  for (final node in nodes.reversed) {
    final content = node.content;
    if (content.isEmpty || !content.replaceAll(r'\', '/').contains(normPath)) {
      continue;
    }
    final r =
        _rangeFromDiffText(content) ??
        _rangeFromArgsJson(content, requiredPath: normPath);
    if (r != null) return r;
  }
  return '';
}
