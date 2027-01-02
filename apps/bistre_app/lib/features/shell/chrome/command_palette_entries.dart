import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../bridge/action_stream.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../assistants/assistant_editor_helpers.dart'
    show resolveAssistantDisplayName;
import '../../assistants/assistant_icon_catalog.dart';
import '../controller/folio_controller.dart';
import '../screen/folio_shell_parts.dart' show resolveThreadDisplayTitle;

/// Projected command palette item across built-in/DAG actions, branches,
/// chats, assistants, and models.
typedef CommandPaletteEntry = ({
  String section,
  ActionSourceKind source,
  BistreUiIcon icon,
  String label,
  String shortcut,
  bool isKeyCombo,
  VoidCallback onRun,
});

/// Builds and fuzzy-ranks all [CommandPaletteEntry] rows via the Rust action
/// stream projection without capping unlimited collections.
List<CommandPaletteEntry> buildCommandPaletteEntries({
  required BistreLocalizationController l10n,
  required FolioController ctrl,
  required String query,
  required VoidCallback onTriggerFindInChat,
  required VoidCallback onTriggerSearch,
  required VoidCallback onToggleSidebar,
  VoidCallback? onTriggerExport,
}) {
  final actionsSec = l10n.t(L10nKey.paletteSectionActions);
  final chatsSec = l10n.t(L10nKey.paletteSectionFolios);
  final assistantsSec = l10n.t(L10nKey.paletteSectionAssistants);
  final modelsSec = l10n.t(L10nKey.paletteSectionModels);
  final dag = ctrl.threadStore.dagProjection;
  final sc = ctrl.settingsController;
  final bc = ctrl.branchCompareController;
  final hasThread = ctrl.activeThread != null;
  final hasMessages = ctrl.visibleBranchNodes.isNotEmpty;
  final actionSpecs = <(BistreUiIcon, L10nKey, VoidCallback, String?)>[
    (
      BistreUiIcon.newChat,
      L10nKey.shortcutNewFolio,
      () => unawaited(ctrl.threadController.createNewFolio()),
      'new_chat',
    ),
    if (dag.hasMultipleBranches) ...[
      (
        BistreUiIcon.branchTree,
        L10nKey.shellHeaderBranchSwitcher,
        () {
          final parentKey = dag.latestActiveForkParentKey;
          if (parentKey != null) bc.selectSiblingBranch(parentKey, 1);
        },
        null,
      ),
      (
        BistreUiIcon.branchTree,
        L10nKey.chatBranchCompare,
        bc.toggleLatestForkCompare,
        null,
      ),
    ],
    if (hasThread && hasMessages)
      (BistreUiIcon.rewind, L10nKey.rewindTitle, sc.openRewindMenu, null),
    if (hasThread)
      (
        BistreUiIcon.pin,
        L10nKey.chatPinnedRepliesTitle,
        sc.togglePinnedPanel,
        null,
      ),
    (
      BistreUiIcon.think,
      L10nKey.shortcutTogglePlanMode,
      () {
        final next = ctrl.activeThreadMode == 'plan' ? 'act' : 'plan';
        unawaited(ctrl.threadController.setActiveThreadMode(next));
      },
      'toggle_plan_mode',
    ),
    (
      BistreUiIcon.search,
      L10nKey.shortcutFindInChat,
      onTriggerFindInChat,
      'find_in_chat',
    ),
    (BistreUiIcon.chat, L10nKey.shortcutSearch, onTriggerSearch, 'search'),
    (BistreUiIcon.studio, L10nKey.studioTitle, sc.toggleWorkbench, null),
    (BistreUiIcon.sidebar, L10nKey.shortcutSidebar, onToggleSidebar, 'sidebar'),
    if (hasThread && hasMessages && onTriggerExport != null)
      (
        BistreUiIcon.exportIcon,
        L10nKey.paletteExportChat,
        onTriggerExport,
        null,
      ),
    (BistreUiIcon.key, L10nKey.shortcutSettings, sc.openSettings, 'settings'),
    (
      BistreUiIcon.think,
      L10nKey.settingsTabDefaultModels,
      () => sc.openSettings(SettingsTab.defaultModels),
      null,
    ),
    (
      BistreUiIcon.keyboard,
      L10nKey.shortcutShortcuts,
      sc.openShortcutsOverlay,
      'shortcuts',
    ),
    (
      BistreUiIcon.download,
      L10nKey.settingsSubtabUpdatesUpdates,
      () => sc.openSettingsAt(SettingsTab.data, sectionKey: 'updates'),
      null,
    ),
  ];
  final all = <CommandPaletteEntry>[
    for (final (icon, key, onRun, sid) in actionSpecs)
      (
        section: actionsSec,
        source: ActionSourceKind.builtinCommand,
        icon: icon,
        label: l10n.t(key),
        shortcut: sid == null ? '' : sc.shortcutFor(sid),
        isKeyCombo: sid != null,
        onRun: onRun,
      ),
    for (final branch in dag.branches)
      (
        section: l10n.t(L10nKey.chatBranchesTitle),
        source: ActionSourceKind.builtinCommand,
        icon: BistreUiIcon.branchTree,
        label: branch.label.isNotEmpty
            ? l10n.t(L10nKey.chatBranchCompareSiblingNamed, {
                'index': branch.branchNumber,
                'label': bidiIsolateAuto(branch.label),
              })
            : l10n.t(L10nKey.chatBranchCompareSibling, {
                'index': branch.branchNumber,
              }),
        shortcut: l10n.t(L10nKey.chatBranchCompareTurns, {
          'count': branch.turnCount,
        }),
        isKeyCombo: false,
        onRun: () => ctrl.threadBranchController.focusBranchNode(branch.nodeId),
      ),
    for (final thread in ctrl.threads)
      (
        section: chatsSec,
        source: ActionSourceKind.thread,
        icon: thread.isPinned ? BistreUiIcon.pinFilled : BistreUiIcon.chat,
        label: resolveThreadDisplayTitle(thread, l10n),
        shortcut: '',
        isKeyCombo: false,
        onRun: () => unawaited(ctrl.threadController.selectThread(thread.id)),
      ),
    for (final assistant in ctrl.assistants)
      (
        section: assistantsSec,
        source: ActionSourceKind.assistant,
        icon: resolveAssistantIcon(assistant.iconSlug),
        label: resolveAssistantDisplayName(assistant, l10n),
        shortcut: assistant.roleSubtitle,
        isKeyCombo: false,
        onRun: () => unawaited(
          ctrl.assistantCatalogController.selectAssistant(assistant.id),
        ),
      ),
    for (final p in ctrl.providers)
      if (p.isReady)
        ..._modelEntries(ctrl, modelsSec, p.id, p.name, p.defaultModel),
  ];
  final byId = <String, CommandPaletteEntry>{};
  final inputs = <ActionItemInput>[
    for (var i = 0; i < all.length; i++)
      () {
        final e = all[i];
        byId['p:$i'] = e;
        return ActionItemInput(
          id: 'p:$i',
          trigger: ActionTriggerKind.palette,
          source: e.source,
          label: e.label,
          section: e.section,
          shortcut: e.shortcut,
          isKeyCombo: e.isKeyCombo,
        );
      }(),
  ];
  final proj = queryActionStream(
    trigger: ActionTriggerKind.palette,
    query: query,
    limit: math.max(1, all.length),
    items: inputs,
  );
  return <CommandPaletteEntry>[for (final item in proj.items) ?byId[item.id]];
}

@visibleForTesting
List<CommandPaletteEntry> buildCommandPaletteModelEntries(
  FolioController ctrl,
  String section,
  String providerId,
  String providerName,
  String defaultModel,
) => _modelEntries(
  ctrl,
  section,
  providerId,
  providerName,
  defaultModel,
).toList();

Iterable<CommandPaletteEntry> _modelEntries(
  FolioController ctrl,
  String section,
  String providerId,
  String providerName,
  String defaultModel,
) {
  final loaded = ctrl.modelsForProvider(providerId);
  final entries = loaded.isNotEmpty
      ? loaded.map((m) {
          final name = m.displayName.trim();
          return (
            id: m.id,
            label: bidiIsolateLtr(name.isNotEmpty ? name : m.id),
          );
        })
      : (defaultModel.trim().isEmpty
            ? const <({String id, String label})>[]
            : <({String id, String label})>[
                (
                  id: defaultModel.trim(),
                  label: bidiIsolateLtr(defaultModel.trim()),
                ),
              ]);
  return [
    for (final entry in entries)
      (
        section: section,
        source: ActionSourceKind.builtinCommand,
        icon: BistreUiIcon.sliders,
        label: entry.label,
        shortcut: providerName,
        isKeyCombo: false,
        onRun: () => unawaited(
          ctrl.providerCatalogController.selectActiveProviderModel(
            providerId,
            entry.id,
            forOpenChat: true,
          ),
        ),
      ),
  ];
}
