import 'dart:convert';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_action_row.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../chat/feed/folio_message_feed.dart'
    show attachmentIconFor, middleEllipsis;
import '../chat/timeline/tool_timeline_view.dart'
    show ToolActivityEntry, memoizedDiffLineCounts;
import 'studio_telemetry_widgets.dart';

/// Pre-image digest sentinel written by core `fs_write` for newly created workspace files.
const String kAbsentFileDigest = 'absent';

/// Which files the Files tab shows.
enum ChatFileFilter { all, sent, made, edited }

/// Grouped checkpoint changeset for one file path in `ChatFilesTab`.
typedef FileChangesetGroup = ({
  String filePath,
  List<EngineCheckpoint> checkpoints,
  EngineCheckpoint latest,
  bool allCreated,
  int added,
  int removed,
  String combinedDiff,
});

/// Filters chat file attachments by [filter].
List<EngineChatFile> filterStudioChatFiles(
  List<EngineChatFile> files,
  ChatFileFilter filter,
) => switch (filter) {
  ChatFileFilter.all => files,
  ChatFileFilter.sent => files.where((f) => f.fromUser).toList(),
  ChatFileFilter.made => files.where((f) => !f.fromUser).toList(),
  ChatFileFilter.edited => const <EngineChatFile>[],
};

/// Filters workspace checkpoints by [filter].
List<EngineCheckpoint> filterStudioCheckpoints(
  List<EngineCheckpoint> checkpoints,
  ChatFileFilter filter,
) => switch (filter) {
  ChatFileFilter.all => checkpoints,
  ChatFileFilter.sent => const <EngineCheckpoint>[],
  ChatFileFilter.made => [
    for (final cp in checkpoints)
      if (cp.preHashBlake3 == kAbsentFileDigest) cp,
  ],
  ChatFileFilter.edited => [
    for (final cp in checkpoints)
      if (cp.preHashBlake3 != kAbsentFileDigest) cp,
  ],
};

/// Groups checkpoints by trimmed file path and computes memoized diff counts.
List<FileChangesetGroup> groupStudioCheckpoints(
  List<EngineCheckpoint> list,
  String? Function(EngineCheckpoint cp) diffFor,
) {
  final byPath = <String, List<EngineCheckpoint>>{};
  for (final cp in list) {
    (byPath[cp.filePath.trim()] ??= <EngineCheckpoint>[]).add(cp);
  }
  return [
    for (final entry in byPath.entries)
      _buildChangesetGroup(entry.key, entry.value, diffFor),
  ];
}

FileChangesetGroup _buildChangesetGroup(
  String filePath,
  List<EngineCheckpoint> checkpoints,
  String? Function(EngineCheckpoint cp) diffFor,
) {
  var added = 0, removed = 0;
  final diffs = <String>[];
  for (final cp in checkpoints.reversed) {
    final diff = diffFor(cp);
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
    allCreated: checkpoints.every((c) => c.preHashBlake3 == kAbsentFileDigest),
    added: added,
    removed: removed,
    combinedDiff: diffs.join('\n'),
  );
}

/// Hairline row for a sent or generated chat file: icon, name, meta, Open, and Show in chat.
Widget buildChatFileRow(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  EngineChatFile file, {
  required VoidCallback onOpen,
  required VoidCallback onShowInChat,
  bool reduceMotionOverride = false,
}) => BistreActionRow(
  builder: (ctx, hovered, hasFocusWithin) {
    final isDesktop = isStudioDesktopWidth(ctx);
    final showActions = !isDesktop || hovered || hasFocusWithin;
    final kindLabel = l10n.t(
      file.fromUser ? L10nKey.studioFilesSent : L10nKey.studioFilesMade,
    );
    return bistrePanel(
      hovered ? theme.hoverTint : null,
      radius: BistreRadius.control,
      border: hasFocusWithin ? theme.accentBrass : null,
      padding: BistreSpacing.steb(4, 9, 2, 9),
      child: bistreRow(
        [
          attachmentIconFor(
            file.mimeType,
            file.name,
          ).glyph(14, theme.accentBrass),
          bistreColumn(
            [
              InkText.label(
                middleEllipsis(file.name, max: 40),
                color: theme.inkPrimary,
                singleLine: true,
                textDirection: TextDirection.ltr,
              ),
              bistreRow(
                [
                  InkText.caption(
                    kindLabel,
                    color: theme.inkMuted,
                    singleLine: true,
                  ).flexible,
                  if (file.sizeBytes > 0)
                    StudioLtrMetricText(
                      l10n.fileSize(file.sizeBytes),
                      color: theme.inkMuted,
                    ),
                ],
                spacing: 8,
                max: true,
              ),
            ],
            spacing: 2,
            start: true,
          ).exp,
          bistreRow([
            BistreIconButton(
              icon: BistreUiIcon.eye,
              size: 13,
              dimension: isDesktop ? 28 : 36,
              color: showActions
                  ? (theme.reducedEffects
                        ? theme.inkPrimary
                        : theme.inkSecondary)
                  : theme.inkMuted,
              semanticsLabel: l10n.t(L10nKey.studioFilesOpen, {
                'name': file.name,
              }),
              onPressed: onOpen,
            ),
            BistreIconButton(
              icon: BistreUiIcon.chat,
              size: 13,
              dimension: isDesktop ? 28 : 36,
              color: showActions
                  ? (theme.reducedEffects
                        ? theme.inkPrimary
                        : theme.inkSecondary)
                  : theme.inkMuted,
              semanticsLabel: l10n.t(L10nKey.studioFilesShowInChat),
              onPressed: onShowInChat,
            ),
          ]),
        ],
        spacing: 8,
        max: true,
      ),
    );
  },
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

bool _matchesRequiredPath(Map<String, Object?> decoded, String requiredPath) {
  final argPath = (decoded['path'] ?? decoded['file_path'] ?? decoded['file'])
      ?.toString()
      .replaceAll(r'\', '/');
  final normTarget = requiredPath.replaceAll(r'\', '/');
  return argPath != null &&
      (argPath == normTarget || argPath.endsWith('/$normTarget'));
}

int? _firstIntField(Map<String, Object?> map, List<String> keys) {
  for (final k in keys) {
    final v = map[k];
    final n = v is num ? v.toInt() : (v is String ? int.tryParse(v) : null);
    if (n != null) return n;
  }
  return null;
}

String? _rangeFromArgsJson(String rawJson, {String? requiredPath}) {
  if (rawJson.trim().isEmpty) return null;
  final Object? decoded;
  try {
    decoded = jsonDecode(rawJson);
  } on FormatException {
    return null;
  }
  if (decoded is! Map<String, Object?>) return null;
  if (requiredPath != null && !_matchesRequiredPath(decoded, requiredPath)) {
    return null;
  }
  final start = _firstIntField(decoded, const [
    'start_line', 'line_start', 'startLine', 'offset', 'line', //
  ]);
  if (start == null || start < 1) return null;
  final end = _firstIntField(decoded, const [
    'end_line',
    'line_end',
    'endLine',
  ]);
  if (end != null && end >= start) return _formatLineSpan(start, end);
  final limit = _firstIntField(decoded, const ['limit', 'lines', 'count']);
  return _formatLineSpan(
    start,
    limit != null && limit > 0 ? start + limit - 1 : start,
  );
}

/// Derives actual read/edited line bounds for [cp] from live tool activities or committed
/// tool nodes, returning `''` when no explicit line bounds exist.
String resolveCheckpointLineRange(
  EngineCheckpoint cp,
  List<ToolActivityEntry> activities,
  List<EngineNode> nodes,
) {
  for (final e in activities.reversed) {
    if (e.checkpointId != cp.id) continue;
    final r =
        _rangeFromDiffText(e.diffText) ?? _rangeFromArgsJson(e.argumentsJson);
    if (r != null) return r;
  }
  final normPath = cp.filePath.replaceAll(r'\', '/');
  for (final e in activities.reversed) {
    final r =
        _rangeFromArgsJson(e.argumentsJson, requiredPath: normPath) ??
        (e.argumentsJson.replaceAll(r'\', '/').contains(normPath)
            ? _rangeFromDiffText(e.diffText)
            : null);
    if (r != null) return r;
  }
  for (final node in nodes.reversed) {
    final c = node.content;
    if (c.isEmpty || !c.replaceAll(r'\', '/').contains(normPath)) continue;
    final r =
        _rangeFromDiffText(c) ?? _rangeFromArgsJson(c, requiredPath: normPath);
    if (r != null) return r;
  }
  return '';
}
