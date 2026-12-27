import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_action_row.dart';
import '../../design/controls/bistre_haptics.dart';
import '../../design/controls/bistre_interactive.dart';
import '../../design/controls/bistre_status_mark.dart';
import '../../design/controls/press_feedback.dart';
import '../../design/overlays/context_menu.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_decorations.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../chat/feed/content_direction.dart';
import '../shell/controller/folio_controller.dart';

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
    this.hasToolOverrides = false,
    this.reduceMotionOverride = false,
    this.suppressActiveChrome = false,
  });

  final EngineAssistant assistant;
  final bool isSelected,
      canDelete,
      hasToolOverrides,
      reduceMotionOverride,
      suppressActiveChrome;
  final VoidCallback onTap;
  final VoidCallback? onEdit, onDelete;

  @override
  State<AssistantListTile> createState() => _AssistantListTileState();
}

class _AssistantListTileState extends State<AssistantListTile> {
  final FolioOverlayController _menu = FolioOverlayController();

  Widget _buildGlyph(BistreThemeData theme) {
    final slug = widget.assistant.iconSlug;
    if (slug.startsWith('emoji:')) {
      final emoji = slug.substring('emoji:'.length).trim();
      if (emoji.isNotEmpty) {
        return SizedBox(
          width: 18,
          child: InkText.compact(emoji, singleLine: true).centered,
        );
      }
    }
    return BistreUiIcon.assistant.glyph(
      15,
      widget.isSelected ? theme.accentBrass : theme.inkSecondary,
    );
  }

  Widget _buildActiveRail(BistreThemeData theme) {
    final showRail = widget.isSelected && !widget.suppressActiveChrome;
    return EaseDecoration(
      decoration: BoxDecoration(
        color: showRail
            ? theme.accentBrass
            : theme.accentBrass.withValues(alpha: 0),
        borderRadius: const BorderRadius.all(Radius.circular(2)),
      ),
      child: const SizedBox(width: 2.5, height: 18),
    );
  }

  Widget _buildLeading(BistreThemeData theme) {
    final preview = widget.assistant.roleSubtitle.isNotEmpty
        ? widget.assistant.roleSubtitle
        : widget.assistant.systemPrompt;
    final modelId = widget.assistant.defaultModelId.trim();
    return bistreRow(
      [
        _buildActiveRail(theme),
        _buildGlyph(theme),
        bistreColumn(
          [
            bistreRow(
              [
                InkText(
                  widget.assistant.name,
                  role: widget.isSelected
                      ? InkTextRole.labelStrong
                      : InkTextRole.bodyCompact,
                  color: theme.inkPrimary,
                  singleLine: true,
                ).exp,
                if (widget.hasToolOverrides) bistreDot(theme.accentBrass, 5),
              ],
              spacing: 6,
              max: true,
            ),
            if (preview.isNotEmpty)
              InkText.caption(preview, color: theme.inkMuted, singleLine: true),
            if (modelId.isNotEmpty)
              InkText.caption(
                modelId,
                color: theme.inkSecondary,
                singleLine: true,
                tabularFigures: true,
              ),
          ],
          spacing: 1,
          start: true,
        ).exp,
      ],
      spacing: 8,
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
    return BistreSpacing.xy(0, 2).pad(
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
              padding: BistreSpacing.steb(6, 7, 6, 7),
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
            ),
          ),
        ),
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
    this.confirmBeforeDelete = false,
    this.onCancelDelete,
    this.reduceMotionOverride = false,
    this.focusNode,
  });

  final EngineThread thread;

  /// What the chat's run is doing: a small labelled mark at the row's end.
  final ThreadRunState runState;
  final bool isSelected, isConfirmingDelete, isGeneratingTitle;
  final String? subtitle;
  final VoidCallback onTap, onTogglePin, onRename, onRegenerateTitle;
  final VoidCallback onRequestDelete;
  final VoidCallback? onCancelDelete;
  final bool confirmBeforeDelete, reduceMotionOverride;
  final FocusNode? focusNode;

  @override
  State<ThreadListTile> createState() => _ThreadListTileState();
}

class _ThreadListTileState extends State<ThreadListTile> {
  final FocusNode _menuFocus = FocusNode(debugLabel: 'thread_tile_actions');
  FolioOverlayController? _menuCtrl;
  bool _menuOpen = false;

  @override
  void dispose() {
    _menuFocus.dispose();
    super.dispose();
  }

  void _openMenuFromRest() {
    final ctrl = _menuCtrl ??= FolioOverlayController();
    setState(() => _menuOpen = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) ctrl.show();
    });
  }

  List<ContextMenuEntry> _buildEntries(BistreLocalizationController l10n) =>
      buildThreadContextMenuEntries(
        l10n: l10n,
        isPinned: widget.thread.isPinned,
        onTogglePin: widget.onTogglePin,
        onRename: widget.onRename,
        onRegenerateTitle: widget.onRegenerateTitle,
        onRequestDelete: widget.onRequestDelete,
        isGeneratingTitle: widget.isGeneratingTitle,
        isConfirmingDelete: widget.isConfirmingDelete,
      );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context),
        title = widget.thread.title,
        actionsLabel = l10n.t(L10nKey.shellHeaderChatActions);
    return BistreSpacing.only(b: 2).pad(
      ContextMenuRegion(
        entriesBuilder: () => _buildEntries(l10n),
        child: _sidebarRowFrame(
          theme,
          focusNode: widget.focusNode,
          isSelected: widget.isSelected,
          forceShowActions: widget.isConfirmingDelete || _menuOpen,
          padding: BistreSpacing.steb(9, 7, 6, 7),
          semanticsLabel: joinSemanticsLabel(title, widget.subtitle),
          onTap: widget.onTap,
          statusMark: widget.runState != ThreadRunState.idle
              ? _runStateMark(theme, l10n, widget.runState)
              : null,
          leading: bistreRow([
            if (widget.isSelected) const RubricMark.bar(height: 18),
            bistreColumn([
              OwnDirection(
                text: widget.thread.title,
                child: InkText(
                  widget.thread.title,
                  role: widget.isSelected
                      ? InkTextRole.labelStrong
                      : InkTextRole.bodyCompact,
                  color: theme.inkPrimary,
                  singleLine: true,
                ),
              ),
              if (widget.subtitle case final sub? when sub.isNotEmpty)
                InkText.caption(sub, color: theme.inkMuted, singleLine: true),
            ], start: true).exp,
          ], max: true),
          actionsBuilder: (visible) {
            if (!visible) {
              return Semantics(
                button: true,
                enabled: true,
                label: actionsLabel,
                onTap: _openMenuFromRest,
                child: FocusableActionDetector(
                  focusNode: _menuFocus,
                  child: GestureDetector(
                    onTap: _openMenuFromRest,
                    child: const SizedBox(width: 1, height: 1),
                  ),
                ),
              );
            }
            return BistreOverflowMenuButton(
              controller: _menuCtrl,
              focusNode: _menuFocus,
              semanticsLabel: actionsLabel,
              idleColor: theme.inkMuted,
              reduceMotionOverride: widget.reduceMotionOverride,
              onDismiss: widget.onCancelDelete,
              onOpenChanged: (open) {
                if (_menuOpen != open) setState(() => _menuOpen = open);
              },
              menuBuilder: (_, close) =>
                  contextMenuEntryList(_buildEntries(l10n), (e) {
                    if (e.destructive) BistreHaptics.destructive();
                    if (!e.destructive ||
                        !widget.confirmBeforeDelete ||
                        widget.isConfirmingDelete) {
                      close(immediate: true);
                    }
                    e.onSelected!();
                  }, autofocusFirst: true),
            );
          },
          restBadge: widget.thread.isPinned
              ? BistreSpacing.only(e: 4).pad(
                  BistreUiIcon.pinFilled.glyph(
                    12,
                    theme.accentBrass.withValues(alpha: 0.78),
                  ),
                )
              : null,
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

/// The sidebar's run mark: a distinct geometric glyph and spoken label saying whether the
/// chat is replying, waiting for an approval, has a new reply, or stopped with a problem.
Widget _runStateMark(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  ThreadRunState state,
) {
  final (shape, color, key) = switch (state) {
    ThreadRunState.running => (
      BistreStatusShape.ring,
      theme.accentBrass,
      L10nKey.sidebarRunRunning,
    ),
    ThreadRunState.awaitingApproval => (
      BistreStatusShape.triangle,
      theme.statusWarn,
      L10nKey.sidebarRunAwaiting,
    ),
    ThreadRunState.doneUnread => (
      BistreStatusShape.dot,
      theme.accentWax,
      L10nKey.sidebarRunDoneUnread,
    ),
    ThreadRunState.failed => (
      BistreStatusShape.cross,
      theme.statusErr,
      L10nKey.sidebarRunFailed,
    ),
    ThreadRunState.idle => (BistreStatusShape.dot, theme.inkMuted, null),
  };
  return BistreSpacing.sym(6).pad(
    BistreStatusMark(
      shape: shape,
      color: color,
      size: 9,
      semanticsLabel: key == null ? '' : l10n.t(key),
    ),
  );
}

/// The assistant under a chat's title, only when it is not the default one (a subtitle that
/// repeats the default on every row says nothing).
String? sidebarAssistantSubtitle(FolioController ctrl, EngineThread thread) {
  if (ctrl.assistants.length < 2) return null;
  final a = ctrl.assistants
      .where((e) => e.id == thread.assistantId)
      .firstOrNull;
  return (a == null || a.isBuiltin) ? null : a.name;
}
