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
import 'folio_sidebar_projects.dart';
import 'folio_sidebar_rows.dart';

/// Shared muted section header for sidebar groups (date buckets, Projects, Pinned).
Widget sidebarSectionHeader(BistreThemeData theme, String label) => InkText(
  label,
  role: InkTextRole.captionMeta,
  color: theme.inkMuted,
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
      child: Padding(
        padding: const EdgeInsetsDirectional.symmetric(
          horizontal: 14,
          vertical: 36,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            BistreIcon(
              icon,
              size: 20,
              color: theme.inkMuted.withValues(alpha: 0.6),
            ),
            const SizedBox(height: 8),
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
    final pinnedNodes = ctrl.pinnedNodes;
    if (pinnedThreads.isEmpty && pinnedNodes.isEmpty) {
      return SidebarEmptyListState(
        icon: BistreUiIcon.pin,
        emptyText: l10n.t(L10nKey.sidebarPinnedEmpty),
      );
    }
    final items = <PinnedSidebarEntry>[
      if (pinnedThreads.isNotEmpty) ...[
        const PinnedSidebarHeader(isReplies: false, isFirst: true),
        for (final t in pinnedThreads) PinnedSidebarThread(t),
      ],
      if (pinnedNodes.isNotEmpty) ...[
        PinnedSidebarHeader(isReplies: true, isFirst: pinnedThreads.isEmpty),
        for (final n in pinnedNodes) PinnedSidebarNode(n),
      ],
    ];
    return ListView.builder(
      padding: kSidebarListPadding,
      scrollCacheExtent: const ScrollCacheExtent.pixels(160),
      addAutomaticKeepAlives: false,
      addRepaintBoundaries: false,
      itemCount: items.length,
      itemBuilder: (context, index) => switch (items[index]) {
        PinnedSidebarHeader(isReplies: false) => Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(10, 4, 10, 4),
          child: sidebarSectionHeader(theme, l10n.t(L10nKey.sidebarTabChat)),
        ),
        PinnedSidebarHeader(isReplies: true, :final isFirst) => Padding(
          padding: EdgeInsetsDirectional.fromSTEB(10, isFirst ? 4 : 12, 10, 4),
          child: Row(
            children: [
              Expanded(
                child: sidebarSectionHeader(
                  theme,
                  l10n.t(L10nKey.chatPinnedRepliesTitle),
                ),
              ),
              EngravedButton(
                label: l10n.t(L10nKey.chatPinnedRepliesOpen),
                compact: true,
                onPressed: ctrl.togglePinnedPanel,
              ),
            ],
          ),
        ),
        PinnedSidebarThread(:final thread) => buildThreadRow(thread),
        PinnedSidebarNode(:final node) => _buildPinnedNodeTile(theme, node),
      },
    );
  }

  Widget _buildPinnedNodeTile(BistreThemeData theme, EngineNode node) =>
      Padding(
        padding: const EdgeInsetsDirectional.only(bottom: 4),
        // A pinned reply opens at that exact message.
        child: BistreInteractive(
          semanticsLabel: plainPreview(node.content),
          onTap: () => onCloseThen(
            () => unawaited(ctrl.revealNode(node.threadId, node.id)),
          ),
          builder: (_, hovered, focused) => DecoratedBox(
            decoration: BoxDecoration(
              color: hovered ? theme.hoverTint : theme.bgCanvas,
              borderRadius: BistreRadius.control,
              border: Border.all(
                color: focused ? theme.accentBrass : theme.borderHairline,
                width: focused ? 1.5 : 1,
              ),
            ),
            child: Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(10, 7, 10, 7),
              child: Row(
                children: [
                  BistreIcon(
                    BistreUiIcon.pinFilled,
                    size: 11,
                    color: theme.accentBrass,
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: InkText(
                      node.content.replaceAll('\n', ' ').trim(),
                      role: InkTextRole.captionMeta,
                      color: theme.inkPrimary,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
}

/// Minimal, calm single-row footer: zero repeated `Add API Key` clutter.
class SidebarQuietFooter extends StatelessWidget {
  const SidebarQuietFooter({
    super.key,
    required this.ctrl,
    required this.showStudioButton,
    required this.onCloseThen,
  });

  final FolioController ctrl;
  final bool showStudioButton;
  final void Function(VoidCallback action) onCloseThen;

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(10, 8, 10, 10),
      child: Row(
        children: [
          if (ctrl.profileAvatarPath.isNotEmpty) ...[
            UserAvatarThumb(path: ctrl.profileAvatarPath, size: 24),
            const SizedBox(width: 8),
          ],
          Expanded(
            child: QuietSidebarAction(
              icon: BistreUiIcon.settings,
              label: l10n.t(L10nKey.sidebarSettings),
              selected: ctrl.settingsOpen,
              onTap: () => onCloseThen(ctrl.openSettings),
            ),
          ),
          if (showStudioButton) ...[
            const SizedBox(width: 4),
            BistreIconButton(
              icon: BistreUiIcon.server,
              size: 15,
              dimension: 32,
              active: ctrl.studioPaneOpen,
              semanticsLabel: l10n.t(L10nKey.studioTitle),
              onPressed: () => onCloseThen(ctrl.toggleStudioPane),
            ),
          ],
          const SizedBox(width: 4),
          BistreIconButton(
            icon: ctrl.isDark ? BistreUiIcon.sun : BistreUiIcon.moon,
            size: 15,
            dimension: 32,
            semanticsLabel: ctrl.isDark
                ? l10n.t(L10nKey.shellThemeDay)
                : l10n.t(L10nKey.shellThemeNight),
            onPressed: ctrl.toggleTheme,
          ),
        ],
      ),
    );
  }
}
