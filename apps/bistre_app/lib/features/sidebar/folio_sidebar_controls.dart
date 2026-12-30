import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../design/controls/press_feedback.dart';
import '../../design/overlays/context_menu.dart';
import '../../design/overlays/popover_placement.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_decorations.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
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
  VoidCallback? onCloseSidebar,
}) => ConstrainedBox(
  constraints: const BoxConstraints(minHeight: BistreSpacing.topBarHeight),
  child: BistreSpacing.xy(12, 8).pad(
    bistreRow([
      EngravedIcon(
        assetPath: 'assets/icons/bistre_icon.vec',
        semanticsLabel: l10n.t(L10nKey.appTitle),
        size: 20 * iconScaleOf(context),
      ),
      const SizedBox(width: 8),
      InkText.title(l10n.t(L10nKey.appTitle)).exp,
      AdaptiveTapTarget(
        compact: true,
        child: BistreIconButton(
          icon: BistreUiIcon.newChat,
          size: 15,
          dimension: 30,
          color: theme.inkPrimary,
          semanticsLabel: l10n.t(L10nKey.sidebarNewFolio),
          tooltip: onCloseSidebar == null
              ? l10n.t(L10nKey.shellTooltipWithShortcut, {
                  'label': l10n.t(L10nKey.sidebarNewFolio),
                  'shortcut': 'Ctrl+N',
                })
              : l10n.t(L10nKey.sidebarNewFolio),
          onPressed: onNewChat,
        ),
      ),
      if (onCloseSidebar != null) ...[
        const SizedBox(width: 4),
        AdaptiveTapTarget(
          compact: true,
          child: BistreIconButton(
            icon: BistreUiIcon.sidebar,
            size: 15,
            dimension: 30,
            semanticsLabel: l10n.t(L10nKey.sidebarToggle),
            onPressed: onCloseSidebar,
          ),
        ),
      ],
    ], max: true),
  ),
);

Widget buildSidebarScopeBanner(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  FolioController ctrl,
) => BistreSpacing.steb(12, 0, 12, 6).pad(
  bistreColumn([
    bistreRow([
      InkText.caption(
        sidebarScopeLabel(l10n, ctrl.sidebarThreadScope),
        color: theme.inkSecondary,
        singleLine: true,
      ).exp,
      _ltrCount(theme, ctrl.filteredThreads.length),
      const SizedBox(width: 4),
      AdaptiveTapTarget(
        compact: true,
        child: bistreCloseButton(
          l10n.t(L10nKey.sidebarScopeActive),
          () => ctrl.setSidebarThreadScope(SidebarThreadScope.active),
          size: 11,
          dimension: 22,
        ),
      ),
    ], max: true),
    const SizedBox(height: 4),
    const FolioDivider(),
  ]),
);

Widget buildSidebarSearchBar(
  BuildContext context,
  BistreThemeData theme,
  BistreLocalizationController l10n,
  FolioController ctrl, {
  required TextEditingController filterController,
  required FocusNode filterFocus,
  required bool filterFocused,
  required bool hasFilter,
  required bool selectionMode,
  required FolioOverlayController scopeMenu,
  required LayerLink scopeMenuLink,
  required GlobalKey scopeMenuKey,
  required VoidCallback onClearFilter,
  required VoidCallback onToggleSelectionMode,
}) => BistreSpacing.steb(12, 0, 12, 10).pad(
  Focus(
    canRequestFocus: false,
    skipTraversal: true,
    onKeyEvent: (node, event) {
      if (hasFilter &&
          event is KeyDownEvent &&
          event.logicalKey == LogicalKeyboardKey.escape &&
          !isImeComposing(filterController.value) &&
          !(node.context
                  ?.findAncestorWidgetOfExactType<BistreOverlayFocusTrap>()
                  ?.active ??
              false)) {
        onClearFilter();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    },
    child: EaseDecoration(
      decoration: bistreBox(
        color: filterFocused || theme.reducedEffects
            ? theme.bgElevated
            : theme.recessedSurfaceOn(theme.bgSurface, lightDepth: 0.05),
        radius: BistreRadius.control,
        borderColor: filterFocused
            ? theme.accentBrass
            : (theme.reducedEffects
                  ? theme.borderControl
                  : theme.borderHairline.withValues(
                      alpha: theme.borderHairline.a * 0.6,
                    )),
        borderWidth: filterFocused ? 1.5 : 1,
      ),
      child: BistreSpacing.xy(10, 5).pad(
        ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 24),
          child: bistreRow([
            BistreUiIcon.search.glyph(
              14,
              filterFocused ? theme.accentBrass : theme.inkSecondary,
            ),
            const SizedBox(width: 8),
            QuillInput(
              controller: filterController,
              focusNode: filterFocus,
              placeholder: l10n.t(L10nKey.sidebarFilterPlaceholder),
              semanticsLabel: l10n.t(L10nKey.sidebarFilterPlaceholder),
              maxLines: 1,
              submitOnEnter: false,
              frameless: true,
              showFocusBorder: false,
              onSubmitted: () {},
              onChanged: ctrl.setSidebarFilter,
            ).exp,
            if (hasFilter) ...[
              ListenableBuilder(
                listenable: ctrl.sidebarList,
                builder: (_, _) => BistreSpacing.only(e: 4).pad(
                  _ltrCount(
                    theme,
                    ctrl.sidebarTab == SidebarTab.pinned
                        ? ctrl.pinnedThreads.length +
                              ctrl.filteredPinnedNodes.length
                        : ctrl.filteredThreads.length,
                  ),
                ),
              ),
              AdaptiveTapTarget(
                compact: true,
                child: bistreCloseButton(
                  l10n.t(L10nKey.settingsClearSearch),
                  onClearFilter,
                  size: 12,
                  dimension: 24,
                ),
              ),
            ],
            if (ctrl.sidebarTab == SidebarTab.chat) ...[
              BistreSpacing.xy(3, 0).pad(
                ColoredBox(
                  color: theme.borderHairline,
                  child: const SizedBox(width: 1, height: 14),
                ),
              ),
              anchoredPopoverTrigger(
                targetKey: scopeMenuKey,
                controller: scopeMenu,
                link: scopeMenuLink,
                overlayBuilder: (_) => BistreAnchoredPopover(
                  anchorContext: scopeMenuKey.currentContext ?? context,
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
                          icon: ctrl.sidebarThreadScope == scope
                              ? BistreUiIcon.check
                              : BistreUiIcon.chat,
                          label: sidebarScopeLabel(l10n, scope),
                          onSelected: () => ctrl.setSidebarThreadScope(scope),
                        ),
                    ],
                    (e) {
                      scopeMenu.hideNow();
                      e.onSelected!();
                    },
                    autofocusFirst: true,
                  ),
                ),
                builder: (_, isOpen) => AdaptiveTapTarget(
                  compact: true,
                  child: BistreIconButton(
                    key: const ValueKey<String>('sidebar_scope_filter_btn'),
                    icon: BistreUiIcon.sliders,
                    size: 13,
                    dimension: 24,
                    active:
                        isOpen ||
                        ctrl.sidebarThreadScope != SidebarThreadScope.active,
                    color:
                        isOpen ||
                            ctrl.sidebarThreadScope != SidebarThreadScope.active
                        ? theme.accentBrass
                        : theme.inkSecondary,
                    semanticsLabel: l10n.t(L10nKey.sidebarScopeLabel),
                    onPressed: scopeMenu.toggle,
                  ),
                ),
              ),
              AdaptiveTapTarget(
                compact: true,
                child: BistreIconButton(
                  key: const ValueKey<String>('sidebar_bulk_toggle_btn'),
                  icon: BistreUiIcon.check,
                  size: 13,
                  dimension: 24,
                  active: selectionMode,
                  color: selectionMode
                      ? (theme.reducedEffects
                            ? theme.inkPrimary
                            : theme.accentWax)
                      : theme.inkSecondary,
                  semanticsLabel: l10n.t(
                    selectionMode
                        ? L10nKey.sidebarBulkExit
                        : L10nKey.sidebarBulkToggle,
                  ),
                  onPressed: onToggleSelectionMode,
                ),
              ),
            ],
          ], max: true),
        ),
      ),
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
