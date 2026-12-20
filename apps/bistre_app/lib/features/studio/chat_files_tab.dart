import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_dropdown.dart';
import '../../design/motion/scroll_edge_fade.dart';
import '../../design/primitives/bistre_icons.dart';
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
/// keeps its hashes, Comment in chat, and Rewind. Web pages stay in Sources.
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
  ChatFileFilter _filter = ChatFileFilter.all;

  @override
  void initState() {
    super.initState();
    unawaited(widget.controller.refreshChatFiles());
    unawaited(widget.controller.refreshCheckpoints());
  }

  /// The first 8 characters of the file's hash before and after the edit.
  static String _hashPair(EngineCheckpoint cp) {
    String short(String hash) => hash.length <= 8 ? hash : hash.substring(0, 8);
    return '${short(cp.preHashBlake3)} -> ${short(cp.postHashBlake3)}';
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final files = ctrl.chatFiles;
    final shown = <EngineChatFile>[
      for (final f in files)
        if (switch (_filter) {
          ChatFileFilter.all => true,
          ChatFileFilter.sent => f.fromUser,
          ChatFileFilter.made => !f.fromUser,
          ChatFileFilter.edited => false,
        })
          f,
    ];
    final createdCheckpoints = <EngineCheckpoint>[
      for (final cp in ctrl.checkpoints)
        if (cp.preHashBlake3 == kAbsentFileDigest) cp,
    ];
    final editedCheckpoints = <EngineCheckpoint>[
      for (final cp in ctrl.checkpoints)
        if (cp.preHashBlake3 != kAbsentFileDigest) cp,
    ];
    final checkpoints = switch (_filter) {
      ChatFileFilter.all => ctrl.checkpoints,
      ChatFileFilter.sent => const <EngineCheckpoint>[],
      ChatFileFilter.made => createdCheckpoints,
      ChatFileFilter.edited => editedCheckpoints,
    };
    final empty = shown.isEmpty && checkpoints.isEmpty;
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: BistreDropdown<ChatFileFilter>(
            key: const ValueKey<String>('studio_files_filter_dropdown'),
            alignStart: true,
            semanticsLabel: l10n.t(L10nKey.studioTabFiles),
            selected: _filter,
            onSelected: (v) => setState(() => _filter = v),
            options: <BistreDropdownOption<ChatFileFilter>>[
              BistreDropdownOption<ChatFileFilter>(
                value: ChatFileFilter.all,
                label: l10n.t(L10nKey.studioFilesAll),
              ),
              BistreDropdownOption<ChatFileFilter>(
                value: ChatFileFilter.sent,
                label: l10n.t(L10nKey.studioFilesSent),
              ),
              BistreDropdownOption<ChatFileFilter>(
                value: ChatFileFilter.made,
                label: l10n.t(L10nKey.studioFilesMade),
              ),
              BistreDropdownOption<ChatFileFilter>(
                value: ChatFileFilter.edited,
                label: l10n.t(L10nKey.studioFilesEdited),
              ),
            ],
          ),
        ),
        const SizedBox(height: BistreSpacing.s12),
        if (empty)
          FolioSurface(
            tone: FolioTone.elevated,
            padding: const EdgeInsetsDirectional.all(14),
            child: InkText(
              l10n.t(
                _filter == ChatFileFilter.all
                    ? L10nKey.studioFilesEmpty
                    : L10nKey.studioFilesNoneOfKind,
              ),
              role: InkTextRole.bodyCompact,
              color: theme.inkSecondary,
            ),
          ),
        for (final f in shown) ...[
          _ChatFileRow(
            file: f,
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
        for (final cp in checkpoints) ...[
          FolioSurface(
            tone: FolioTone.elevated,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    BistreIcon(
                      cp.preHashBlake3 == kAbsentFileDigest
                          ? BistreUiIcon.document
                          : BistreUiIcon.edit,
                      size: 13,
                      color: cp.preHashBlake3 == kAbsentFileDigest
                          ? theme.statusOk
                          : theme.accentBrass,
                    ),
                    const SizedBox(width: 7),
                    Expanded(
                      child: InkText(
                        cp.filePath,
                        role: InkTextRole.labelStrong,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                if (cp.preHashBlake3 == kAbsentFileDigest)
                  Row(
                    children: [
                      InkText(
                        l10n.t(L10nKey.studioFilesMade),
                        role: InkTextRole.captionMeta,
                        color: theme.statusOk,
                      ),
                      const SizedBox(width: 8),
                      InkText(
                        cp.postHashBlake3.length <= 8
                            ? cp.postHashBlake3
                            : cp.postHashBlake3.substring(0, 8),
                        role: InkTextRole.captionMeta,
                        color: theme.inkMuted,
                      ),
                    ],
                  )
                else
                  InkText(
                    _hashPair(cp),
                    role: InkTextRole.captionMeta,
                    color: theme.inkMuted,
                  ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    EngravedButton(
                      label: l10n.t(L10nKey.studioCommentAdd),
                      compact: true,
                      onPressed: () {
                        final range = resolveCheckpointLineRange(
                          cp,
                          ctrl.toolActivities,
                          ctrl.visibleBranchNodes,
                        );
                        ctrl.attachInlineFileComment(cp.filePath, range);
                      },
                    ),
                    EngravedButton(
                      label: l10n.t(L10nKey.toolRewind),
                      compact: true,
                      leading: BistreIcon(
                        BistreUiIcon.rewind,
                        size: 12,
                        color: theme.inkSecondary,
                      ),
                      onPressed: () => unawaited(ctrl.rewindCheckpoint(cp.id)),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: BistreSpacing.s8),
        ],
      ],
    );
    if (widget.embedded) return content;
    return ScrollEdgeFade(
      fadeColor: theme.bgSurface,
      child: SingleChildScrollView(
        padding: const EdgeInsetsDirectional.all(14),
        child: content,
      ),
    );
  }
}

/// One sent or made file: its type, name, size and kind, Open, and Show in chat.
class _ChatFileRow extends StatelessWidget {
  const _ChatFileRow({
    required this.file,
    required this.onOpen,
    required this.onShowInChat,
  });

  final EngineChatFile file;
  final VoidCallback onOpen;
  final VoidCallback onShowInChat;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return FolioSurface(
      tone: FolioTone.elevated,
      borderRadius: 8,
      padding: const EdgeInsetsDirectional.fromSTEB(10, 6, 4, 6),
      child: Row(
        children: [
          BistreIcon(
            attachmentIconFor(file.mimeType, file.name),
            size: 14,
            color: theme.accentBrass,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                InkText(
                  middleEllipsis(file.name, max: 40),
                  role: InkTextRole.labelStrong,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                InkText(
                  l10n.joinMeta(<String>[
                    l10n.t(
                      file.fromUser
                          ? L10nKey.studioFilesSent
                          : L10nKey.studioFilesMade,
                    ),
                    if (file.sizeBytes > 0) l10n.fileSize(file.sizeBytes),
                  ]),
                  role: InkTextRole.captionMeta,
                  color: theme.inkMuted,
                ),
              ],
            ),
          ),
          BistreIconButton(
            icon: BistreUiIcon.eye,
            size: 13,
            semanticsLabel: l10n.t(L10nKey.studioFilesOpen, <String, Object?>{
              'name': file.name,
            }),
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
  }
}

final RegExp _reUnifiedHunk = RegExp(r'@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@');

String _formatLineSpan(int start, int end) {
  final safeStart = start < 1 ? 1 : start;
  final safeEnd = end < safeStart ? safeStart : end;
  return safeStart == safeEnd ? 'L$safeStart' : 'L$safeStart-L$safeEnd';
}

String? _rangeFromDiffText(String? diff) {
  if (diff == null || diff.isEmpty) return null;
  final match = _reUnifiedHunk.firstMatch(diff);
  if (match == null) return null;
  final start = int.tryParse(match.group(1) ?? '');
  if (start == null || start < 1) return null;
  final count = int.tryParse(match.group(2) ?? '') ?? 1;
  final end = count <= 1 ? start : start + count - 1;
  return _formatLineSpan(start, end);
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
      if (v is num) return v.toInt();
      if (v is String) {
        final parsed = int.tryParse(v);
        if (parsed != null) return parsed;
      }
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
    final exactCp = entry.checkpointId == cp.id;
    if (exactCp) {
      final fromDiff = _rangeFromDiffText(entry.diffText);
      if (fromDiff != null) return fromDiff;
      final fromArgs = _rangeFromArgsJson(entry.argumentsJson);
      if (fromArgs != null) return fromArgs;
    }
  }
  final normPath = cp.filePath.replaceAll(r'\', '/');
  for (final entry in activities.reversed) {
    final fromArgs = _rangeFromArgsJson(
      entry.argumentsJson,
      requiredPath: normPath,
    );
    if (fromArgs != null) return fromArgs;
    if (entry.argumentsJson.replaceAll(r'\', '/').contains(normPath)) {
      final fromDiff = _rangeFromDiffText(entry.diffText);
      if (fromDiff != null) return fromDiff;
    }
  }
  for (final node in nodes.reversed) {
    final content = node.content;
    if (content.isEmpty || !content.replaceAll(r'\', '/').contains(normPath)) {
      continue;
    }
    final fromDiff = _rangeFromDiffText(content);
    if (fromDiff != null) return fromDiff;
    final fromArgs = _rangeFromArgsJson(content, requiredPath: normPath);
    if (fromArgs != null) return fromArgs;
  }
  return '';
}
