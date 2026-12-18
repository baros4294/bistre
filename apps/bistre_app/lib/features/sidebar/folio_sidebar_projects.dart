import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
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
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Padding(
        padding: const EdgeInsetsDirectional.only(top: 2, bottom: 2),
        child: Row(
          children: [
            Expanded(
              child: Semantics(
                button: true,
                expanded: !widget.isCollapsed,
                label: name,
                child: FocusableActionDetector(
                  onShowFocusHighlight: (v) => setState(() => _focused = v),
                  shortcuts: const <ShortcutActivator, Intent>{
                    SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
                    SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
                  },
                  actions: <Type, Action<Intent>>{
                    ActivateIntent: CallbackAction<ActivateIntent>(
                      onInvoke: (_) {
                        widget.onToggle();
                        return null;
                      },
                    ),
                  },
                  child: MouseRegion(
                    cursor: SystemMouseCursors.click,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: widget.onToggle,
                      child: ConstrainedBox(
                        constraints: BoxConstraints(minHeight: minTapTarget),
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: _hovered ? theme.hoverTint : null,
                            borderRadius: BistreRadius.card,
                            border: _focused
                                ? Border.all(
                                    color: theme.accentBrass,
                                    width: 1.4,
                                  )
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
    );
  }
}
