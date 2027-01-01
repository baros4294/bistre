import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_action_row.dart';
import '../../design/controls/bistre_focus_ring.dart';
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
import '../assistants/assistant_editor_helpers.dart'
    show resolveAssistantDisplayName;
import '../assistants/assistant_icon_catalog.dart';
import '../shell/controller/folio_controller.dart';

export 'folio_sidebar_thread_tile.dart' show ThreadListTile;

List<ContextMenuEntry> buildThreadContextMenuEntries({
  required BistreLocalizationController l10n,
  required bool isPinned,
  bool isArchived = false,
  required VoidCallback onTogglePin,
  VoidCallback? onToggleArchive,
  VoidCallback? onSelectThread,
  required VoidCallback onRename,
  required VoidCallback onRegenerateTitle,
  required VoidCallback onRequestDelete,
  required bool isGeneratingTitle,
  required bool isConfirmingDelete,
}) => <ContextMenuEntry>[
  if (onSelectThread != null)
    ContextMenuEntry(
      icon: BistreUiIcon.check,
      label: l10n.t(L10nKey.threadSelect),
      onSelected: onSelectThread,
    ),
  ContextMenuEntry(
    icon: isPinned ? BistreUiIcon.pinFilled : BistreUiIcon.pin,
    label: l10n.t(isPinned ? L10nKey.threadUnpin : L10nKey.threadPin),
    onSelected: onTogglePin,
  ),
  if (onToggleArchive != null)
    ContextMenuEntry(
      icon: BistreUiIcon.folder,
      label: l10n.t(
        isArchived ? L10nKey.threadUnarchive : L10nKey.threadArchive,
      ),
      onSelected: onToggleArchive,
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
  required double minContentHeight,
  required String semanticsLabel,
  required VoidCallback onTap,
  required Widget leading,
  List<Widget> actions = const <Widget>[],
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
    final decoration = showSelectedChrome
        ? folioActiveCardDecoration(theme)
        : bistreBox(
            color: !isSelected && hovered ? theme.hoverTint : null,
            radius: BistreRadius.card,
          );
    return BistreFocusWithinRing(
      hasFocusWithin: hasFocusWithin,
      borderRadius: BistreRadius.card,
      child: EaseDecoration(
        decoration: decoration,
        child: folioBookmarkedChild(
          theme,
          active: showSelectedChrome,
          vInset: 8,
          child: padding.pad(
            ConstrainedBox(
              constraints: BoxConstraints(minHeight: minContentHeight),
              child: bistreRow([
                BistreInteractive(
                  selected: isSelected,
                  showDefaultFocusRing: false,
                  semanticsLabel: semanticsLabel,
                  shortcuts: _kEnterOnlyShortcut,
                  onTap: onTap,
                  builder: (_, _, _) => leading,
                ).exp,
                if (!hideActions)
                  RestAccessibleActions(
                    visible: showActions,
                    child: bistreRow(actions),
                  ),
              ], max: true),
            ),
          ),
        ),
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

  @override
  void dispose() {
    _menu.dispose();
    super.dispose();
  }

  Widget _buildGlyph(BistreThemeData theme) => folioIconPlaque(
    theme,
    size: 28,
    accented: widget.isSelected,
    host: widget.isSelected ? theme.bgElevated : theme.bgSurface,
    child: buildAssistantIconGlyph(
      context,
      widget.assistant.iconSlug,
      size: 15,
      color: widget.isSelected ? theme.accentBrass : theme.inkSecondary,
    ),
  );

  Widget _buildLeading(BistreThemeData theme, String displayName) {
    final preview = widget.assistant.roleSubtitle.isNotEmpty
        ? widget.assistant.roleSubtitle
        : widget.assistant.systemPrompt;
    final modelId = widget.assistant.defaultModelId.trim();
    return bistreRow(
      [
        _buildGlyph(theme),
        bistreColumn(
          [
            bistreRow(
              [
                InkText(
                  displayName,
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
              Directionality(
                textDirection: TextDirection.ltr,
                child: InkText.caption(
                  modelId,
                  color: theme.inkSecondary,
                  singleLine: true,
                  tabularFigures: true,
                ),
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

  List<ContextMenuEntry> _buildEntries(
    BistreLocalizationController l10n,
    String displayName,
  ) => buildAssistantContextMenuEntries(
    l10n: l10n,
    assistantName: displayName,
    canDelete: widget.canDelete,
    onEdit: widget.onEdit,
    onDelete: widget.onDelete,
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final displayName = resolveAssistantDisplayName(widget.assistant, l10n);
    final hasActions =
        widget.onEdit != null || (widget.canDelete && widget.onDelete != null);
    final touch =
        isTouchPlatform || ViewportLayoutScope.isTouchViewportOf(context);
    return BistreSpacing.xy(0, 2).pad(
      ContextMenuRegion(
        entriesBuilder: () => _buildEntries(l10n, displayName),
        child: GestureDetector(
          behavior: HitTestBehavior.translucent,
          onLongPress: isTouchPlatform && hasActions ? _menu.show : null,
          child: ValueListenableBuilder<bool>(
            valueListenable: _menu.mountedListenable,
            builder: (_, menuOpen, _) => _sidebarRowFrame(
              theme,
              isSelected: widget.isSelected,
              suppressActiveChrome: widget.suppressActiveChrome,
              forceShowActions: (isTouchPlatform && hasActions) || menuOpen,
              hideActions: !hasActions,
              padding: BistreSpacing.steb(13, 8, 6, 8),
              minContentHeight: touch ? 30.0 : 18.0,
              semanticsLabel: displayName,
              onTap: widget.onTap,
              leading: _buildLeading(theme, displayName),
              actions: hasActions
                  ? [
                      BistreOverflowMenuButton(
                        controller: _menu,
                        semanticsLabel: joinSemanticsLabel(
                          displayName,
                          l10n.t(L10nKey.chatActionMore),
                        ),
                        idleColor: theme.inkSecondary,
                        reduceMotionOverride: widget.reduceMotionOverride,
                        menuBuilder: (_, close) => contextMenuEntryList(
                          _buildEntries(l10n, displayName),
                          (e) {
                            if (e.destructive) BistreHaptics.destructive();
                            close(immediate: true);
                            e.onSelected!();
                          },
                          autofocusFirst: true,
                        ),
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
