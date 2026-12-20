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
  for (final p in ctrl.projects) {
    final chats = threads.where((t) => t.workspaceId == p.id).toList();
    if (filtering && chats.isEmpty) continue;
    final isCollapsed = collapsed.contains(p.id) && !filtering;
    entries.add(ChatListProject(p, isCollapsed: isCollapsed));
    if (!isCollapsed) {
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
  int _threadsLen = -1;
  int _threadsSig = 0;
  List<EngineProject>? _projectsRef;
  int _projectsLen = -1;
  String _collapsedSig = '';
  bool _showDates = false;
  bool _withProjects = false;
  String _filter = '';
  int _dayKey = -1;
  int _selectionSig = 0;
  List<ChatListEntry> _entries = const <ChatListEntry>[];

  static int _computeThreadsSig(List<EngineThread> threads) {
    var h = threads.length;
    for (final t in threads) {
      h = Object.hash(h, t.id, t.workspaceId, t.isPinned, t.updatedAtMs);
    }
    return h;
  }

  List<ChatListEntry> resolve({
    required FolioController ctrl,
    required List<EngineThread> threads,
    required Set<String> collapsedProjects,
    required bool withProjects,
    int selectionSig = 0,
  }) {
    final now = ctrl.now();
    final dayKey = now.year * 10000 + now.month * 100 + now.day;
    final sig = _computeThreadsSig(threads);
    final collapsedSig = collapsedProjects.isEmpty
        ? ''
        : (List<String>.of(collapsedProjects)..sort()).join('|');
    final showDates = ctrl.uiPrefs.showChatListDates;
    final filter = ctrl.sidebarFilter;
    if (identical(_threadsRef, threads) &&
        _threadsLen == threads.length &&
        _threadsSig == sig &&
        identical(_projectsRef, ctrl.projects) &&
        _projectsLen == ctrl.projects.length &&
        _collapsedSig == collapsedSig &&
        _showDates == showDates &&
        _withProjects == withProjects &&
        _filter == filter &&
        _dayKey == dayKey &&
        _selectionSig == selectionSig) {
      return _entries;
    }
    _threadsRef = threads;
    _threadsLen = threads.length;
    _threadsSig = sig;
    _projectsRef = ctrl.projects;
    _projectsLen = ctrl.projects.length;
    _collapsedSig = collapsedSig;
    _showDates = showDates;
    _withProjects = withProjects;
    _filter = filter;
    _dayKey = dayKey;
    _selectionSig = selectionSig;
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
    final startToday = DateTime(now.year, now.month, now.day);
    final startYesterday = startToday.subtract(const Duration(days: 1));
    final startWeek = startToday.subtract(const Duration(days: 7));
    L10nKey bucketFor(EngineThread t) {
      if (t.updatedAtMs < 1000000000) return L10nKey.sidebarGroupToday;
      final dt = DateTime.fromMillisecondsSinceEpoch(t.updatedAtMs);
      if (!dt.isBefore(startToday)) return L10nKey.sidebarGroupToday;
      if (!dt.isBefore(startYesterday)) return L10nKey.sidebarGroupYesterday;
      if (!dt.isBefore(startWeek)) return L10nKey.sidebarGroupWeek;
      return L10nKey.sidebarGroupOlder;
    }

    final entries = <ChatListEntry>[...projectEntries];
    L10nKey? lastBucket;
    for (final t in loose) {
      final bucket = bucketFor(t);
      if (showDates && bucket != lastBucket) {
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
                  onTap: widget.onToggle,
                  builder: (_, _, btnFocused) => ConstrainedBox(
                    constraints: BoxConstraints(minHeight: minTapTarget),
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: _hovered ? theme.hoverTint : null,
                        borderRadius: BistreRadius.card,
                        border: btnFocused
                            ? Border.all(color: theme.accentBrass, width: 1.4)
                            : null,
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
