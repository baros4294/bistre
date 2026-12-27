import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_controls.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/bistre_live_status.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/primitives/user_avatar_thumb.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../chat/feed/plain_preview.dart';
import '../shell/controller/folio_controller.dart';
import 'folio_sidebar_rows.dart';

/// Shared padding for sidebar scroll lists.
const EdgeInsetsDirectional kSidebarListPadding =
    EdgeInsetsDirectional.fromSTEB(8, 2, 8, 12);

/// Date-grouped entry for the sidebar Chats list.
sealed class SidebarChatEntry {
  const SidebarChatEntry();
}

final class ChatListHeader extends SidebarChatEntry {
  const ChatListHeader(this.labelKey, {required this.isFirst});
  final L10nKey labelKey;
  final bool isFirst;
}

final class ChatListThread extends SidebarChatEntry {
  const ChatListThread(this.thread);
  final EngineThread thread;
}

/// Groups [threads] into Today, Yesterday, Previous 7 days, and Older buckets.
List<SidebarChatEntry> buildSidebarDateEntries(
  List<EngineThread> threads, {
  required DateTime now,
  bool showDates = true,
}) {
  if (threads.isEmpty) return const <SidebarChatEntry>[];
  if (!showDates) {
    return <SidebarChatEntry>[for (final t in threads) ChatListThread(t)];
  }
  final todayMs = DateTime(now.year, now.month, now.day).millisecondsSinceEpoch;
  final yesterdayMs = todayMs - Duration.millisecondsPerDay;
  final weekMs = todayMs - 7 * Duration.millisecondsPerDay;
  final buckets = <L10nKey, List<EngineThread>>{
    L10nKey.sidebarGroupToday: <EngineThread>[],
    L10nKey.sidebarGroupYesterday: <EngineThread>[],
    L10nKey.sidebarGroupWeek: <EngineThread>[],
    L10nKey.sidebarGroupOlder: <EngineThread>[],
  };
  for (final t in threads) {
    final ms = t.updatedAtMs;
    final key = (ms < 1000000000 || ms >= todayMs)
        ? L10nKey.sidebarGroupToday
        : ms >= yesterdayMs
        ? L10nKey.sidebarGroupYesterday
        : ms >= weekMs
        ? L10nKey.sidebarGroupWeek
        : L10nKey.sidebarGroupOlder;
    buckets[key]!.add(t);
  }
  final entries = <SidebarChatEntry>[];
  var first = true;
  for (final e in buckets.entries) {
    if (e.value.isEmpty) continue;
    entries.add(ChatListHeader(e.key, isFirst: first));
    first = false;
    for (final t in e.value) {
      entries.add(ChatListThread(t));
    }
  }
  return entries;
}

/// Shared muted section header for sidebar groups (date buckets, Projects, Pinned).
Widget sidebarSectionHeader(BistreThemeData theme, String label) =>
    InkText.caption(
      label,
      color: theme.inkMuted,
      fontWeight: FontWeight.w600,
      isHeader: true,
    );

/// Empty-list placeholder shared by the Chats and Pinned sidebar tabs.
class SidebarEmptyListState extends StatelessWidget {
  const SidebarEmptyListState({
    super.key,
    required this.icon,
    required this.emptyText,
  });

  final BistreUiIcon icon;
  final String emptyText;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return SingleChildScrollView(
      padding: kSidebarListPadding,
      child: BistreSpacing.sym(14, 36).pad(
        Column(
          mainAxisSize: MainAxisSize.min,
          spacing: 8,
          children: [
            icon.glyph(20, theme.inkMuted.withValues(alpha: 0.6)),
            BistreLiveStatus.text(
              emptyText,
              color: theme.inkMuted,
              textAlign: TextAlign.center,
              debounce: BistreLiveStatus.defaultDebounce,
            ),
          ],
        ),
      ),
    );
  }
}

/// Combined list of pinned chats and pinned replies for the sidebar Pinned tab.
class SidebarPinnedList extends StatelessWidget {
  const SidebarPinnedList({
    super.key,
    required this.ctrl,
    required this.buildThreadRow,
    required this.onCloseThen,
  });

  final FolioController ctrl;
  final Widget Function(EngineThread thread) buildThreadRow;
  final void Function(VoidCallback action) onCloseThen;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final pinnedThreads = ctrl.pinnedThreads;
    final pinnedNodes = ctrl.filteredPinnedNodes;
    if (pinnedThreads.isEmpty && pinnedNodes.isEmpty) {
      return SidebarEmptyListState(
        icon: BistreUiIcon.pin,
        emptyText: l10n.t(L10nKey.sidebarPinnedEmpty),
      );
    }
    final items = <Widget>[
      if (pinnedThreads.isNotEmpty) ...[
        BistreSpacing.steb(
          10,
          4,
          10,
          4,
        ).pad(sidebarSectionHeader(theme, l10n.t(L10nKey.sidebarTabChat))),
        for (final t in pinnedThreads) buildThreadRow(t),
      ],
      if (pinnedNodes.isNotEmpty) ...[
        BistreSpacing.steb(10, pinnedThreads.isEmpty ? 4 : 12, 10, 4).pad(
          bistreRow([
            sidebarSectionHeader(
              theme,
              l10n.t(L10nKey.chatPinnedRepliesTitle),
            ).exp,
            EngravedButton(
              label: l10n.t(L10nKey.chatPinnedRepliesOpen),
              compact: true,
              onPressed: () => onCloseThen(ctrl.togglePinnedPanel),
            ),
          ], max: true),
        ),
        for (final n in pinnedNodes)
          _buildPinnedNodeTile(theme, ctrl, onCloseThen, n),
      ],
    ];
    return ListView.builder(
      padding: kSidebarListPadding,
      scrollCacheExtent: const ScrollCacheExtent.pixels(160),
      addAutomaticKeepAlives: false,
      addRepaintBoundaries: false,
      itemCount: items.length,
      itemBuilder: (_, index) => items[index],
    );
  }
}

Widget _buildPinnedNodeTile(
  BistreThemeData theme,
  FolioController ctrl,
  void Function(VoidCallback action) onCloseThen,
  EngineNode node,
) => BistreSpacing.only(b: 4).pad(
  // A pinned reply opens at that exact message.
  BistreInteractive(
    semanticsLabel: plainPreview(node.content),
    onTap: () =>
        onCloseThen(() => unawaited(ctrl.revealNode(node.threadId, node.id))),
    builder: (_, hovered, focused) => bistrePanel(
      hovered ? theme.hoverTint : theme.bgCanvas,
      radius: BistreRadius.control,
      border: focused ? theme.accentBrass : theme.borderHairline,
      borderWidth: focused ? 1.5 : 1,
      padding: BistreSpacing.steb(10, 7, 10, 7),
      child: bistreRow(
        [
          const BistreIcon.accent(BistreUiIcon.pinFilled, size: 11),
          InkText.caption(
            node.content.replaceAll('\n', ' ').trim(),
            color: theme.inkPrimary,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ).exp,
        ],
        spacing: 7,
        max: true,
      ),
    ),
  ),
);

/// Minimal, calm single-row floating capsule footer: zero repeated `Add API Key` clutter.
Widget sidebarQuietFooter(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required FolioController ctrl,
  required bool showStudioButton,
  required void Function(VoidCallback action) onCloseThen,
}) => ListenableBuilder(
  listenable: ctrl.prefs.panelRevision,
  builder: (context, _) => BistreSpacing.steb(10, 6, 10, 10).pad(
    bistrePanel(
      theme.reducedEffects
          ? theme.bgElevated
          : BistreHsv.blendOver(
              theme.bgElevated.withValues(alpha: theme.isDark ? 0.55 : 0.65),
              theme.bgSurface,
            ),
      radius: const BorderRadius.all(Radius.circular(12)),
      border: theme.reducedEffects ? theme.borderControl : theme.borderHairline,
      padding: BistreSpacing.steb(4, 3, 5, 3),
      child: bistreRow(
        [
          if (ctrl.profileAvatarPath.isNotEmpty)
            UserAvatarThumb(path: ctrl.profileAvatarPath, size: 24),
          quietSidebarAction(
            theme,
            icon: BistreUiIcon.settings,
            label: l10n.t(L10nKey.sidebarSettings),
            selected: ctrl.settingsOpen,
            onTap: () => onCloseThen(ctrl.openSettings),
          ).exp,
          if (showStudioButton)
            BistreIconButton(
              icon: BistreUiIcon.server,
              size: 15,
              dimension: 30,
              active: ctrl.workbenchOpen,
              semanticsLabel: l10n.t(L10nKey.studioTitle),
              onPressed: () => onCloseThen(ctrl.toggleWorkbench),
            ),
          bistrePanel(
            theme.bgElevated,
            radius: BistreRadius.full,
            border: theme.reducedEffects
                ? theme.borderControl
                : theme.borderHairline,
            child: BistreIconButton(
              icon: ctrl.isDark ? BistreUiIcon.sun : BistreUiIcon.moon,
              size: 14,
              dimension: 28,
              semanticsLabel: l10n.t(
                ctrl.isDark ? L10nKey.shellThemeDay : L10nKey.shellThemeNight,
              ),
              onPressed: ctrl.toggleTheme,
            ),
          ),
        ],
        spacing: 4,
        max: true,
      ),
    ),
  ),
);
