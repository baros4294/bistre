import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_interactive.dart';
import '../../design/overlays/bistre_modal_dialog.dart';
import '../../design/overlays/context_menu.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/bistre_live_status.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';

/// Builds the thread row context menu entries (Pin/Unpin, Move to project, Rename, Regenerate, Delete).
List<ContextMenuEntry> buildThreadContextMenuEntries({
  required BistreLocalizationController l10n,
  required bool isPinned,
  required VoidCallback onTogglePin,
  required VoidCallback onRename,
  required VoidCallback onRegenerateTitle,
  required VoidCallback onRequestDelete,
  VoidCallback? onMoveToProject,
  VoidCallback? onOpenInSplitView,
}) => <ContextMenuEntry>[
  if (onOpenInSplitView != null)
    ContextMenuEntry(
      label: l10n.t(L10nKey.threadOpenInSplitView),
      icon: BistreUiIcon.sidebar,
      onSelected: onOpenInSplitView,
    ),
  ContextMenuEntry(
    label: isPinned ? l10n.t(L10nKey.threadUnpin) : l10n.t(L10nKey.threadPin),
    icon: isPinned ? BistreUiIcon.pinFilled : BistreUiIcon.pin,
    onSelected: onTogglePin,
  ),
  if (onMoveToProject != null)
    ContextMenuEntry(
      label: l10n.t(L10nKey.threadMoveToProject),
      icon: BistreUiIcon.folder,
      onSelected: onMoveToProject,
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
];

/// Pure-Widgets selection checkbox rendered on sidebar thread rows in selection mode.
class SidebarSelectionCheckbox extends StatelessWidget {
  const SidebarSelectionCheckbox({super.key, required this.checked});

  final bool checked;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return Padding(
      padding: const EdgeInsetsDirectional.only(end: 8),
      child: SizedBox.square(
        dimension: 16,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: checked ? theme.accentBrass : theme.bgCanvas,
            borderRadius: BistreRadius.tiny,
            border: Border.all(
              color: checked ? theme.accentBrass : theme.borderHairline,
              width: 1.2,
            ),
          ),
          child: checked
              ? Center(
                  child: BistreIcon(
                    BistreUiIcon.check,
                    size: 11,
                    color: theme.bgElevated,
                  ),
                )
              : null,
        ),
      ),
    );
  }
}

/// Compact pure-Widgets bulk action bar shown while sidebar selection mode is active.
class SidebarBulkActionBar extends StatelessWidget {
  const SidebarBulkActionBar({
    super.key,
    required this.selectedCount,
    required this.allVisibleSelected,
    required this.allSelectedPinned,
    required this.isConfirmingDelete,
    required this.hasVisibleThreads,
    required this.onToggleSelectAll,
    required this.onMove,
    required this.onTogglePin,
    required this.onDelete,
    required this.onCancel,
  });

  final int selectedCount;
  final bool allVisibleSelected;
  final bool allSelectedPinned;
  final bool isConfirmingDelete;
  final bool hasVisibleThreads;
  final VoidCallback onToggleSelectAll;
  final VoidCallback onMove;
  final VoidCallback onTogglePin;
  final VoidCallback onDelete;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(12, 0, 12, 8),
      child: FolioSurface(
        tone: FolioTone.elevated,
        borderRadius: BistreRadius.r8,
        padding: const EdgeInsetsDirectional.fromSTEB(10, 8, 8, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            _buildHeaderRow(theme, l10n),
            const SizedBox(height: 6),
            _buildActionsWrap(l10n),
            BistreLiveStatus(
              announcement: isConfirmingDelete
                  ? l10n.t(L10nKey.threadConfirmDelete)
                  : '',
              child: const SizedBox.shrink(),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHeaderRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) => Row(
    children: [
      Expanded(
        child: BistreLiveStatus.text(
          l10n.t(L10nKey.sidebarBulkSelectedCount, {'count': selectedCount}),
          role: InkTextRole.labelStrong,
          color: theme.inkPrimary,
          singleLine: true,
        ),
      ),
      if (hasVisibleThreads)
        _BulkChipButton(
          label: allVisibleSelected
              ? l10n.t(L10nKey.sidebarBulkDeselectAll)
              : l10n.t(L10nKey.sidebarBulkSelectAll),
          onTap: onToggleSelectAll,
        ),
      const SizedBox(width: 4),
      BistreIconButton(
        icon: BistreUiIcon.close,
        size: 13,
        dimension: 24,
        semanticsLabel: l10n.t(L10nKey.threadCancel),
        onPressed: onCancel,
      ),
    ],
  );

  Widget _buildActionsWrap(BistreLocalizationController l10n) {
    final hasSelection = selectedCount > 0;
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: [
        _BulkChipButton(
          icon: BistreUiIcon.folder,
          label: l10n.t(L10nKey.sidebarBulkMove),
          enabled: hasSelection,
          onTap: onMove,
        ),
        _BulkChipButton(
          icon: allSelectedPinned ? BistreUiIcon.pinFilled : BistreUiIcon.pin,
          label: allSelectedPinned
              ? l10n.t(L10nKey.sidebarBulkUnpin)
              : l10n.t(L10nKey.sidebarBulkPin),
          enabled: hasSelection,
          onTap: onTogglePin,
        ),
        _BulkChipButton(
          icon: BistreUiIcon.trash,
          label: isConfirmingDelete
              ? l10n.t(L10nKey.threadConfirmDelete)
              : l10n.t(L10nKey.sidebarBulkDelete),
          enabled: hasSelection,
          destructive: true,
          emphasized: isConfirmingDelete,
          onTap: onDelete,
        ),
      ],
    );
  }
}

class _BulkChipButton extends StatelessWidget {
  const _BulkChipButton({
    this.icon,
    required this.label,
    required this.onTap,
    this.enabled = true,
    this.destructive = false,
    this.emphasized = false,
  });

  final BistreUiIcon? icon;
  final String label;
  final VoidCallback onTap;
  final bool enabled;
  final bool destructive;
  final bool emphasized;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final fg = !enabled
        ? theme.inkMuted.withValues(alpha: 0.45)
        : destructive
        ? theme.statusErr
        : theme.inkPrimary;
    return BistreInteractive(
      enabled: enabled,
      excludeSemantics: true,
      semanticsLabel: label,
      onTap: enabled ? onTap : null,
      builder: (_, hovered, focused) => DecoratedBox(
        decoration: BoxDecoration(
          color: emphasized
              ? theme.statusErr.withValues(alpha: 0.14)
              : hovered && enabled
              ? theme.hoverTint
              : theme.bgCanvas.withValues(alpha: 0.7),
          borderRadius: BistreRadius.control,
          border: Border.all(
            color: focused
                ? theme.accentBrass
                : emphasized
                ? theme.statusErr
                : theme.borderHairline,
            width: focused ? 1.4 : 1,
          ),
        ),
        child: Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(8, 5, 8, 5),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (icon != null) ...[
                BistreIcon(icon!, size: 12, color: fg),
                const SizedBox(width: 5),
              ],
              InkText(label, role: InkTextRole.captionMeta, color: fg),
            ],
          ),
        ),
      ),
    );
  }
}

/// Pure-Widgets project picker dialog/popover for single or bulk "Move to project".
class SidebarProjectPickerDialog extends StatelessWidget {
  const SidebarProjectPickerDialog({
    super.key,
    required this.projects,
    required this.currentProjectId,
    required this.onSelect,
    required this.onClose,
  });

  final List<EngineProject> projects;
  final String? currentProjectId;
  final ValueChanged<String?> onSelect;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);

    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.escape): onClose,
      },
      child: FocusScope(
        autofocus: true,
        child: BistreModalDialog(
          title: l10n.t(L10nKey.threadMoveToProject),
          closeLabel: l10n.t(L10nKey.threadCancel),
          onClose: onClose,
          maxWidth: 340,
          maxHeight: 420,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _ProjectPickerRow(
                  icon: BistreUiIcon.chat,
                  label: l10n.t(L10nKey.chatInspectorNoProject),
                  selected: currentProjectId == null,
                  autofocus: true,
                  onTap: () => onSelect(null),
                ),
                for (final project in projects)
                  _ProjectPickerRow(
                    icon: BistreUiIcon.folder,
                    label: project.name,
                    selected: currentProjectId == project.id,
                    onTap: () => onSelect(project.id),
                  ),
                if (projects.isEmpty)
                  Padding(
                    padding: const EdgeInsetsDirectional.fromSTEB(10, 8, 10, 4),
                    child: InkText(
                      l10n.t(L10nKey.chatInspectorNoProject),
                      role: InkTextRole.captionMeta,
                      color: theme.inkMuted,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ProjectPickerRow extends StatelessWidget {
  const _ProjectPickerRow({
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
    this.autofocus = false,
  });

  final BistreUiIcon icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;
  final bool autofocus;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return Padding(
      padding: const EdgeInsetsDirectional.only(bottom: 4),
      child: BistreInteractive(
        selected: selected,
        autofocus: autofocus,
        excludeSemantics: true,
        semanticsLabel: label,
        onTap: onTap,
        builder: (_, hovered, focused) => DecoratedBox(
          decoration: BoxDecoration(
            color: selected
                ? theme.bgSurface
                : (hovered ? theme.hoverTint : null),
            borderRadius: BistreRadius.control,
            border: Border.all(
              color: focused
                  ? theme.accentBrass
                  : selected
                  ? theme.borderHairline
                  : theme.hoverTint.withValues(alpha: 0),
              width: focused ? 1.4 : 1,
            ),
          ),
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: minTapTarget),
            child: Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(10, 6, 10, 6),
              child: Row(
                children: [
                  BistreIcon(
                    icon,
                    size: 14,
                    color: selected ? theme.accentBrass : theme.inkSecondary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: InkText(
                      label,
                      role: selected
                          ? InkTextRole.labelStrong
                          : InkTextRole.bodyCompact,
                      color: theme.inkPrimary,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (selected)
                    BistreIcon(
                      BistreUiIcon.check,
                      size: 13,
                      color: theme.accentBrass,
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
