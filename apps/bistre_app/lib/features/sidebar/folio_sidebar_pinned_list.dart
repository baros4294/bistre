import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_controls.dart';
import '../../design/controls/press_feedback.dart';
import '../../design/layout/plain_preview.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../shell/controller/folio_controller.dart';
import 'folio_sidebar_sections.dart';

/// Lightweight virtualized entry for [SidebarPinnedList].
sealed class _SidebarPinnedEntry {
  const _SidebarPinnedEntry();
}

final class _PinnedThreadsHeader extends _SidebarPinnedEntry {
  const _PinnedThreadsHeader(this.count);
  final int count;
}

final class _PinnedThreadItem extends _SidebarPinnedEntry {
  const _PinnedThreadItem(this.thread);
  final EngineThread thread;
}

final class _PinnedNodesHeader extends _SidebarPinnedEntry {
  const _PinnedNodesHeader(this.count, {required this.isFirst});
  final int count;
  final bool isFirst;
}

final class _PinnedNodeItem extends _SidebarPinnedEntry {
  const _PinnedNodeItem(this.node, {required this.showTopDivider});
  final EngineNode node;
  final bool showTopDivider;
}

/// Combined list of pinned chats and pinned replies for the sidebar Pinned tab.
class SidebarPinnedList extends StatelessWidget {
  const SidebarPinnedList({
    super.key,
    required this.ctrl,
    required this.buildThreadRow,
    required this.onCloseThen,
    this.bottomPad = 0,
  });

  final FolioController ctrl;
  final Widget Function(EngineThread thread) buildThreadRow;
  final void Function(VoidCallback action) onCloseThen;
  final double bottomPad;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final pinnedThreads = ctrl.historyWindowController.pinnedThreads;
    final pinnedNodes = ctrl.historyWindowController.filteredPinnedNodes;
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
        onAction: hasFilter
            ? () => ctrl.settingsController.setSidebarFilter('')
            : null,
      );
    }
    final entries = <_SidebarPinnedEntry>[
      if (pinnedThreads.isNotEmpty) ...[
        _PinnedThreadsHeader(pinnedThreads.length),
        for (final t in pinnedThreads) _PinnedThreadItem(t),
      ],
      if (pinnedNodes.isNotEmpty) ...[
        _PinnedNodesHeader(pinnedNodes.length, isFirst: pinnedThreads.isEmpty),
        for (var i = 0; i < pinnedNodes.length; i++)
          _PinnedNodeItem(pinnedNodes[i], showTopDivider: i > 0),
      ],
    ];
    return ListView.builder(
      padding: bottomPad > 0
          ? kSidebarListPadding.add(
              EdgeInsetsDirectional.only(bottom: bottomPad),
            )
          : kSidebarListPadding,
      scrollCacheExtent: const ScrollCacheExtent.pixels(160),
      addAutomaticKeepAlives: false,
      itemCount: entries.length,
      itemBuilder: (_, index) => switch (entries[index]) {
        _PinnedThreadsHeader(:final count) => sidebarSectionHeader(
          theme,
          l10n.t(L10nKey.sidebarTabChat),
          count: count,
          isPinnedGroup: true,
        ),
        _PinnedThreadItem(:final thread) => buildThreadRow(thread),
        _PinnedNodesHeader(:final count, :final isFirst) =>
          sidebarSectionHeader(
            theme,
            l10n.t(L10nKey.chatPinnedRepliesTitle),
            count: count,
            isFirst: isFirst,
            trailing: EngravedButton(
              label: l10n.t(L10nKey.chatPinnedRepliesOpen),
              compact: true,
              onPressed: () =>
                  onCloseThen(ctrl.settingsController.togglePinnedPanel),
            ),
          ),
        _PinnedNodeItem(:final node, :final showTopDivider) => bistreColumn([
          if (showTopDivider) BistreSpacing.xy(10, 0).pad(const FolioDivider()),
          _SidebarPinnedNodeRow(
            node: node,
            ctrl: ctrl,
            use24Hour: l10n.use24HourClock,
            onCloseThen: onCloseThen,
          ),
        ]),
      },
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
    final branchCue = _resolveBranchCue(l10n);
    final touch =
        isTouchPlatform || ViewportLayoutScope.isTouchViewportOf(context);
    void jump() => onCloseThen(
      () => unawaited(
        ctrl.threadBranchController.revealNode(node.threadId, node.id),
      ),
    );
    void unpin() =>
        unawaited(ctrl.threadBranchController.togglePinNode(node.id));
    return BistreActionRow(
      builder: (_, hovered, focused) {
        final active = hovered || focused;
        final showActions = active || touch;
        final iconTint = (active || touch || theme.reducedEffects)
            ? theme.inkSecondary
            : theme.inkMuted;
        return EaseDecoration(
          decoration: BoxDecoration(
            color: active
                ? theme.hoverTint
                : theme.hoverTint.withValues(alpha: 0),
            borderRadius: BistreRadius.control,
          ),
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: touch ? 44.0 : 34.0),
            child: BistreSpacing.steb(11, 8, 6, 8).pad(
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
                          if (branchCue != null) ...[
                            InkText.caption('\u00B7', color: theme.inkMuted),
                            Flexible(
                              child: InkText.caption(
                                branchCue,
                                color: theme.inkSecondary,
                                tabularFigures: true,
                                singleLine: true,
                              ),
                            ),
                          ],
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
                  RestAccessibleActions(
                    visible: showActions,
                    reduceMotionOverride: ctrl.reduceMotionOverride,
                    child: bistreRow([
                      BistreIconButton(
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
                      BistreIconButton(
                        key: ValueKey<String>('sidebar_pinned_jump_${node.id}'),
                        icon: BistreUiIcon.chevronEnd,
                        size: 12,
                        dimension: 24,
                        color: active ? theme.accentBrass : iconTint,
                        semanticsLabel: l10n.t(L10nKey.chatPinnedShow),
                        onPressed: jump,
                      ),
                    ], spacing: 2),
                  ),
                ],
                spacing: 4,
                max: true,
              ),
            ),
          ),
        );
      },
    );
  }

  String? _resolveBranchCue(BistreLocalizationController l10n) {
    if (ctrl.activeThread?.id == node.threadId &&
        ctrl.threadStore.dagProjection.hasMultipleBranches) {
      final branch = ctrl.threadStore.dagProjection.branches
          .where((b) => b.nodeId == node.id)
          .firstOrNull;
      if (branch != null) {
        return l10n.t(L10nKey.chatBranchCompareSibling, {
          'index': branch.branchNumber,
        });
      }
      return null;
    }
    final title = ctrl.threadStore.findThread(node.threadId)?.title.trim();
    return (title != null && title.isNotEmpty) ? title : null;
  }
}
