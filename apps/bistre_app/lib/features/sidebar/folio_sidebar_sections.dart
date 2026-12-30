import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/primitives/user_avatar_thumb.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../shell/controller/folio_controller.dart';
import 'folio_sidebar_rows.dart';

export 'folio_sidebar_pinned_list.dart' show SidebarPinnedList;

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
  void addGroup(
    L10nKey key,
    List<EngineThread> group, {
    bool pinnedGroup = false,
    bool archivedGroup = false,
  }) {
    if (group.isEmpty) return;
    entries.add(
      ChatListHeader(
        key,
        isFirst: first,
        count: group.length,
        isPinnedGroup: pinnedGroup,
        isArchivedGroup: archivedGroup,
      ),
    );
    first = false;
    for (final t in group) {
      entries.add(
        ChatListThread(
          t,
          inPinnedGroup: pinnedGroup,
          isArchived: archivedGroup,
        ),
      );
    }
  }

  addGroup(L10nKey.sidebarTabPinned, pinned, pinnedGroup: true);
  for (final e in buckets.entries) {
    addGroup(e.key, e.value);
  }
  addGroup(L10nKey.sidebarGroupArchived, archived, archivedGroup: true);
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
  Widget? trailing,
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
          color: isPinnedGroup ? theme.inkSecondary : theme.inkMuted,
          isHeader: true,
          singleLine: true,
        ).exp,
        if (count != null)
          InkText.caption(
            '$count',
            color: theme.inkSecondary,
            tabularFigures: true,
            textDirection: TextDirection.ltr,
            singleLine: true,
          ),
        ?trailing,
      ],
      spacing: trailing == null ? 5 : 6,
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
            AdaptiveTapTarget(
              compact: true,
              child: BistreIconButton(
                icon: BistreUiIcon.server,
                size: 15,
                dimension: 30,
                active: ctrl.workbenchOpen,
                semanticsLabel: l10n.t(L10nKey.studioTitle),
                onPressed: () => onCloseThen(ctrl.toggleWorkbench),
              ),
            ),
          AdaptiveTapTarget(
            compact: true,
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
