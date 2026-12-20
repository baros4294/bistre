import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_action_row.dart';
import '../../design/controls/bistre_interactive.dart';
import '../../design/overlays/context_menu.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_decorations.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../chat/feed/content_direction.dart';
import '../shell/controller/folio_controller.dart';

const Map<ShortcutActivator, Intent> _kEnterOnlyShortcut =
    <ShortcutActivator, Intent>{
      SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
    };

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
      child: BistreActionRow(
        selected: isSelected,
        builder: (_, hovered, hasFocusWithin) {
          final showActions =
              hovered || hasFocusWithin || (isTouchPlatform && isSelected);
          return DecoratedBox(
            decoration: BoxDecoration(
              color: isSelected
                  ? theme.bgElevated
                  : (hovered ? theme.hoverTint : null),
              borderRadius: BistreRadius.card,
              border: hasFocusWithin
                  ? Border.all(color: theme.accentBrass, width: 1.4)
                  : null,
              boxShadow: isSelected ? theme.cardShadow : null,
            ),
            child: Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(10, 8, 8, 8),
              child: Row(
                children: [
                  Expanded(
                    child: BistreInteractive(
                      selected: isSelected,
                      semanticsLabel: assistant.name,
                      shortcuts: _kEnterOnlyShortcut,
                      onTap: onTap,
                      builder: (_, _, _) => Row(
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
                                  color: isSelected
                                      ? theme.accentBrass
                                      : theme.inkSecondary,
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
                                    color: theme.inkMuted,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  RestAccessibleActions(
                    visible: showActions,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        BistreIconButton(
                          icon: BistreUiIcon.edit,
                          size: 13,
                          dimension: 24,
                          semanticsLabel: l10n.t(
                            L10nKey.settingsAssistantsEditTitle,
                          ),
                          onPressed: onEdit,
                        ),
                        if (canDelete && onDelete != null)
                          BistreIconButton(
                            icon: BistreUiIcon.trash,
                            size: 13,
                            dimension: 24,
                            color: theme.inkMuted,
                            semanticsLabel: l10n.t(
                              L10nKey.settingsAssistantsDeleteAction,
                            ),
                            onPressed: onDelete,
                          ),
                      ],
                    ),
                  ),
                  if (!showActions && isSelected)
                    BistreIcon(
                      BistreUiIcon.check,
                      size: 13,
                      color: theme.accentBrass,
                    ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

class ThreadListTile extends StatelessWidget {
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

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return Padding(
      padding: const EdgeInsetsDirectional.only(bottom: 2),
      child: ContextMenuRegion(
        entries: <ContextMenuEntry>[
          ContextMenuEntry(
            label: thread.isPinned
                ? l10n.t(L10nKey.threadUnpin)
                : l10n.t(L10nKey.threadPin),
            icon: thread.isPinned ? BistreUiIcon.pinFilled : BistreUiIcon.pin,
            onSelected: onTogglePin,
          ),
          ContextMenuEntry(
            label: l10n.t(L10nKey.threadRename),
            icon: BistreUiIcon.edit,
            onSelected: onRename,
          ),
          ContextMenuEntry(
            label: l10n.t(L10nKey.threadRegenerateTitle),
            icon: BistreUiIcon.refresh,
            onSelected: onRegenerateTitle,
          ),
          ContextMenuEntry(
            label: l10n.t(L10nKey.threadDelete),
            icon: BistreUiIcon.trash,
            onSelected: onRequestDelete,
            destructive: true,
          ),
        ],
        child: BistreActionRow(
          selected: isSelected,
          builder: (_, hovered, hasFocusWithin) {
            // Touch has no hover: the open chat shows its actions.
            final showActions =
                hovered ||
                hasFocusWithin ||
                isConfirmingDelete ||
                (isTouchPlatform && isSelected);
            return DecoratedBox(
              decoration: BoxDecoration(
                color: isSelected
                    ? theme.bgElevated
                    : (hovered ? theme.hoverTint : null),
                borderRadius: BistreRadius.card,
                border: hasFocusWithin
                    ? Border.all(color: theme.accentBrass, width: 1.4)
                    : null,
                boxShadow: isSelected ? theme.cardShadow : null,
              ),
              child: Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(10, 8, 6, 8),
                child: Row(
                  children: [
                    Expanded(
                      child: BistreInteractive(
                        selected: isSelected,
                        semanticsLabel: thread.title,
                        shortcuts: _kEnterOnlyShortcut,
                        onTap: onTap,
                        builder: (_, _, _) => Row(
                          children: [
                            // The single bold rubric mark (`docs/DESIGN.md` §1.1).
                            if (isSelected)
                              Padding(
                                padding: const EdgeInsetsDirectional.only(
                                  end: 8,
                                ),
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
                                    text: thread.title,
                                    child: InkText(
                                      thread.title,
                                      role: isSelected
                                          ? InkTextRole.labelStrong
                                          : InkTextRole.bodyCompact,
                                      color: theme.inkPrimary,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                  if (subtitle != null && subtitle!.isNotEmpty)
                                    InkText(
                                      subtitle!,
                                      role: InkTextRole.captionMeta,
                                      color: theme.inkMuted,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                ],
                              ),
                            ),
                            if (runState != ThreadRunState.idle)
                              _RunStateMark(state: runState),
                          ],
                        ),
                      ),
                    ),
                    RestAccessibleActions(
                      visible: showActions,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          BistreIconButton(
                            icon: thread.isPinned
                                ? BistreUiIcon.pinFilled
                                : BistreUiIcon.pin,
                            size: 13,
                            dimension: 24,
                            color: thread.isPinned
                                ? theme.accentBrass
                                : theme.inkMuted,
                            semanticsLabel: thread.isPinned
                                ? l10n.t(L10nKey.threadUnpin)
                                : l10n.t(L10nKey.threadPin),
                            onPressed: onTogglePin,
                          ),
                          BistreIconButton(
                            icon: BistreUiIcon.edit,
                            size: 13,
                            dimension: 24,
                            semanticsLabel: l10n.t(L10nKey.threadRename),
                            onPressed: onRename,
                          ),
                          BistreIconButton(
                            icon: BistreUiIcon.refresh,
                            size: 13,
                            dimension: 24,
                            color: isGeneratingTitle
                                ? theme.accentBrass
                                : theme.inkMuted,
                            semanticsLabel: l10n.t(
                              L10nKey.threadRegenerateTitle,
                            ),
                            onPressed: isGeneratingTitle
                                ? null
                                : onRegenerateTitle,
                          ),
                          BistreIconButton(
                            icon: BistreUiIcon.trash,
                            size: 13,
                            dimension: 24,
                            color: isConfirmingDelete
                                ? theme.statusErr
                                : theme.inkMuted,
                            semanticsLabel: isConfirmingDelete
                                ? l10n.t(L10nKey.threadConfirmDelete)
                                : l10n.t(L10nKey.threadDelete),
                            onPressed: onRequestDelete,
                          ),
                        ],
                      ),
                    ),
                    if (!showActions && thread.isPinned)
                      Padding(
                        padding: const EdgeInsetsDirectional.only(end: 4),
                        child: BistreIcon(
                          BistreUiIcon.pinFilled,
                          size: 12,
                          color: theme.accentBrass.withValues(alpha: 0.78),
                        ),
                      ),
                  ],
                ),
              ),
            );
          },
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
      builder: (_, hovered, focused) => DecoratedBox(
        decoration: BoxDecoration(
          color: selected
              ? theme.bgElevated
              : (hovered ? theme.hoverTint : null),
          borderRadius: BistreRadius.control,
          border: focused
              ? Border.all(color: theme.accentBrass, width: 1.4)
              : null,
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

/// The sidebar's run mark: a 7 px dot whose colour and spoken label say whether the
/// chat is replying, waiting for an approval, has a new reply, or stopped with a problem.
class _RunStateMark extends StatelessWidget {
  const _RunStateMark({required this.state});

  final ThreadRunState state;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final (color, label) = switch (state) {
      ThreadRunState.running => (
        theme.accentBrass,
        l10n.t(L10nKey.sidebarRunRunning),
      ),
      ThreadRunState.awaitingApproval => (
        theme.statusWarn,
        l10n.t(L10nKey.sidebarRunAwaiting),
      ),
      ThreadRunState.doneUnread => (
        theme.accentWax,
        l10n.t(L10nKey.sidebarRunDoneUnread),
      ),
      ThreadRunState.failed => (
        theme.statusErr,
        l10n.t(L10nKey.sidebarRunFailed),
      ),
      ThreadRunState.idle => (theme.inkMuted, ''),
    };
    return Semantics(
      label: label,
      container: true,
      child: Padding(
        padding: const EdgeInsetsDirectional.symmetric(horizontal: 6),
        child: SizedBox.square(
          dimension: 7,
          child: DecoratedBox(
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
        ),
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
