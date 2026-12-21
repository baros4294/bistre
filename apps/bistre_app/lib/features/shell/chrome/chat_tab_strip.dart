import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_action_row.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/context_menu.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/feed/content_direction.dart';
import '../controller/folio_controller.dart';

/// Open chats as tabs under the header. Shown once two or more chats are open; the current
/// tab is a raised sheet, streaming tabs pulse, and trailing `+` / overview icon buttons
/// create a new tab or open the tab overview modal (its hint names the count).
class ChatTabStrip extends StatefulWidget {
  const ChatTabStrip({super.key, required this.controller});

  final FolioController controller;

  @override
  State<ChatTabStrip> createState() => _ChatTabStripState();
}

class _ChatTabStripState extends State<ChatTabStrip> {
  final Map<String, FocusNode> _tabFocusNodes = <String, FocusNode>{};

  FocusNode _focusNodeFor(String threadId) => _tabFocusNodes.putIfAbsent(
    threadId,
    () => FocusNode(debugLabel: 'chat_tab_$threadId'),
  );

  void _pruneFocusNodes(List<EngineThread> tabs) {
    final liveIds = tabs.map((t) => t.id).toSet();
    _tabFocusNodes.removeWhere((id, node) {
      if (liveIds.contains(id)) return false;
      WidgetsBinding.instance.addPostFrameCallback((_) => node.dispose());
      return true;
    });
  }

  void _closeTabWithFocusRecovery(List<EngineThread> tabs, int index) {
    unawaited(widget.controller.closeTab(tabs[index].id));
    if (tabs.length >= 3) {
      final adj = tabs[index + 1 < tabs.length ? index + 1 : index - 1];
      restoreFocusNextFrame(_focusNodeFor(adj.id));
    }
  }

  @override
  void dispose() {
    for (final node in _tabFocusNodes.values) {
      node.dispose();
    }
    _tabFocusNodes.clear();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final tabs = ctrl.openTabs;
    _pruneFocusNodes(tabs);
    if (tabs.length < 2) return const SizedBox.shrink();
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final activeId = ctrl.activeThread?.id;
    final tabH = MediaQuery.textScalerOf(context).scale(32).clamp(32.0, 72.0);
    return SizedBox(
      height: tabH,
      child: Row(
        children: [
          Expanded(
            child: ScrollEdgeFade(
              axis: Axis.horizontal,
              fadeColor: theme.bgCanvas,
              child: ListView(
                scrollDirection: Axis.horizontal,
                children: [
                  for (final (i, thread) in tabs.indexed)
                    _ChatTab(
                      key: ValueKey<String>(thread.id),
                      thread: thread,
                      focusNode: _focusNodeFor(thread.id),
                      selected: thread.id == activeId,
                      streaming: ctrl.isThreadStreaming(thread.id),
                      reduceMotionOverride: ctrl.reduceMotionOverride,
                      onSelect: () => unawaited(ctrl.selectThread(thread.id)),
                      onClose: () => _closeTabWithFocusRecovery(tabs, i),
                      onCloseOthers: () {
                        for (final other in List<EngineThread>.of(tabs)) {
                          if (other.id != thread.id) {
                            unawaited(ctrl.closeTab(other.id));
                          }
                        }
                      },
                    ),
                  BistreIconButton(
                    icon: BistreUiIcon.plus,
                    size: 13,
                    dimension: 30,
                    semanticsLabel: l10n.t(L10nKey.shellTabsNewTab),
                    onPressed: () => unawaited(ctrl.createNewFolio()),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: BistreSpacing.s8),
          // The tabs show how many are open; the overview button names the count in
          // its hint and screen-reader label only.
          BistreIconButton(
            icon: BistreUiIcon.chevronDown,
            size: 13,
            dimension: 30,
            semanticsLabel: l10n.t(L10nKey.shellTabsCount, <String, Object?>{
              'count': tabs.length,
            }),
            onPressed: ctrl.openTabSwitcher,
          ),
        ],
      ),
    );
  }
}

class _ChatTab extends StatelessWidget {
  const _ChatTab({
    super.key,
    required this.thread,
    required this.focusNode,
    required this.selected,
    required this.streaming,
    required this.reduceMotionOverride,
    required this.onSelect,
    required this.onClose,
    required this.onCloseOthers,
  });

  final EngineThread thread;
  final FocusNode focusNode;
  final bool selected;
  final bool streaming;
  final bool reduceMotionOverride;
  final VoidCallback onSelect;
  final VoidCallback onClose;
  final VoidCallback onCloseOthers;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return Padding(
      padding: const EdgeInsetsDirectional.only(end: BistreSpacing.s4),
      child: ContextMenuRegion(
        entries: <ContextMenuEntry>[
          ContextMenuEntry(
            label: l10n.t(L10nKey.shellCloseTab),
            icon: BistreUiIcon.close,
            onSelected: onClose,
          ),
          ContextMenuEntry(
            label: l10n.t(L10nKey.shellTabsCloseOthers),
            icon: BistreUiIcon.close,
            onSelected: onCloseOthers,
          ),
        ],
        child: GestureDetector(
          excludeFromSemantics: true,
          onTertiaryTapUp: (_) => onClose(),
          child: BistreActionRow(
            selected: selected,
            builder: (_, hovered, hasFocusWithin) => DecoratedBox(
              // The open tab is a raised sheet; the one accent bar stays in the sidebar.
              decoration: selected
                  ? BoxDecoration(
                      color: theme.bgElevated,
                      borderRadius: BistreRadius.chip,
                      border: Border.all(
                        color: hasFocusWithin
                            ? theme.accentBrass
                            : theme.borderHairline,
                        width: hasFocusWithin ? 2 : 1,
                      ),
                    )
                  : BoxDecoration(
                      color: hovered ? theme.hoverTint : null,
                      borderRadius: BistreRadius.chip,
                      border: hasFocusWithin
                          ? Border.all(color: theme.accentBrass, width: 2)
                          : null,
                    ),
              child: Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(10, 2, 2, 2),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    BistreInteractive(
                      focusNode: focusNode,
                      selected: selected,
                      showDefaultFocusRing: false,
                      semanticsLabel: thread.title,
                      onTap: onSelect,
                      builder: (_, _, _) => ConstrainedBox(
                        constraints: const BoxConstraints(minHeight: 24),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (streaming) ...[
                              StreamingPulseDot(
                                color: theme.accentBrass,
                                reduceMotionOverride: reduceMotionOverride,
                              ),
                              const SizedBox(width: 6),
                            ],
                            ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 200),
                              child: OwnDirection(
                                text: thread.title,
                                child: InkText(
                                  thread.title,
                                  role: InkTextRole.captionMeta,
                                  color: selected
                                      ? theme.inkPrimary
                                      : theme.inkSecondary,
                                  maxLines: 1,
                                  softWrap: false,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    BistreIconButton(
                      icon: BistreUiIcon.close,
                      size: 11,
                      dimension: 24,
                      semanticsLabel: l10n.t(L10nKey.shellCloseTabNamed, {
                        'title': thread.title,
                      }),
                      onPressed: onClose,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
