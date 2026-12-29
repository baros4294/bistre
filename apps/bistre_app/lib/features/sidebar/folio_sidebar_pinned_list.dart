import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_controls.dart';
import '../../design/controls/press_feedback.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../chat/feed/plain_preview.dart';
import '../shell/controller/folio_controller.dart';
import 'folio_sidebar_sections.dart';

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
        sidebarSectionHeader(
          theme,
          l10n.t(L10nKey.chatPinnedRepliesTitle),
          count: pinnedNodes.length,
          isFirst: pinnedThreads.isEmpty,
          trailing: EngravedButton(
            label: l10n.t(L10nKey.chatPinnedRepliesOpen),
            compact: true,
            onPressed: () => onCloseThen(ctrl.togglePinnedPanel),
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
                BistreIconButton(
                  key: ValueKey<String>('sidebar_pinned_unpin_${node.id}'),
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
              ],
              spacing: 4,
              max: true,
            ),
          ),
        );
      },
    );
  }
}
