import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_controls.dart';
import '../../design/controls/press_feedback.dart';
import '../../design/primitives/bistre_icons.dart';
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

/// Pinned or date-grouped entry for the sidebar Chats list.
sealed class SidebarChatEntry {
  const SidebarChatEntry();
}

final class ChatListHeader extends SidebarChatEntry {
  const ChatListHeader(
    this.labelKey, {
    required this.isFirst,
    required this.count,
    this.isPinnedGroup = false,
    this.isArchivedGroup = false,
  });

  final L10nKey labelKey;
  final bool isFirst;
  final int count;
  final bool isPinnedGroup;
  final bool isArchivedGroup;
}

final class ChatListThread extends SidebarChatEntry {
  const ChatListThread(
    this.thread, {
    this.inPinnedGroup = false,
    this.isArchived = false,
  });

  final EngineThread thread;
  final bool inPinnedGroup;
  final bool isArchived;
}

/// Groups [threads] into a top Pinned section followed by Today, Yesterday,
/// Previous 7 days, Older, and Archived buckets. When [isFiltering] is true or
/// [showDates] is false, preserves ranked/flat order without bucket headers.
List<SidebarChatEntry> buildSidebarDateEntries(
  List<EngineThread> threads, {
  required DateTime now,
  bool showDates = true,
  bool isFiltering = false,
  Set<String> archivedThreadIds = const <String>{},
}) {
  if (threads.isEmpty) return const <SidebarChatEntry>[];
  if (isFiltering || !showDates) {
    return <SidebarChatEntry>[
      for (final t in threads)
        ChatListThread(t, isArchived: archivedThreadIds.contains(t.id)),
    ];
  }
  final todayMs = DateTime(now.year, now.month, now.day).millisecondsSinceEpoch;
  final yesterdayMs = todayMs - Duration.millisecondsPerDay;
  final weekMs = todayMs - 7 * Duration.millisecondsPerDay;
  final pinned = <EngineThread>[];
  final archived = <EngineThread>[];
  final buckets = <L10nKey, List<EngineThread>>{
    L10nKey.sidebarGroupToday: <EngineThread>[],
    L10nKey.sidebarGroupYesterday: <EngineThread>[],
    L10nKey.sidebarGroupWeek: <EngineThread>[],
    L10nKey.sidebarGroupOlder: <EngineThread>[],
  };
  for (final t in threads) {
    if (archivedThreadIds.contains(t.id)) {
      archived.add(t);
      continue;
    }
    if (t.isPinned) {
      pinned.add(t);
      continue;
    }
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
  if (pinned.isNotEmpty) {
    entries.add(
      ChatListHeader(
        L10nKey.sidebarTabPinned,
        isFirst: first,
        count: pinned.length,
        isPinnedGroup: true,
      ),
    );
    first = false;
    for (final t in pinned) {
      entries.add(ChatListThread(t, inPinnedGroup: true));
    }
  }
  for (final e in buckets.entries) {
    if (e.value.isEmpty) continue;
    entries.add(ChatListHeader(e.key, isFirst: first, count: e.value.length));
    first = false;
    for (final t in e.value) {
      entries.add(ChatListThread(t));
    }
  }
  if (archived.isNotEmpty) {
    entries.add(
      ChatListHeader(
        L10nKey.sidebarGroupArchived,
        isFirst: first,
        count: archived.length,
        isArchivedGroup: true,
      ),
    );
    for (final t in archived) {
      entries.add(ChatListThread(t, isArchived: true));
    }
  }
  return entries;
}

/// Formats a compact, tabular-numeral timestamp for a thread row using
/// system-aware clock time today (defaulting to universal 24-hour `HH:mm`),
/// localized `Nd` within 7 days, and universal ISO `YYYY-MM-DD` for older
/// threads. Returns `null` for synthetic test timestamps below epoch 1e9 ms.
String? formatSidebarTimestamp(
  int updatedAtMs, {
  required DateTime now,
  required BistreLocalizationController l10n,
  bool? use24Hour,
}) {
  if (updatedAtMs < 1000000000) return null;
  final todayStart = DateTime(now.year, now.month, now.day);
  final todayMs = todayStart.millisecondsSinceEpoch;
  final dt = DateTime.fromMillisecondsSinceEpoch(updatedAtMs);
  if (updatedAtMs >= todayMs) {
    return l10n.formatClockTime(dt, use24Hour: use24Hour);
  }
  final weekMs = todayMs - 7 * Duration.millisecondsPerDay;
  if (updatedAtMs >= weekMs) {
    final dtDayStart = DateTime(
      dt.year,
      dt.month,
      dt.day,
    ).millisecondsSinceEpoch;
    final days = ((todayMs - dtDayStart) ~/ Duration.millisecondsPerDay).clamp(
      1,
      7,
    );
    return l10n.t(L10nKey.usageUnitDays, {'value': '$days'});
  }
  final mm = dt.month.toString().padLeft(2, '0');
  final dd = dt.day.toString().padLeft(2, '0');
  final raw = '${dt.year}-$mm-$dd';
  return l10n.textDirection == TextDirection.rtl ? l10n.isolateLtr(raw) : raw;
}

/// Architectural hairline section header for sidebar groups (Pinned, date buckets,
/// Pinned replies) pairing a muted eyebrow label with a quiet tabular count.
Widget sidebarSectionHeader(
  BistreThemeData theme,
  String label, {
  int? count,
  bool isFirst = true,
  bool isPinnedGroup = false,
}) => bistreColumn([
  if (!isFirst) BistreSpacing.steb(2, 6, 2, 8).pad(const FolioDivider()),
  BistreSpacing.steb(11, isFirst ? 6 : 0, 10, 5).pad(
    bistreRow(
      [
        if (isPinnedGroup)
          SidebarPinMark(pinned: true, size: 10, color: theme.accentBrass),
        InkText(
          label,
          role: InkTextRole.sectionEyebrow,
          color: theme.inkMuted,
          isHeader: true,
          singleLine: true,
        ).exp,
        if (count != null)
          InkText.caption(
            '$count',
            color: theme.inkMuted,
            tabularFigures: true,
            singleLine: true,
          ),
      ],
      spacing: 5,
      max: true,
    ),
  ),
]);

/// Minimal show-don't-tell empty-list placeholder shared by Chats and Pinned tabs.
class SidebarEmptyListState extends StatelessWidget {
  const SidebarEmptyListState({
    super.key,
    required this.icon,
    required this.emptyText,
    this.actionLabel,
    this.onAction,
    this.actionKey,
    this.showTopRule = false,
  });

  final BistreUiIcon icon;
  final String emptyText;
  final String? actionLabel;
  final VoidCallback? onAction;
  final Key? actionKey;
  final bool showTopRule;

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
    padding: kSidebarListPadding,
    child: bistreColumn([
      if (showTopRule)
        BistreSpacing.steb(2, 2, 2, 10).pad(const FolioDivider()),
      FolioEmptyState(
        icon: icon,
        title: emptyText,
        actionLabel: actionLabel,
        onAction: onAction,
        actionKey: actionKey,
        announce: true,
        padding: BistreSpacing.sym(10, 20),
      ),
    ]),
  );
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
      final hasFilter = ctrl.sidebarFilter.trim().isNotEmpty;
      return SidebarEmptyListState(
        icon: hasFilter ? BistreUiIcon.search : BistreUiIcon.pin,
        emptyText: l10n.t(
          hasFilter ? L10nKey.sidebarEmptyFiltered : L10nKey.sidebarPinnedEmpty,
        ),
        showTopRule: hasFilter,
        actionLabel: hasFilter ? l10n.t(L10nKey.settingsClearSearch) : null,
        actionKey: hasFilter
            ? const ValueKey<String>('sidebar_pinned_empty_clear_filter')
            : null,
        onAction: hasFilter ? () => ctrl.setSidebarFilter('') : null,
      );
    }
    final items = <Widget>[
      if (pinnedThreads.isNotEmpty) ...[
        sidebarSectionHeader(
          theme,
          l10n.t(L10nKey.sidebarTabChat),
          count: pinnedThreads.length,
          isPinnedGroup: true,
        ),
        for (final t in pinnedThreads) buildThreadRow(t),
      ],
      if (pinnedNodes.isNotEmpty) ...[
        if (pinnedThreads.isNotEmpty)
          BistreSpacing.steb(2, 8, 2, 6).pad(const FolioDivider()),
        BistreSpacing.steb(11, pinnedThreads.isEmpty ? 6 : 0, 10, 5).pad(
          bistreRow(
            [
              InkText(
                l10n.t(L10nKey.chatPinnedRepliesTitle),
                role: InkTextRole.sectionEyebrow,
                color: theme.inkMuted,
                isHeader: true,
                singleLine: true,
              ).exp,
              InkText.caption(
                '${pinnedNodes.length}',
                color: theme.inkMuted,
                tabularFigures: true,
                singleLine: true,
              ),
              EngravedButton(
                label: l10n.t(L10nKey.chatPinnedRepliesOpen),
                compact: true,
                onPressed: () => onCloseThen(ctrl.togglePinnedPanel),
              ),
            ],
            spacing: 6,
            max: true,
          ),
        ),
        for (var i = 0; i < pinnedNodes.length; i++) ...[
          if (i > 0) BistreSpacing.xy(10, 0).pad(const FolioDivider()),
          _SidebarPinnedNodeRow(
            node: pinnedNodes[i],
            ctrl: ctrl,
            use24Hour: l10n.use24HourClock,
            onCloseThen: onCloseThen,
          ),
        ],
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

class _SidebarPinnedNodeRow extends StatelessWidget {
  const _SidebarPinnedNodeRow({
    required this.node,
    required this.ctrl,
    required this.use24Hour,
    required this.onCloseThen,
  });

  final EngineNode node;
  final FolioController ctrl;
  final bool use24Hour;
  final void Function(VoidCallback action) onCloseThen;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final excerpt = node.content.replaceAll('\n', ' ').trim();
    final role = l10n.t(
      node.role == 'user' ? L10nKey.shellRoleUser : L10nKey.shellRoleAssistant,
    );
    final stamp = formatSidebarTimestamp(
      node.createdAtMs,
      now: ctrl.now(),
      l10n: l10n,
      use24Hour: use24Hour,
    );
    final touch = isTouchPlatform || isPhoneWidth(context);
    void jump() =>
        onCloseThen(() => unawaited(ctrl.revealNode(node.threadId, node.id)));
    void unpin() =>
        unawaited(ctrl.threadBranchController.togglePinNode(node.id));
    return BistreActionRow(
      builder: (_, hovered, focused) {
        final active = hovered || focused;
        final iconTint = (active || touch || theme.reducedEffects)
            ? theme.inkSecondary
            : theme.inkMuted;
        return EaseDecoration(
          decoration: BoxDecoration(
            color: active
                ? theme.hoverTint
                : theme.hoverTint.withValues(alpha: 0),
          ),
          child: Stack(
            children: [
              BistreSpacing.steb(11, 8, 6, 8).pad(
                bistreRow(
                  [
                    BistreInteractive(
                      key: ValueKey<String>('sidebar_pinned_node_${node.id}'),
                      semanticsLabel: plainPreview(node.content),
                      focusBorderRadius: BistreRadius.r6,
                      onTap: jump,
                      builder: (_, _, _) => bistreColumn(
                        [
                          bistreRow([
                            Flexible(
                              child: InkText.caption(
                                role,
                                color: theme.accentBrass,
                                fontWeight: FontWeight.w600,
                                singleLine: true,
                              ),
                            ),
                            if (stamp != null && stamp.isNotEmpty) ...[
                              InkText.caption('\u00B7', color: theme.inkMuted),
                              Flexible(
                                child: InkText.caption(
                                  stamp,
                                  color: theme.inkMuted,
                                  tabularFigures: true,
                                  textDirection: TextDirection.ltr,
                                  singleLine: true,
                                ),
                              ),
                            ],
                          ], spacing: 5),
                          InkText.caption(
                            excerpt,
                            color: theme.inkPrimary,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                        spacing: 2,
                        start: true,
                      ),
                    ).exp,
                    AdaptiveTapTarget(
                      compact: true,
                      child: BistreIconButton(
                        key: ValueKey<String>(
                          'sidebar_pinned_unpin_${node.id}',
                        ),
                        icon: BistreUiIcon.pinFilled,
                        size: 12,
                        dimension: 24,
                        color: iconTint,
                        semanticsLabel: l10n.t(L10nKey.chatUnpinReply),
                        onPressed: unpin,
                      ),
                    ),
                    AdaptiveTapTarget(
                      compact: true,
                      child: BistreIconButton(
                        key: ValueKey<String>('sidebar_pinned_jump_${node.id}'),
                        icon: BistreUiIcon.chevronEnd,
                        size: 12,
                        dimension: 24,
                        color: active ? theme.accentBrass : iconTint,
                        semanticsLabel: l10n.t(L10nKey.chatPinnedShow),
                        onPressed: jump,
                      ),
                    ),
                  ],
                  spacing: 4,
                  max: true,
                ),
              ),
              if (active)
                PositionedDirectional(
                  start: 0,
                  top: 6,
                  bottom: 6,
                  width: 2.5,
                  child: ColoredBox(
                    color: theme.reducedEffects
                        ? theme.borderControl
                        : theme.accentBrass,
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

/// Minimal, calm single-row footer separated by an inset hairline.
Widget sidebarQuietFooter(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required FolioController ctrl,
  required bool showStudioButton,
  required void Function(VoidCallback action) onCloseThen,
}) => ListenableBuilder(
  listenable: ctrl.prefs.panelRevision,
  builder: (context, _) => bistreColumn([
    BistreSpacing.xy(14, 0).pad(const FolioDivider()),
    BistreSpacing.steb(8, 6, 12, 8).pad(
      bistreRow(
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
            TapTargetExpander(
              minSize: minTapTarget,
              child: BistreIconButton(
                icon: BistreUiIcon.server,
                size: 15,
                dimension: 30,
                active: ctrl.workbenchOpen,
                semanticsLabel: l10n.t(L10nKey.studioTitle),
                onPressed: () => onCloseThen(ctrl.toggleWorkbench),
              ),
            ),
          TapTargetExpander(
            minSize: showStudioButton ? minTapTarget : 30,
            child: BistreIconButton(
              icon: ctrl.isDark ? BistreUiIcon.sun : BistreUiIcon.moon,
              morphIcon: true,
              size: 15,
              dimension: 30,
              color: theme.inkSecondary,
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
  ]),
);
