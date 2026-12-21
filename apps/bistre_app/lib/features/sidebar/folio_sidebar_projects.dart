import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_interactive.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../chat/feed/content_direction.dart';
import '../shell/controller/folio_controller.dart';

const EdgeInsetsDirectional kSidebarListPadding =
    EdgeInsetsDirectional.fromSTEB(10, 2, 10, 12);

sealed class ChatListEntry {
  const ChatListEntry();
}

final class ChatListHeader extends ChatListEntry {
  const ChatListHeader(this.labelKey, {required this.isFirst});
  final L10nKey labelKey;
  final bool isFirst;
}

final class ChatListThread extends ChatListEntry {
  const ChatListThread(this.thread, {this.inProject = false});
  final EngineThread thread;

  /// Listed under its project's row, indented one step.
  final bool inProject;
}

final class ChatListProjectsHeader extends ChatListEntry {
  const ChatListProjectsHeader();
}

final class ChatListProject extends ChatListEntry {
  const ChatListProject(this.project, {required this.isCollapsed});
  final EngineProject project;
  final bool isCollapsed;
}

sealed class PinnedSidebarEntry {
  const PinnedSidebarEntry();
}

final class PinnedSidebarHeader extends PinnedSidebarEntry {
  const PinnedSidebarHeader({required this.isReplies, required this.isFirst});
  final bool isReplies;
  final bool isFirst;
}

final class PinnedSidebarThread extends PinnedSidebarEntry {
  const PinnedSidebarThread(this.thread);
  final EngineThread thread;
}

final class PinnedSidebarNode extends PinnedSidebarEntry {
  const PinnedSidebarNode(this.node);
  final EngineNode node;
}

/// The Chats tab's project groups: a `Projects` caption with New project, then each project
/// with its chats. With a filter on, the caption goes and so does a project none of whose
/// chats match.
List<ChatListEntry> buildSidebarProjectEntries(
  FolioController ctrl,
  List<EngineThread> threads,
  Set<String> collapsed,
) {
  final filtering = ctrl.sidebarFilter.trim().isNotEmpty;
  final entries = <ChatListEntry>[
    if (!filtering) const ChatListProjectsHeader(),
  ];
  final projects = ctrl.projects;
  if (projects.isEmpty) return entries;
  final byWorkspace = <String, List<EngineThread>>{};
  for (final t in threads) {
    (byWorkspace[t.workspaceId] ??= <EngineThread>[]).add(t);
  }
  for (final p in projects) {
    final chats = byWorkspace[p.id];
    if (filtering && (chats == null || chats.isEmpty)) continue;
    final isCollapsed = collapsed.contains(p.id) && !filtering;
    entries.add(ChatListProject(p, isCollapsed: isCollapsed));
    if (!isCollapsed && chats != null) {
      for (final t in chats) {
        entries.add(ChatListThread(t, inProject: true));
      }
    }
  }
  return entries;
}

/// Memoizes grouped project + date-bucket sidebar entries across rebuilds so
/// hover/focus/streaming ticks never re-bucket 300+ threads redundantly.
final class SidebarChatEntriesCache {
  List<EngineThread>? _threadsRef;
  List<EngineProject>? _projectsRef;
  Object? _sig;
  List<ChatListEntry> _entries = const <ChatListEntry>[];

  static Object _threadsHead(List<EngineThread> threads) => threads.isEmpty
      ? 0
      : (
          threads.length,
          threads.first.id,
          threads.first.workspaceId,
          threads.first.isPinned,
          threads.first.updatedAtMs,
          threads.last.id,
          threads.last.workspaceId,
          threads.last.isPinned,
          threads.last.updatedAtMs,
        );

  List<ChatListEntry> resolve({
    required FolioController ctrl,
    required List<EngineThread> threads,
    required Set<String> collapsedProjects,
    required bool withProjects,
    int selectionSig = 0,
  }) {
    final now = ctrl.now();
    final showDates = ctrl.uiPrefs.showChatListDates;
    final sig = (
      _threadsHead(threads),
      ctrl.projects.length,
      collapsedProjects.isEmpty
          ? ''
          : (List<String>.of(collapsedProjects)..sort()).join('|'),
      showDates,
      withProjects,
      ctrl.sidebarFilter,
      now.year * 10000 + now.month * 100 + now.day,
      selectionSig,
    );
    if (identical(_threadsRef, threads) &&
        identical(_projectsRef, ctrl.projects) &&
        _sig == sig) {
      return _entries;
    }
    _threadsRef = threads;
    _projectsRef = ctrl.projects;
    _sig = sig;
    return _entries = _buildEntries(
      ctrl,
      threads,
      collapsedProjects,
      withProjects: withProjects,
      showDates: showDates,
      now: now,
    );
  }

  static List<ChatListEntry> _buildEntries(
    FolioController ctrl,
    List<EngineThread> threads,
    Set<String> collapsedProjects, {
    required bool withProjects,
    required bool showDates,
    required DateTime now,
  }) {
    final projectEntries = withProjects
        ? buildSidebarProjectEntries(ctrl, threads, collapsedProjects)
        : const <ChatListEntry>[];
    final projectIds = <String>{
      if (withProjects)
        for (final p in ctrl.projects) p.id,
    };
    final loose = projectIds.isEmpty
        ? threads
        : threads.where((t) => !projectIds.contains(t.workspaceId)).toList();
    if (loose.isEmpty && projectEntries.isEmpty) {
      return const <ChatListEntry>[];
    }
    if (!showDates) {
      return <ChatListEntry>[
        ...projectEntries,
        for (final t in loose) ChatListThread(t),
      ];
    }
    final todayMs = DateTime(
      now.year,
      now.month,
      now.day,
    ).millisecondsSinceEpoch;
    final yesterdayMs = todayMs - Duration.millisecondsPerDay;
    final weekMs = todayMs - 7 * Duration.millisecondsPerDay;
    L10nKey bucketFor(EngineThread t) {
      final ms = t.updatedAtMs;
      if (ms < 1000000000 || ms >= todayMs) return L10nKey.sidebarGroupToday;
      if (ms >= yesterdayMs) return L10nKey.sidebarGroupYesterday;
      if (ms >= weekMs) return L10nKey.sidebarGroupWeek;
      return L10nKey.sidebarGroupOlder;
    }

    final entries = <ChatListEntry>[...projectEntries];
    L10nKey? lastBucket;
    for (final t in loose) {
      final bucket = bucketFor(t);
      if (bucket != lastBucket) {
        lastBucket = bucket;
        entries.add(ChatListHeader(bucket, isFirst: entries.isEmpty));
      }
      entries.add(ChatListThread(t));
    }
    return entries;
  }
}

/// A project's row: tapping it shows or hides its chats; its buttons start a chat in it and
/// open its settings.
class ProjectHeaderRow extends StatefulWidget {
  const ProjectHeaderRow({
    super.key,
    required this.project,
    required this.isCollapsed,
    required this.onToggle,
    required this.onNewChat,
    required this.onEdit,
  });

  final EngineProject project;
  final bool isCollapsed;
  final VoidCallback onToggle;
  final VoidCallback onNewChat;
  final VoidCallback onEdit;

  @override
  State<ProjectHeaderRow> createState() => _ProjectHeaderRowState();
}

class _ProjectHeaderRowState extends State<ProjectHeaderRow> {
  bool _hovered = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final name = widget.project.name;
    final showActions = _hovered || _focused || isTouchPlatform;
    return Focus(
      skipTraversal: true,
      onFocusChange: (v) => setState(() => _focused = v),
      child: MouseRegion(
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: Padding(
          padding: const EdgeInsetsDirectional.only(top: 2, bottom: 2),
          child: Row(
            children: [
              Expanded(
                child: BistreInteractive(
                  semanticsLabel: name,
                  expanded: !widget.isCollapsed,
                  pressScale: 1.0,
                  focusBorderRadius: BistreRadius.r10,
                  onTap: widget.onToggle,
                  builder: (_, _, _) => ConstrainedBox(
                    constraints: BoxConstraints(minHeight: minTapTarget),
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: _hovered ? theme.hoverTint : null,
                        borderRadius: BistreRadius.card,
                      ),
                      child: Padding(
                        padding: const EdgeInsetsDirectional.fromSTEB(
                          8,
                          6,
                          6,
                          6,
                        ),
                        child: Row(
                          children: [
                            BistreIcon(
                              widget.isCollapsed
                                  ? BistreUiIcon.chevronEnd
                                  : BistreUiIcon.chevronDown,
                              size: 11,
                              color: theme.inkMuted,
                            ),
                            const SizedBox(width: 6),
                            BistreIcon(
                              BistreUiIcon.folder,
                              size: 14,
                              color: theme.accentBrass,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: OwnDirection(
                                text: name,
                                child: InkText(
                                  name,
                                  role: InkTextRole.labelStrong,
                                  color: theme.inkPrimary,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              if (showActions) ...[
                BistreIconButton(
                  icon: BistreUiIcon.plus,
                  size: 13,
                  dimension: 26,
                  semanticsLabel: l10n.t(
                    L10nKey.sidebarProjectNewChatIn,
                    <String, Object?>{'name': name},
                  ),
                  onPressed: widget.onNewChat,
                ),
                BistreIconButton(
                  icon: BistreUiIcon.settings,
                  size: 13,
                  dimension: 26,
                  semanticsLabel: l10n.t(
                    L10nKey.sidebarProjectSettings,
                    <String, Object?>{'name': name},
                  ),
                  onPressed: widget.onEdit,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
