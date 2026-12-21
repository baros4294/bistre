import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_action_row.dart';
import '../../design/controls/bistre_haptics.dart';
import '../../design/controls/bistre_interactive.dart';
import '../../design/controls/bistre_status_mark.dart';
import '../../design/overlays/context_menu.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_decorations.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../chat/feed/content_direction.dart';
import '../shell/controller/folio_controller.dart';
import 'folio_sidebar_bulk_bar.dart';

const Map<ShortcutActivator, Intent> _kEnterOnlyShortcut =
    <ShortcutActivator, Intent>{
      SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
    };

Widget _rowActionBtn(
  BistreUiIcon icon,
  String label,
  VoidCallback? onPressed, {
  Color? color,
}) => BistreIconButton(
  icon: icon,
  size: 13,
  dimension: 24,
  color: color,
  semanticsLabel: label,
  onPressed: onPressed,
);

Widget _sidebarRowFrame(
  BistreThemeData theme, {
  required bool isSelected,
  required bool forceShowActions,
  required EdgeInsetsGeometry padding,
  required String semanticsLabel,
  required VoidCallback onTap,
  required Widget leading,
  required List<Widget> actions,
  FocusNode? focusNode,
  Widget? restBadge,
  bool hideActions = false,
}) => BistreActionRow(
  selected: isSelected,
  builder: (_, hovered, hasFocusWithin) {
    final showActions =
        !hideActions &&
        (hovered ||
            hasFocusWithin ||
            forceShowActions ||
            (isTouchPlatform && isSelected));
    return DecoratedBox(
      decoration: BoxDecoration(
        color: isSelected
            ? theme.bgElevated
            : (hovered ? theme.hoverTint : null),
        borderRadius: BistreRadius.card,
        border: hasFocusWithin
            ? Border.all(color: theme.accentBrass, width: 2)
            : null,
        boxShadow: isSelected ? theme.cardShadow : null,
      ),
      child: Padding(
        padding: padding,
        child: Row(
          children: [
            Expanded(
              child: BistreInteractive(
                focusNode: focusNode,
                selected: isSelected,
                showDefaultFocusRing: false,
                semanticsLabel: semanticsLabel,
                shortcuts: _kEnterOnlyShortcut,
                onTap: onTap,
                builder: (_, _, _) => leading,
              ),
            ),
            if (!hideActions)
              RestAccessibleActions(
                visible: showActions,
                child: Row(mainAxisSize: MainAxisSize.min, children: actions),
              ),
            if (!showActions && restBadge != null) restBadge,
          ],
        ),
      ),
    );
  },
);

class AssistantListTile extends StatelessWidget {
  const AssistantListTile({
    super.key,
    required this.assistant,
    required this.isSelected,
    required this.canDelete,
    required this.onTap,
    required this.onEdit,
    required this.onDelete,
  });

  final EngineAssistant assistant;
  final bool isSelected;
  final bool canDelete;
  final VoidCallback onTap;
  final VoidCallback onEdit;
  final VoidCallback? onDelete;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final preview = assistant.roleSubtitle.isNotEmpty
        ? assistant.roleSubtitle
        : assistant.systemPrompt;

    return Padding(
      padding: const EdgeInsetsDirectional.only(bottom: 3),
      child: _sidebarRowFrame(
        theme,
        isSelected: isSelected,
        forceShowActions: false,
        padding: const EdgeInsetsDirectional.fromSTEB(10, 8, 8, 8),
        semanticsLabel: assistant.name,
        onTap: onTap,
        leading: Row(
          children: [
            SizedBox.square(
              dimension: 28,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: isSelected
                      ? theme.bgSurface
                      : theme.bgCanvas.withValues(alpha: 0.7),
                  borderRadius: BistreRadius.control,
                ),
                child: Center(
                  child: AssistantIcon(
                    iconSlug: assistant.iconSlug,
                    size: 16,
                    color: isSelected ? theme.accentBrass : theme.inkSecondary,
                  ),
                ),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  InkText(
                    assistant.name,
                    role: isSelected
                        ? InkTextRole.labelStrong
                        : InkTextRole.bodyCompact,
                    color: theme.inkPrimary,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  if (preview.isNotEmpty)
                    InkText(
                      preview,
                      role: InkTextRole.captionMeta,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                ],
              ),
            ),
          ],
        ),
        actions: [
          _rowActionBtn(
            BistreUiIcon.edit,
            l10n.t(L10nKey.settingsAssistantsEditTitle),
            onEdit,
          ),
          if (canDelete && onDelete != null)
            _rowActionBtn(
              BistreUiIcon.trash,
              l10n.t(L10nKey.settingsAssistantsDeleteAction),
              onDelete,
              color: theme.inkMuted,
            ),
        ],
        restBadge: isSelected
            ? BistreIcon(BistreUiIcon.check, size: 13, color: theme.accentBrass)
            : null,
      ),
    );
  }
}

class ThreadListTile extends StatefulWidget {
  const ThreadListTile({
    super.key,
    required this.thread,
    required this.runState,
    required this.isSelected,
    required this.isConfirmingDelete,
    required this.isGeneratingTitle,
    required this.subtitle,
    required this.onTap,
    required this.onTogglePin,
    required this.onRename,
    required this.onRegenerateTitle,
    required this.onRequestDelete,
    this.onMoveToProject,
    this.onOpenInSplitView,
    this.confirmBeforeDelete = false,
    this.onCancelDelete,
    this.reduceMotionOverride = false,
    this.focusNode,
    this.selectionMode = false,
    this.isChecked = false,
  });

  final EngineThread thread;

  /// What the chat's run is doing: a small labelled mark at the row's end.
  final ThreadRunState runState;
  final bool isSelected;
  final bool isConfirmingDelete;
  final bool isGeneratingTitle;
  final String? subtitle;
  final VoidCallback onTap;
  final VoidCallback onTogglePin;
  final VoidCallback onRename;
  final VoidCallback onRegenerateTitle;
  final VoidCallback onRequestDelete;
  final VoidCallback? onMoveToProject;
  final VoidCallback? onOpenInSplitView;
  final bool confirmBeforeDelete;
  final VoidCallback? onCancelDelete;
  final bool reduceMotionOverride;
  final FocusNode? focusNode;
  final bool selectionMode;
  final bool isChecked;

  @override
  State<ThreadListTile> createState() => _ThreadListTileState();
}

class _ThreadListTileState extends State<ThreadListTile> {
  final FolioOverlayController _menu = FolioOverlayController();

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final entries = widget.selectionMode
        ? const <ContextMenuEntry>[]
        : buildThreadContextMenuEntries(
            l10n: l10n,
            isPinned: widget.thread.isPinned,
            onTogglePin: widget.onTogglePin,
            onMoveToProject: widget.onMoveToProject,
            onOpenInSplitView: widget.onOpenInSplitView,
            onRename: widget.onRename,
            onRegenerateTitle: widget.onRegenerateTitle,
            onRequestDelete: widget.onRequestDelete,
            isGeneratingTitle: widget.isGeneratingTitle,
            isConfirmingDelete: widget.isConfirmingDelete,
          );
    return Padding(
      padding: const EdgeInsetsDirectional.only(bottom: 2),
      child: ContextMenuRegion(
        entries: entries,
        child: ValueListenableBuilder<bool>(
          valueListenable: _menu.openListenable,
          builder: (_, menuOpen, _) => _sidebarRowFrame(
            theme,
            focusNode: widget.focusNode,
            isSelected: widget.selectionMode
                ? widget.isChecked
                : widget.isSelected,
            forceShowActions: widget.isConfirmingDelete || menuOpen,
            hideActions: widget.selectionMode,
            padding: const EdgeInsetsDirectional.fromSTEB(10, 8, 6, 8),
            semanticsLabel: widget.thread.title,
            onTap: widget.onTap,
            leading: Row(
              children: [
                if (widget.selectionMode)
                  SidebarSelectionCheckbox(checked: widget.isChecked)
                // The single bold rubric mark (`docs/DESIGN.md` §1.1).
                else if (widget.isSelected)
                  Padding(
                    padding: const EdgeInsetsDirectional.only(end: 8),
                    child: SizedBox(
                      width: kRubricMarkWidth,
                      height: 18,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: theme.accentWax,
                          borderRadius: BistreRadius.tiny,
                        ),
                      ),
                    ),
                  ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      OwnDirection(
                        text: widget.thread.title,
                        child: InkText(
                          widget.thread.title,
                          role: widget.isSelected
                              ? InkTextRole.labelStrong
                              : InkTextRole.bodyCompact,
                          color: theme.inkPrimary,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      if (widget.subtitle != null &&
                          widget.subtitle!.isNotEmpty)
                        InkText(
                          widget.subtitle!,
                          role: InkTextRole.captionMeta,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                    ],
                  ),
                ),
                if (widget.runState != ThreadRunState.idle)
                  _RunStateMark(state: widget.runState),
              ],
            ),
            actions: [
              BistreOverflowMenuButton(
                controller: _menu,
                semanticsLabel: l10n.t(L10nKey.shellHeaderChatActions),
                idleColor: theme.inkMuted,
                reduceMotionOverride: widget.reduceMotionOverride,
                onDismiss: widget.onCancelDelete,
                menuBuilder: (_, close) => contextMenuEntryList(entries, (e) {
                  if (e.destructive) {
                    BistreHaptics.destructive();
                    if (widget.confirmBeforeDelete &&
                        !widget.isConfirmingDelete) {
                      e.onSelected!();
                      return;
                    }
                  }
                  close(immediate: true);
                  e.onSelected!();
                }, autofocusFirst: true),
              ),
            ],
            restBadge: widget.thread.isPinned
                ? Padding(
                    padding: const EdgeInsetsDirectional.only(end: 4),
                    child: BistreIcon(
                      BistreUiIcon.pinFilled,
                      size: 12,
                      color: theme.accentBrass.withValues(alpha: 0.78),
                    ),
                  )
                : null,
          ),
        ),
      ),
    );
  }
}

class QuietSidebarAction extends StatelessWidget {
  const QuietSidebarAction({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.selected = false,
  });

  final BistreUiIcon icon;
  final String label;
  final VoidCallback onTap;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return BistreInteractive(
      selected: selected,
      semanticsLabel: label,
      excludeSemantics: true,
      onTap: onTap,
      builder: (_, hovered, _) => DecoratedBox(
        decoration: BoxDecoration(
          color: selected
              ? theme.bgElevated
              : (hovered ? theme.hoverTint : null),
          borderRadius: BistreRadius.control,
        ),
        child: Padding(
          padding: const EdgeInsetsDirectional.symmetric(
            horizontal: 10,
            vertical: 8,
          ),
          child: Row(
            children: [
              BistreIcon(
                icon,
                size: 15,
                color: selected ? theme.accentBrass : theme.inkSecondary,
              ),
              const SizedBox(width: 9),
              Expanded(
                child: InkText(
                  label,
                  role: InkTextRole.bodyCompact,
                  color: theme.inkPrimary,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The sidebar's run mark: a distinct geometric glyph and spoken label saying whether the
/// chat is replying, waiting for an approval, has a new reply, or stopped with a problem.
class _RunStateMark extends StatelessWidget {
  const _RunStateMark({required this.state});

  final ThreadRunState state;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final (shape, color, label) = switch (state) {
      ThreadRunState.running => (
        BistreStatusShape.ring,
        theme.accentBrass,
        l10n.t(L10nKey.sidebarRunRunning),
      ),
      ThreadRunState.awaitingApproval => (
        BistreStatusShape.triangle,
        theme.statusWarn,
        l10n.t(L10nKey.sidebarRunAwaiting),
      ),
      ThreadRunState.doneUnread => (
        BistreStatusShape.dot,
        theme.accentWax,
        l10n.t(L10nKey.sidebarRunDoneUnread),
      ),
      ThreadRunState.failed => (
        BistreStatusShape.cross,
        theme.statusErr,
        l10n.t(L10nKey.sidebarRunFailed),
      ),
      ThreadRunState.idle => (BistreStatusShape.dot, theme.inkMuted, ''),
    };
    return Padding(
      padding: const EdgeInsetsDirectional.symmetric(horizontal: 6),
      child: BistreStatusMark(
        shape: shape,
        color: color,
        size: 9,
        semanticsLabel: label,
      ),
    );
  }
}

/// The assistant under a chat's title, only when it is not the default one (a subtitle that
/// repeats the default on every row says nothing).
String? sidebarAssistantSubtitle(FolioController ctrl, EngineThread thread) {
  if (ctrl.assistants.length < 2) return null;
  final assistant = ctrl.assistants
      .where((a) => a.id == thread.assistantId)
      .firstOrNull;
  if (assistant == null || assistant.isBuiltin) return null;
  return assistant.name;
}
