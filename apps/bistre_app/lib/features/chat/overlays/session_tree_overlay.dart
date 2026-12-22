import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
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
  String _query = '';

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
    super.dispose();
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

    return BistreModalDialog(
      title: widget.onlyUserPrompts
          ? l10n.t(L10nKey.chatTreeJumpPrompt)
          : l10n.t(L10nKey.chatTreeTitle),
      closeLabel: l10n.t(L10nKey.settingsClose),
      onClose: widget.onClose,
      maxWidth: 620,
      maxHeight: 540,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          QuillInput(
            controller: _filterCtrl,
            focusNode: _filterFocus,
            placeholder: l10n.t(L10nKey.shellSearchPlaceholder),
            semanticsLabel: l10n.t(L10nKey.shellSearchPlaceholder),
            maxLines: 1,
            compact: true,
            onSubmitted: () {},
            onChanged: (v) => setState(() => _query = v.trim().toLowerCase()),
          ),
          const SizedBox(height: 10),
          const FolioDivider(),
          const SizedBox(height: 8),
          (filtered.isEmpty
                  ? InkText.compact(
                      l10n.t(L10nKey.chatTreeEmpty),
                      color: theme.inkMuted,
                    ).centered
                  : ScrollEdgeFade(
                      fadeColor: theme.bgElevated,
                      child: ListView.builder(
                        itemCount: filtered.length,
                        itemBuilder: (context, idx) {
                          final node = filtered[idx];
                          final onActivePath = visibleIds.contains(node.id);
                          final depth = _depthOf(node, byId);
                          return _treeNodeRow(
                            theme,
                            depth: depth,
                            onActivePath: onActivePath,
                            summary: plainPreview(node.preview),
                            roleLabel: node.role == 'assistant'
                                ? ctrl.activeAssistant?.name ??
                                      l10n.t(L10nKey.shellRoleAssistant)
                                : node.role == 'compaction_summary'
                                ? l10n.t(L10nKey.chatCompactedTitle)
                                : ctrl.settings.userDisplayName
                                      .trim()
                                      .isNotEmpty
                                ? ctrl.settings.userDisplayName.trim()
                                : l10n.t(L10nKey.shellRoleUser),
                            forkLabel: l10n.t(L10nKey.chatActionBranchNewChat),
                            onSelect: () {
                              final activeId = ctrl.activeThread?.id;
                              widget.onClose();
                              if (activeId != null) {
                                unawaited(ctrl.revealNode(activeId, node.id));
                              } else {
                                ctrl.focusBranchNode(node.id);
                              }
                            },
                            onFork: ctrl.isStreaming
                                ? null
                                : () {
                                    widget.onClose();
                                    unawaited(ctrl.branchIntoNewChat(node.id));
                                  },
                          );
                        },
                      ),
                    ))
              .exp,
        ],
      ),
    );
  }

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
  required String summary,
  required String roleLabel,
  required String forkLabel,
  required VoidCallback onSelect,
  VoidCallback? onFork,
}) => BistreSpacing.steb((depth.clamp(0, 4) * 14).toDouble(), 3, 0, 3).pad(
  BistreInteractive(
    semanticsLabel: '$roleLabel: $summary',
    selected: onActivePath,
    showDefaultFocusRing: false,
    onTap: onSelect,
    builder: (_, hovered, focused) => bistrePanel(
      hovered
          ? theme.hoverTint
          : onActivePath
          ? theme.bgSurface.withValues(alpha: 0.72)
          : null,
      radius: BistreRadius.card,
      border: focused
          ? theme.accentBrass
          : onActivePath
          ? theme.accentBrass.withValues(alpha: 0.55)
          : theme.borderHairline.withValues(alpha: 0.6),
      borderWidth: focused ? 1.5 : 1,
      child: BistreSpacing.xy(10, 8).pad(
        Row(
          spacing: 9,
          children: [
            SizedBox(
              width: 7,
              height: 7,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: onActivePath
                      ? theme.accentBrass
                      : theme.inkMuted.withValues(alpha: 0.45),
                  shape: BoxShape.circle,
                ),
              ),
            ),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 2,
              children: [
                InkText.caption(
                  roleLabel,
                  color: onActivePath ? theme.accentBrass : theme.inkMuted,
                ),
                InkText.compact(
                  summary,
                  color: theme.inkPrimary,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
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
        ),
      ),
    ),
  ),
);
