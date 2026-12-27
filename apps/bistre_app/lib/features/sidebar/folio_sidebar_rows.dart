import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_action_row.dart';
import '../../design/controls/bistre_haptics.dart';
import '../../design/controls/bistre_interactive.dart';
import '../../design/controls/press_feedback.dart';
import '../../design/overlays/context_menu.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_decorations.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../shell/controller/folio_controller.dart';

export 'folio_sidebar_thread_tile.dart'
    show SidebarPinMark, SidebarPinMarkPainter, ThreadListTile;

List<ContextMenuEntry> buildThreadContextMenuEntries({
  required BistreLocalizationController l10n,
  required bool isPinned,
  required VoidCallback onTogglePin,
  required VoidCallback onRename,
  required VoidCallback onRegenerateTitle,
  required VoidCallback onRequestDelete,
  required bool isGeneratingTitle,
  required bool isConfirmingDelete,
}) => <ContextMenuEntry>[
  ContextMenuEntry(
    icon: isPinned ? BistreUiIcon.pinFilled : BistreUiIcon.pin,
    label: l10n.t(isPinned ? L10nKey.threadUnpin : L10nKey.threadPin),
    onSelected: onTogglePin,
  ),
  ContextMenuEntry(
    icon: BistreUiIcon.edit,
    label: l10n.t(L10nKey.threadRename),
    onSelected: onRename,
  ),
  ContextMenuEntry(
    icon: BistreUiIcon.refresh,
    label: l10n.t(L10nKey.threadRegenerateTitle),
    onSelected: isGeneratingTitle ? null : onRegenerateTitle,
  ),
  ContextMenuEntry(
    icon: BistreUiIcon.trash,
    label: l10n.t(
      isConfirmingDelete ? L10nKey.threadConfirmDelete : L10nKey.threadDelete,
    ),
    destructive: true,
    onSelected: onRequestDelete,
  ),
];

List<ContextMenuEntry> buildAssistantContextMenuEntries({
  required BistreLocalizationController l10n,
  required String assistantName,
  required bool canDelete,
  VoidCallback? onEdit,
  VoidCallback? onDelete,
}) => <ContextMenuEntry>[
  if (onEdit != null)
    ContextMenuEntry(
      icon: BistreUiIcon.edit,
      label: l10n.t(L10nKey.settingsAssistantsEditNamed, {
        'name': assistantName,
      }),
      onSelected: onEdit,
    ),
  if (canDelete && onDelete != null)
    ContextMenuEntry(
      icon: BistreUiIcon.trash,
      label: l10n.t(L10nKey.settingsAssistantsDeleteNamed, {
        'name': assistantName,
      }),
      destructive: true,
      onSelected: onDelete,
    ),
];

const Map<ShortcutActivator, Intent> _kEnterOnlyShortcut = {
  SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
};

Widget _sidebarRowFrame(
  BistreThemeData theme, {
  required bool isSelected,
  required bool forceShowActions,
  required EdgeInsetsGeometry padding,
  required String semanticsLabel,
  required VoidCallback onTap,
  required Widget leading,
  List<Widget>? actions,
  Widget Function(bool visible)? actionsBuilder,
  FocusNode? focusNode,
  Widget? restBadge,
  Widget? statusMark,
  bool hideActions = false,
  bool suppressActiveChrome = false,
}) => BistreActionRow(
  selected: isSelected,
  builder: (_, hovered, hasFocusWithin) {
    final showActions =
        !hideActions &&
        (hovered ||
            hasFocusWithin ||
            forceShowActions ||
            (isTouchPlatform && isSelected));
    final showSelectedChrome = isSelected && !suppressActiveChrome;
    final selectedFill = theme.reducedEffects
        ? theme.bgElevated
        : BistreHsv.blendOver(
            theme.accentWax.withValues(alpha: theme.isDark ? 0.18 : 0.11),
            theme.bgSurface,
          );
    return EaseDecoration(
      decoration: bistreBox(
        color: showSelectedChrome
            ? selectedFill
            : (!isSelected && hovered ? theme.hoverTint : null),
        radius: const BorderRadius.all(Radius.circular(9)),
        borderColor: hasFocusWithin
            ? theme.accentBrass
            : (showSelectedChrome && theme.reducedEffects
                  ? theme.borderControl
                  : null),
        borderWidth: hasFocusWithin ? 2 : 1,
      ),
      child: padding.pad(
        bistreRow([
          BistreInteractive(
            focusNode: focusNode,
            selected: isSelected,
            showDefaultFocusRing: false,
            semanticsLabel: semanticsLabel,
            shortcuts: _kEnterOnlyShortcut,
            onTap: onTap,
            builder: (_, _, _) => leading,
          ).exp,
          ?statusMark,
          if (!hideActions)
            RestAccessibleActions(
              visible: showActions,
              child: actionsBuilder != null
                  ? actionsBuilder(showActions)
                  : bistreRow(actions ?? const <Widget>[]),
            ),
          if (!showActions && restBadge != null) restBadge,
        ], max: true),
      ),
    );
  },
);

class AssistantListTile extends StatefulWidget {
  const AssistantListTile({
    super.key,
    required this.assistant,
    required this.isSelected,
    required this.canDelete,
    required this.onTap,
    this.onEdit,
    required this.onDelete,
    this.reduceMotionOverride = false,
    this.suppressActiveChrome = false,
  });

  final EngineAssistant assistant;
  final bool isSelected, canDelete, reduceMotionOverride, suppressActiveChrome;
  final VoidCallback onTap;
  final VoidCallback? onEdit, onDelete;

  @override
  State<AssistantListTile> createState() => _AssistantListTileState();
}

class _AssistantListTileState extends State<AssistantListTile> {
  final FolioOverlayController _menu = FolioOverlayController();

  Widget _buildIcon(BistreThemeData theme) {
    final slug = widget.assistant.iconSlug;
    if (slug.startsWith('emoji:')) {
      final emoji = slug.substring('emoji:'.length).trim();
      if (emoji.isNotEmpty) {
        return InkText.compact(emoji, singleLine: true).centered;
      }
    }
    return BistreUiIcon.assistant
        .glyph(15, widget.isSelected ? theme.accentBrass : theme.inkSecondary)
        .centered;
  }

  Widget _buildLeading(BistreThemeData theme) {
    final preview = widget.assistant.roleSubtitle.isNotEmpty
        ? widget.assistant.roleSubtitle
        : widget.assistant.systemPrompt;
    return bistreRow(
      [
        if (widget.isSelected && !widget.suppressActiveChrome)
          const RubricMark.bar(height: 16)
        else if (widget.isSelected)
          const SizedBox(width: kRubricMarkWidth + BistreSpacing.s8),
        SizedBox.square(
          dimension: 30,
          child: bistrePanel(
            widget.isSelected
                ? BistreHsv.blendOver(
                    theme.accentBrass.withValues(
                      alpha: theme.isDark ? 0.16 : 0.10,
                    ),
                    theme.bgElevated,
                  )
                : BistreHsv.blendOver(
                    theme.bgCanvas.withValues(
                      alpha: theme.isDark ? 0.55 : 0.72,
                    ),
                    theme.bgSurface,
                  ),
            radius: BistreRadius.control,
            border: widget.isSelected
                ? (theme.reducedEffects
                      ? theme.accentBrass
                      : theme.accentBrass.withValues(alpha: 0.28))
                : theme.borderHairline,
            child: _buildIcon(theme),
          ),
        ),
        bistreColumn([
          InkText(
            widget.assistant.name,
            role: widget.isSelected
                ? InkTextRole.labelStrong
                : InkTextRole.bodyCompact,
            color: theme.inkPrimary,
            singleLine: true,
          ),
          if (preview.isNotEmpty) InkText.caption(preview, singleLine: true),
        ], start: true).exp,
      ],
      spacing: 10,
      max: true,
    );
  }

  List<ContextMenuEntry> _buildEntries(BistreLocalizationController l10n) =>
      buildAssistantContextMenuEntries(
        l10n: l10n,
        assistantName: widget.assistant.name,
        canDelete: widget.canDelete,
        onEdit: widget.onEdit,
        onDelete: widget.onDelete,
      );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final hasActions =
        widget.onEdit != null || (widget.canDelete && widget.onDelete != null);
    return BistreSpacing.only(b: 3).pad(
      ContextMenuRegion(
        entriesBuilder: () => _buildEntries(l10n),
        child: GestureDetector(
          behavior: HitTestBehavior.translucent,
          onLongPress: isTouchPlatform && hasActions ? _menu.show : null,
          child: ValueListenableBuilder<bool>(
            valueListenable: _menu.openListenable,
            builder: (_, menuOpen, _) => _sidebarRowFrame(
              theme,
              isSelected: widget.isSelected,
              suppressActiveChrome: widget.suppressActiveChrome,
              forceShowActions: (isTouchPlatform && hasActions) || menuOpen,
              hideActions: !hasActions,
              padding: BistreSpacing.steb(10, 8, 8, 8),
              semanticsLabel: widget.assistant.name,
              onTap: widget.onTap,
              leading: _buildLeading(theme),
              actions: hasActions
                  ? [
                      BistreOverflowMenuButton(
                        controller: _menu,
                        semanticsLabel: joinSemanticsLabel(
                          widget.assistant.name,
                          l10n.t(L10nKey.chatActionMore),
                        ),
                        idleColor: theme.inkMuted,
                        reduceMotionOverride: widget.reduceMotionOverride,
                        menuBuilder: (_, close) =>
                            contextMenuEntryList(_buildEntries(l10n), (e) {
                              if (e.destructive) BistreHaptics.destructive();
                              close(immediate: true);
                              e.onSelected!();
                            }, autofocusFirst: true),
                      ),
                    ]
                  : const <Widget>[],
              restBadge: widget.isSelected
                  ? const BistreIcon.accent(BistreUiIcon.check, size: 13)
                  : null,
            ),
          ),
        ),
      ),
    );
  }
}

Widget quietSidebarAction(
  BistreThemeData theme, {
  required BistreUiIcon icon,
  required String label,
  required VoidCallback onTap,
  bool selected = false,
}) => BistreInteractive(
  selected: selected,
  semanticsLabel: label,
  onTap: onTap,
  builder: (_, hovered, _) => bistrePanel(
    selected ? theme.bgElevated : (hovered ? theme.hoverTint : null),
    radius: BistreRadius.control,
    padding: BistreSpacing.xy(10, 8),
    child: bistreRow(
      [
        icon.glyph(15, selected ? theme.accentBrass : theme.inkSecondary),
        InkText.compact(label, color: theme.inkPrimary, singleLine: true).exp,
      ],
      spacing: 9,
      max: true,
    ),
  ),
);

/// The assistant under a chat's title, only when it is not the default one (a subtitle that
/// repeats the default on every row says nothing).
String? sidebarAssistantSubtitle(FolioController ctrl, EngineThread thread) {
  if (ctrl.assistants.length < 2) return null;
  final a = ctrl.assistants
      .where((e) => e.id == thread.assistantId)
      .firstOrNull;
  return (a == null || a.isBuiltin) ? null : a.name;
}
