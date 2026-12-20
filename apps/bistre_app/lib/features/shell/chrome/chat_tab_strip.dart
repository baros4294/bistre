import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/press_feedback.dart';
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
    final liveIds = <String>{for (final t in tabs) t.id};
    final staleIds = <String>[
      for (final id in _tabFocusNodes.keys)
        if (!liveIds.contains(id)) id,
    ];
    for (final id in staleIds) {
      final stale = _tabFocusNodes.remove(id);
      if (stale != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) => stale.dispose());
      }
    }
  }

  void _closeTabWithFocusRecovery(List<EngineThread> tabs, int index) {
    final closing = tabs[index];
    final remaining = <EngineThread>[
      for (var i = 0; i < tabs.length; i++)
        if (i != index) tabs[i],
    ];
    FocusNode? nextFocus;
    if (remaining.length >= 2) {
      final adjacent = remaining[index.clamp(0, remaining.length - 1)];
      nextFocus = _focusNodeFor(adjacent.id);
    }
    unawaited(widget.controller.closeTab(closing.id));
    if (nextFocus != null) {
      restoreFocusNextFrame(nextFocus);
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
    final tabs = widget.controller.openTabs;
    _pruneFocusNodes(tabs);
    if (tabs.length < 2) return const SizedBox.shrink();
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final activeId = widget.controller.activeThread?.id;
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
                      streaming: widget.controller.isThreadStreaming(thread.id),
                      reduceMotionOverride:
                          widget.controller.reduceMotionOverride,
                      onSelect: () =>
                          unawaited(widget.controller.selectThread(thread.id)),
                      onClose: () => _closeTabWithFocusRecovery(tabs, i),
                      onCloseOthers: () {
                        for (final other in List<EngineThread>.of(tabs)) {
                          if (other.id != thread.id) {
                            unawaited(widget.controller.closeTab(other.id));
                          }
                        }
                      },
                    ),
                  BistreIconButton(
                    icon: BistreUiIcon.plus,
                    size: 13,
                    dimension: 30,
                    semanticsLabel: l10n.t(L10nKey.shellTabsNewTab),
                    onPressed: () =>
                        unawaited(widget.controller.createNewFolio()),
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
            onPressed: widget.controller.openTabSwitcher,
          ),
        ],
      ),
    );
  }
}

class _ChatTab extends StatefulWidget {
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
  State<_ChatTab> createState() => _ChatTabState();
}

class _ChatTabState extends State<_ChatTab> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return Padding(
      padding: const EdgeInsetsDirectional.only(end: BistreSpacing.s4),
      child: Semantics(
        button: true,
        selected: widget.selected,
        label: widget.thread.title,
        child: ContextMenuRegion(
          entries: <ContextMenuEntry>[
            ContextMenuEntry(
              label: l10n.t(L10nKey.shellCloseTab),
              icon: BistreUiIcon.close,
              onSelected: widget.onClose,
            ),
            ContextMenuEntry(
              label: l10n.t(L10nKey.shellTabsCloseOthers),
              icon: BistreUiIcon.close,
              onSelected: widget.onCloseOthers,
            ),
          ],
          child: FocusableActionDetector(
            focusNode: widget.focusNode,
            mouseCursor: SystemMouseCursors.click,
            onShowFocusHighlight: (v) => setState(() => _focused = v),
            actions: <Type, Action<Intent>>{
              ActivateIntent: CallbackAction<ActivateIntent>(
                onInvoke: (_) {
                  widget.onSelect();
                  return null;
                },
              ),
            },
            child: PressFeedback(
              pressScale: kRowPressScale,
              hoverScale: 1,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: widget.onSelect,
                onTertiaryTapUp: (_) => widget.onClose(),
                child: DecoratedBox(
                  // The open tab is a raised sheet; the one accent bar stays in the sidebar.
                  decoration: widget.selected
                      ? BoxDecoration(
                          color: theme.bgElevated,
                          borderRadius: BistreRadius.chip,
                          border: Border.all(
                            color: _focused
                                ? theme.accentBrass
                                : theme.borderHairline,
                            width: _focused ? 2 : 1,
                          ),
                        )
                      : BoxDecoration(
                          borderRadius: BistreRadius.chip,
                          border: _focused
                              ? Border.all(color: theme.accentBrass, width: 2)
                              : null,
                        ),
                  child: Padding(
                    padding: const EdgeInsetsDirectional.fromSTEB(10, 2, 2, 2),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (widget.streaming) ...[
                          StreamingPulseDot(
                            color: theme.accentBrass,
                            reduceMotionOverride: widget.reduceMotionOverride,
                          ),
                          const SizedBox(width: 6),
                        ],
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 200),
                          child: OwnDirection(
                            text: widget.thread.title,
                            child: InkText(
                              widget.thread.title,
                              role: InkTextRole.captionMeta,
                              color: widget.selected
                                  ? theme.inkPrimary
                                  : theme.inkSecondary,
                              maxLines: 1,
                              softWrap: false,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ),
                        BistreIconButton(
                          icon: BistreUiIcon.close,
                          size: 11,
                          dimension: 24,
                          semanticsLabel: l10n.t(L10nKey.shellCloseTab),
                          onPressed: widget.onClose,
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
    );
  }
}
