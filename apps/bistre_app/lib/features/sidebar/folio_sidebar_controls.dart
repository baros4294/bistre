import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../design/controls/bistre_search_field.dart';
import '../../design/overlays/context_menu.dart';
import '../../design/overlays/popover_placement.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_decorations.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../shell/chrome/chat_header_actions.dart' show formatHeaderTooltip;
import '../shell/controller/folio_controller.dart';

/// Exhaustive interaction state machine for [FolioSidebar].
sealed class SidebarInteractionMode {
  const SidebarInteractionMode();

  bool get isSelectionMode => this is SidebarBulkSelectMode;
  Set<String> get selectedIds => const <String>{};
  bool get isBulkConfirmDelete => false;
  String? get renamingThreadId => null;
  String? get pendingDeleteThreadId => null;

  SidebarInteractionMode toggleSelectionMode() => isSelectionMode
      ? const SidebarBrowseMode()
      : const SidebarBulkSelectMode(selectedIds: <String>{});

  SidebarInteractionMode enterSelectionWith(String id) =>
      SidebarBulkSelectMode(selectedIds: {...selectedIds, id}, anchorId: id);

  SidebarInteractionMode toggleBulkSelection(String id) {
    final next = {...selectedIds};
    if (!next.remove(id)) next.add(id);
    return SidebarBulkSelectMode(selectedIds: next, anchorId: id);
  }

  SidebarInteractionMode selectRange(
    List<String> visibleIds,
    String targetId, {
    String? activeThreadId,
  }) {
    final targetIdx = visibleIds.indexOf(targetId);
    if (targetIdx < 0) return this;
    final anchor = this is SidebarBulkSelectMode
        ? (this as SidebarBulkSelectMode).anchorId ?? activeThreadId
        : activeThreadId;
    final anchorIdx = anchor == null ? targetIdx : visibleIds.indexOf(anchor);
    final lo = anchorIdx < 0 || targetIdx < anchorIdx ? targetIdx : anchorIdx;
    final hi = anchorIdx < 0 || targetIdx > anchorIdx ? targetIdx : anchorIdx;
    return SidebarBulkSelectMode(
      selectedIds: {...selectedIds, ...visibleIds.getRange(lo, hi + 1)},
      anchorId: targetId,
    );
  }

  SidebarInteractionMode withBulkConfirmDelete(bool confirming) =>
      switch (this) {
        SidebarBulkSelectMode(:final selectedIds, :final anchorId) =>
          SidebarBulkSelectMode(
            selectedIds: selectedIds,
            anchorId: anchorId,
            confirmingDelete: confirming && selectedIds.isNotEmpty,
          ),
        _ => this,
      };

  SidebarInteractionMode pruneMissing(Set<String> loadedIds) => switch (this) {
    SidebarBulkSelectMode(
      :final selectedIds,
      :final anchorId,
      :final confirmingDelete,
    ) =>
      selectedIds.every(loadedIds.contains)
          ? this
          : SidebarBulkSelectMode(
              selectedIds: selectedIds.where(loadedIds.contains).toSet(),
              anchorId: anchorId != null && loadedIds.contains(anchorId)
                  ? anchorId
                  : null,
              confirmingDelete:
                  confirmingDelete && selectedIds.any(loadedIds.contains),
            ),
    SidebarRenameMode(:final threadId) ||
    SidebarDeleteConfirmMode(
      :final threadId,
    ) when !loadedIds.contains(threadId) => const SidebarBrowseMode(),
    _ => this,
  };

  (SidebarInteractionMode next, bool handled) handleEscape() => switch (this) {
    SidebarBulkSelectMode(
      :final selectedIds,
      :final anchorId,
      confirmingDelete: true,
    ) =>
      (
        SidebarBulkSelectMode(selectedIds: selectedIds, anchorId: anchorId),
        true,
      ),
    SidebarBulkSelectMode() => (const SidebarBrowseMode(), true),
    SidebarDeleteConfirmMode() => (const SidebarBrowseMode(), true),
    _ => (this, false),
  };
}

final class SidebarBrowseMode extends SidebarInteractionMode {
  const SidebarBrowseMode();
}

final class SidebarRenameMode extends SidebarInteractionMode {
  const SidebarRenameMode(this.threadId);
  final String threadId;
  @override
  String get renamingThreadId => threadId;
}

final class SidebarDeleteConfirmMode extends SidebarInteractionMode {
  const SidebarDeleteConfirmMode(this.threadId);
  final String threadId;
  @override
  String get pendingDeleteThreadId => threadId;
}

final class SidebarBulkSelectMode extends SidebarInteractionMode {
  const SidebarBulkSelectMode({
    required this.selectedIds,
    this.anchorId,
    this.confirmingDelete = false,
  });

  @override
  final Set<String> selectedIds;
  final String? anchorId;
  final bool confirmingDelete;
  @override
  bool get isBulkConfirmDelete => confirmingDelete;
}

String sidebarScopeLabel(
  BistreLocalizationController l10n,
  SidebarThreadScope scope,
) => switch (scope) {
  SidebarThreadScope.active => l10n.t(L10nKey.sidebarScopeActive),
  SidebarThreadScope.pinned => l10n.t(L10nKey.sidebarScopePinned),
  SidebarThreadScope.archived => l10n.t(L10nKey.sidebarScopeArchived),
  SidebarThreadScope.all => l10n.t(L10nKey.sidebarScopeAll),
};

Widget _ltrCount(BistreThemeData theme, int count) => Directionality(
  textDirection: TextDirection.ltr,
  child: InkText.caption(
    '$count',
    color: theme.inkMuted,
    tabularFigures: true,
    singleLine: true,
  ),
);

Widget buildSidebarBrandHeader(
  BuildContext context,
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required VoidCallback onNewChat,
  String newChatShortcut = '',
  VoidCallback? onCloseSidebar,
}) => ConstrainedBox(
  constraints: const BoxConstraints(minHeight: 56),
  child: BistreSpacing.steb(14, 12, 12, 8).pad(
    bistreRow([
      BistreBrandMark(
        semanticsLabel: l10n.t(L10nKey.appTitle),
        size: 28 * iconScaleOf(context),
      ),
      const SizedBox(width: 9),
      InkText(
        l10n.t(L10nKey.appTitle),
        role: InkTextRole.titleMedium,
        singleLine: true,
      ).exp,
      DecoratedBox(
        decoration: BoxDecoration(
          color: theme.reducedEffects ? theme.accentWax : null,
          gradient: satinBronzeOrbGradient(theme),
          shape: BoxShape.circle,
          border: Border.all(
            color: theme.reducedEffects
                ? theme.borderControl
                : Color.lerp(
                    theme.accentWax,
                    theme.isDark
                        ? const Color(0xFFFFF4E0)
                        : const Color(0xFF4A270B),
                    0.32,
                  )!,
          ),
          boxShadow: satinBronzeShadows(theme),
        ),
        child: FolioMetallicBevelOverlay(
          circular: true,
          child: BistreIconButton(
            icon: BistreUiIcon.newChat,
            size: 15,
            dimension: 32,
            color: theme.onAccentWax,
            semanticsLabel: l10n.t(L10nKey.sidebarNewFolio),
            tooltip: onCloseSidebar == null
                ? formatHeaderTooltip(
                    l10n,
                    l10n.t(L10nKey.sidebarNewFolio),
                    newChatShortcut,
                  )
                : l10n.t(L10nKey.sidebarNewFolio),
            onPressed: onNewChat,
          ),
        ),
      ),
      if (onCloseSidebar != null) ...[
        const SizedBox(width: 4),
        BistreIconButton(
          icon: BistreUiIcon.sidebar,
          size: 15,
          dimension: 30,
          semanticsLabel: l10n.t(L10nKey.sidebarToggle),
          onPressed: onCloseSidebar,
        ),
      ],
    ], max: true),
  ),
);

Widget buildSidebarScopeBanner(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  FolioController ctrl,
) {
  final sc = ctrl.settingsController;
  return BistreSpacing.steb(12, 0, 12, 6).pad(
    bistreColumn([
      bistreRow([
        InkText.caption(
          sidebarScopeLabel(l10n, sc.sidebarThreadScope),
          color: theme.inkSecondary,
          singleLine: true,
        ).exp,
        _ltrCount(theme, ctrl.historyWindowController.filteredThreads.length),
        const SizedBox(width: 4),
        bistreCloseButton(
          l10n.t(L10nKey.sidebarScopeActive),
          () => sc.setSidebarThreadScope(SidebarThreadScope.active),
          size: 11,
          dimension: 22,
        ),
      ], max: true),
      const SizedBox(height: 4),
      const FolioDivider(),
    ]),
  );
}

Widget _buildChatSearchActions(
  BuildContext ctx,
  BistreThemeData theme,
  BistreLocalizationController l10n,
  FolioController ctrl, {
  required bool selectionMode,
  required FolioOverlayController scopeMenu,
  required LayerLink scopeMenuLink,
  required GlobalKey scopeMenuKey,
  required VoidCallback onToggleSelectionMode,
  bool showScopeButton = true,
}) {
  final sc = ctrl.settingsController;
  final filtered = sc.sidebarThreadScope != SidebarThreadScope.active;
  return bistreRow([
    if (showScopeButton)
      anchoredPopoverTrigger(
        targetKey: scopeMenuKey,
        controller: scopeMenu,
        link: scopeMenuLink,
        overlayBuilder: (_) => BistreAnchoredPopover(
          anchorContext: scopeMenuKey.currentContext ?? ctx,
          link: scopeMenuLink,
          onDismiss: scopeMenu.hide,
          preferredWidth: 168,
          preferredMaxHeight: 240,
          alignStart: false,
          preferBelow: true,
          reduceMotionOverride: ctrl.reduceMotionOverride,
          padding: const EdgeInsetsDirectional.all(6),
          child: contextMenuEntryList(
            [
              for (final scope in SidebarThreadScope.values)
                ContextMenuEntry(
                  icon: sc.sidebarThreadScope == scope
                      ? BistreUiIcon.check
                      : BistreUiIcon.chat,
                  label: sidebarScopeLabel(l10n, scope),
                  onSelected: () => sc.setSidebarThreadScope(scope),
                ),
            ],
            (e) {
              scopeMenu.hide();
              e.onSelected!();
            },
            autofocusFirst: true,
          ),
        ),
        builder: (_, isOpen) => BistreIconButton(
          key: const ValueKey<String>('sidebar_scope_filter_btn'),
          icon: BistreUiIcon.sliders,
          size: 14,
          dimension: 28,
          active: isOpen || filtered,
          color: isOpen || filtered ? theme.accentBrass : theme.inkSecondary,
          semanticsLabel: l10n.t(L10nKey.sidebarScopeLabel),
          onPressed: scopeMenu.toggle,
        ),
      ),
    BistreIconButton(
      key: const ValueKey<String>('sidebar_bulk_toggle_btn'),
      icon: BistreUiIcon.check,
      size: 14,
      dimension: 28,
      active: selectionMode,
      color: selectionMode
          ? (theme.reducedEffects ? theme.inkPrimary : theme.accentWax)
          : theme.inkSecondary,
      semanticsLabel: l10n.t(
        selectionMode ? L10nKey.sidebarBulkExit : L10nKey.sidebarBulkToggle,
      ),
      onPressed: onToggleSelectionMode,
    ),
  ], spacing: 4);
}

Widget buildSidebarSearchBar(
  BuildContext context,
  BistreThemeData theme,
  BistreLocalizationController l10n,
  FolioController ctrl, {
  required TextEditingController filterController,
  required FocusNode filterFocus,
  required bool hasFilter,
  required TextEditingController assistantFilterController,
  required FocusNode assistantFilterFocus,
  required bool hasAssistantFilter,
  required int Function() resolveAssistantVisibleCount,
  required ValueChanged<String> onAssistantFilterChanged,
  required VoidCallback onClearAssistantFilter,
  required VoidCallback onCreateAssistant,
  required bool selectionMode,
  required FolioOverlayController scopeMenu,
  required LayerLink scopeMenuLink,
  required GlobalKey scopeMenuKey,
  required VoidCallback onClearFilter,
  required VoidCallback onToggleSelectionMode,
  bool showScopeButton = true,
  bool showTrailingActions = true,
}) => BistreSpacing.steb(12, 0, 12, 10).pad(
  ConstrainedBox(
    constraints: const BoxConstraints(minHeight: 30),
    child: ListenableBuilder(
      listenable: ctrl.settingsController.sidebarList,
      builder: (ctx, _) {
        final tab = ctrl.sidebarTab;
        final isAssistant = tab == SidebarTab.assistant;
        final count = switch (tab) {
          SidebarTab.assistant => resolveAssistantVisibleCount(),
          SidebarTab.chat =>
            ctrl.historyWindowController.filteredThreads.length,
          SidebarTab.pinned =>
            ctrl.historyWindowController.pinnedThreads.length +
                ctrl.historyWindowController.filteredPinnedNodes.length,
        };
        final filtering = isAssistant ? hasAssistantFilter : hasFilter;
        final placeholder = l10n.t(
          isAssistant
              ? L10nKey.sidebarAssistantsSearchPlaceholder
              : L10nKey.sidebarFilterPlaceholder,
        );
        final searchField = BistreSearchField(
          key: ValueKey<bool>(isAssistant),
          controller: isAssistant
              ? assistantFilterController
              : filterController,
          focusNode: isAssistant ? assistantFilterFocus : filterFocus,
          inputKey: isAssistant ? const Key('sidebar_assistant_search') : null,
          counterKey: isAssistant ? const Key('sidebar_assistant_count') : null,
          placeholder: placeholder,
          semanticsLabel: placeholder,
          clearSemanticsLabel: l10n.t(L10nKey.settingsClearSearch),
          counterText: filtering ? '$count' : null,
          compact: true,
          canvasBase: false,
          onChanged: isAssistant
              ? onAssistantFilterChanged
              : ctrl.settingsController.setSidebarFilter,
          onClear: isAssistant ? onClearAssistantFilter : onClearFilter,
        );
        final trailingAction = !showTrailingActions
            ? null
            : switch (tab) {
                SidebarTab.assistant => BistreIconButton(
                  key: const Key('sidebar_add_assistant_btn'),
                  icon: BistreUiIcon.plus,
                  size: 15,
                  dimension: 28,
                  color: theme.accentBrass,
                  semanticsLabel: l10n.t(
                    L10nKey.settingsAssistantsCreateAction,
                  ),
                  tooltip: l10n.t(L10nKey.settingsAssistantsCreateAction),
                  onPressed: onCreateAssistant,
                ),
                SidebarTab.chat => _buildChatSearchActions(
                  ctx,
                  theme,
                  l10n,
                  ctrl,
                  selectionMode: selectionMode,
                  scopeMenu: scopeMenu,
                  scopeMenuLink: scopeMenuLink,
                  scopeMenuKey: scopeMenuKey,
                  onToggleSelectionMode: onToggleSelectionMode,
                  showScopeButton: showScopeButton,
                ),
                SidebarTab.pinned => null,
              };
        return bistreRow(
          [searchField.exp, ?trailingAction],
          spacing: BistreSpacing.s8,
          max: true,
        );
      },
    ),
  ),
);

Widget buildSidebarInlineRenameRow(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required TextEditingController controller,
  required FocusNode focusNode,
  required VoidCallback onCommit,
  required VoidCallback onCancel,
}) => BistreSpacing.only(b: 4).pad(
  Focus(
    canRequestFocus: false,
    skipTraversal: true,
    onKeyEvent: (_, event) {
      if (event is KeyDownEvent &&
          event.logicalKey == LogicalKeyboardKey.escape &&
          !isImeComposing(controller.value)) {
        onCancel();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    },
    child: bistreRow([
      QuillInput(
        controller: controller,
        focusNode: focusNode,
        placeholder: l10n.t(L10nKey.threadRenamePlaceholder),
        semanticsLabel: l10n.t(L10nKey.threadRenamePlaceholder),
        maxLines: 1,
        compact: true,
        onSubmitted: onCommit,
      ).exp,
      const SizedBox(width: 4),
      BistreIconButton(
        icon: BistreUiIcon.check,
        size: 14,
        dimension: 28,
        color: theme.statusOk,
        semanticsLabel: l10n.t(L10nKey.threadSave),
        onPressed: onCommit,
      ),
      bistreCloseButton(
        l10n.t(L10nKey.threadCancel),
        onCancel,
        size: 14,
        dimension: 28,
      ),
    ], max: true),
  ),
);
