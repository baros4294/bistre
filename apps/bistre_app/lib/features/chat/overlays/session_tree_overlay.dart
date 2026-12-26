import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/bistre_modal_dialog.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../feed/plain_preview.dart';

/// Visual DAG Session Tree / Undo Tree & `Ctrl+Alt+G` Jump-to-Earlier-Prompt overlay.
/// Displays every turn and sibling fork in the active thread so users can inspect branches
/// or jump cleanly to any earlier prompt without losing history.
class SessionTreeOverlay extends StatefulWidget {
  const SessionTreeOverlay({
    super.key,
    required this.controller,
    required this.onClose,
    this.onlyUserPrompts = false,
  });

  final FolioController controller;
  final VoidCallback onClose;
  final bool onlyUserPrompts;

  @override
  State<SessionTreeOverlay> createState() => _SessionTreeOverlayState();
}

class _SessionTreeOverlayState extends State<SessionTreeOverlay> {
  final TextEditingController _filterCtrl = TextEditingController();
  final FocusNode _filterFocus = FocusNode();
  final ScrollController _listScroll = ScrollController();
  String _query = '';
  int _selectedIndex = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _filterFocus.requestFocus();
    });
  }

  @override
  void dispose() {
    _filterCtrl.dispose();
    _filterFocus.dispose();
    _listScroll.dispose();
    super.dispose();
  }

  void _selectNode(FolioController ctrl, EngineTreeOutlineNode node) {
    final activeId = ctrl.activeThread?.id;
    widget.onClose();
    if (activeId != null) {
      unawaited(ctrl.revealNode(activeId, node.id));
    } else {
      ctrl.focusBranchNode(node.id);
    }
  }

  KeyEventResult _handleKeyEvent(
    FolioController ctrl,
    List<EngineTreeOutlineNode> filtered,
    KeyEvent event,
  ) {
    if (filtered.isEmpty || isImeComposing(_filterCtrl.value)) {
      return KeyEventResult.ignored;
    }
    final next = BistreListboxStep.nextIndex(
      event,
      currentIndex: _selectedIndex,
      itemCount: filtered.length,
    );
    if (next != null) {
      setState(() => _selectedIndex = next);
      BistreListboxScroll.revealScrollIndex(
        context,
        _listScroll,
        index: next,
        itemCount: filtered.length,
        reduceMotionOverride: ctrl.reduceMotionOverride,
      );
      return KeyEventResult.handled;
    }
    if (event is KeyDownEvent &&
        (event.logicalKey == LogicalKeyboardKey.enter ||
            event.logicalKey == LogicalKeyboardKey.numpadEnter)) {
      _selectNode(ctrl, filtered[_selectedIndex]);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final visibleIds = ctrl.visibleBranchNodes.map((n) => n.id).toSet();
    final outline = ctrl.treeOutline.isNotEmpty
        ? ctrl.treeOutline
        : <EngineTreeOutlineNode>[
            for (final n in ctrl.allThreadNodes)
              EngineTreeOutlineNode(
                id: n.id,
                parentId: n.parentId,
                role: n.role,
                preview: n.content,
                createdAtMs: n.createdAtMs,
              ),
          ];
    final byId = <String, EngineTreeOutlineNode>{
      for (final n in outline) n.id: n,
    };

    final filtered = outline
        .where((n) {
          if (widget.onlyUserPrompts && n.role != 'user') return false;
          if (_query.isEmpty) return true;
          return n.preview.toLowerCase().contains(_query);
        })
        .toList(growable: false);
    _selectedIndex = filtered.isEmpty
        ? 0
        : _selectedIndex.clamp(0, filtered.length - 1);

    return BistreModalDialog(
      title: widget.onlyUserPrompts
          ? l10n.t(L10nKey.chatTreeJumpPrompt)
          : l10n.t(L10nKey.chatTreeTitle),
      closeLabel: l10n.t(L10nKey.shellClose),
      onClose: widget.onClose,
      showDivider: true,
      maxWidth: 620,
      maxHeight: 540,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onKeyEvent: (_, event) => _handleKeyEvent(ctrl, filtered, event),
        child: bistreColumn([
          QuillInput(
            controller: _filterCtrl,
            focusNode: _filterFocus,
            placeholder: l10n.t(L10nKey.shellSearchPlaceholder),
            semanticsLabel: l10n.t(L10nKey.shellSearchPlaceholder),
            maxLines: 1,
            compact: true,
            submitOnEnter: false,
            onSubmitted: () {
              if (filtered.isNotEmpty && !isImeComposing(_filterCtrl.value)) {
                _selectNode(ctrl, filtered[_selectedIndex]);
              }
            },
            onChanged: (v) => setState(() {
              _query = v.trim().toLowerCase();
              _selectedIndex = 0;
            }),
          ),
          const SizedBox(height: 10),
          const FolioDivider(),
          const SizedBox(height: 8),
          BistreListboxLiveAnnouncement(
            announcement: filtered.isEmpty
                ? ''
                : '${_roleLabel(ctrl, l10n, filtered[_selectedIndex].role)}: ${plainPreview(filtered[_selectedIndex].preview)}',
          ),
          _buildList(theme, l10n, ctrl, filtered, visibleIds, byId).exp,
        ], max: true),
      ),
    );
  }

  Widget _buildList(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
    List<EngineTreeOutlineNode> filtered,
    Set<String> visibleIds,
    Map<String, EngineTreeOutlineNode> byId,
  ) {
    if (filtered.isEmpty) {
      return InkText.compact(
        l10n.t(L10nKey.chatTreeEmpty),
        color: theme.inkMuted,
      ).centered;
    }
    return ScrollEdgeFade(
      fadeColor: theme.bgElevated,
      child: ListView.builder(
        controller: _listScroll,
        itemCount: filtered.length,
        itemBuilder: (context, idx) {
          final node = filtered[idx];
          return _treeNodeRow(
            theme,
            depth: _depthOf(node, byId),
            onActivePath: visibleIds.contains(node.id),
            isSelected: idx == _selectedIndex,
            summary: plainPreview(node.preview),
            roleLabel: _roleLabel(ctrl, l10n, node.role),
            forkLabel: l10n.t(L10nKey.chatActionBranchNewChat),
            onHoverChanged: (inside) {
              if (inside && _selectedIndex != idx) {
                setState(() => _selectedIndex = idx);
              }
            },
            onSelect: () => _selectNode(ctrl, node),
            onFork: ctrl.isStreaming
                ? null
                : () {
                    widget.onClose();
                    unawaited(ctrl.branchIntoNewChat(node.id));
                  },
          );
        },
      ),
    );
  }

  static String _roleLabel(
    FolioController ctrl,
    BistreLocalizationController l10n,
    String role,
  ) => switch (role) {
    'assistant' =>
      ctrl.activeAssistant?.name ?? l10n.t(L10nKey.shellRoleAssistant),
    'compaction_summary' => l10n.t(L10nKey.chatCompactedTitle),
    'tool' => l10n.t(L10nKey.shellRoleTool),
    'user' =>
      ctrl.settings.userDisplayName.trim().isNotEmpty
          ? ctrl.settings.userDisplayName.trim()
          : l10n.t(L10nKey.shellRoleUser),
    _ => role,
  };

  static int _depthOf(
    EngineTreeOutlineNode node,
    Map<String, EngineTreeOutlineNode> byId,
  ) {
    var depth = 0;
    var cursor = node.parentId;
    while (cursor != null && depth < 12) {
      depth++;
      cursor = byId[cursor]?.parentId;
    }
    return depth;
  }
}

Widget _treeNodeRow(
  BistreThemeData theme, {
  required int depth,
  required bool onActivePath,
  required bool isSelected,
  required String summary,
  required String roleLabel,
  required String forkLabel,
  required VoidCallback onSelect,
  ValueChanged<bool>? onHoverChanged,
  VoidCallback? onFork,
}) {
  final clampedDepth = depth.clamp(0, 4);
  final activeFill = BistreHsv.blendOver(
    theme.accentBrass.withValues(alpha: theme.isDark ? 0.14 : 0.08),
    theme.bgElevated,
  );
  final card = BistreInteractive(
    semanticsLabel: '$roleLabel: $summary',
    selected: isSelected,
    showDefaultFocusRing: false,
    onHoverChanged: onHoverChanged,
    onTap: onSelect,
    builder: (_, hovered, focused) => bistrePanel(
      hovered || isSelected
          ? theme.hoverTint
          : onActivePath
          ? activeFill
          : null,
      radius: BistreRadius.card,
      border: focused || isSelected || onActivePath
          ? theme.accentBrass
          : theme.borderControl,
      borderWidth: focused || isSelected ? 1.5 : 1,
      padding: BistreSpacing.xy(10, 8),
      child: bistreRow(
        [
          bistreDot(onActivePath ? theme.accentBrass : theme.inkMuted, 7),
          bistreColumn(
            [
              InkText.caption(
                roleLabel,
                color: onActivePath ? theme.accentBrass : theme.inkMuted,
                fontWeight: onActivePath ? FontWeight.w600 : null,
              ),
              InkText.compact(
                summary,
                color: theme.inkPrimary,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ],
            spacing: 2,
            start: true,
          ).exp,
          if (onFork != null)
            BistreIconButton(
              icon: BistreUiIcon.branchTree,
              size: 14,
              dimension: 28,
              color: theme.inkSecondary,
              semanticsLabel: forkLabel,
              onPressed: onFork,
            ),
        ],
        spacing: 9,
        max: true,
      ),
    ),
  );
  return BistreSpacing.steb(
    clampedDepth > 0 ? (clampedDepth - 1) * 14.0 + 4.0 : 0,
    3,
    0,
    3,
  ).pad(
    clampedDepth > 0
        ? bistreRow([
            SizedBox(
              width: 2,
              height: 22,
              child: ColoredBox(
                color: onActivePath
                    ? theme.accentBrass.withValues(alpha: 0.45)
                    : theme.borderHairline,
              ),
            ),
            const SizedBox(width: 8),
            card.exp,
          ], max: true)
        : card,
  );
}
