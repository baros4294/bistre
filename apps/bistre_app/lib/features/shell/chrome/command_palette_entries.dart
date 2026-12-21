import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/primitives/bistre_icons.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../controller/folio_controller.dart';

/// Immutable row entry rendered by `CommandPalette`.
class PaletteEntry {
  const PaletteEntry({
    required this.section,
    required this.icon,
    required this.label,
    required this.onRun,
    this.shortcut = '',
    this.isKeyCombo = false,
  });

  final String section;
  final BistreUiIcon icon;
  final String label;
  final String shortcut;
  final bool isKeyCombo;
  final VoidCallback onRun;
}

PaletteEntry _paletteAction(
  BistreLocalizationController l10n,
  FolioController controller,
  String section,
  BistreUiIcon icon,
  L10nKey labelKey,
  VoidCallback onRun, {
  String? shortcutId,
}) => PaletteEntry(
  section: section,
  icon: icon,
  label: l10n.t(labelKey),
  shortcut: shortcutId == null ? '' : controller.shortcutFor(shortcutId),
  isKeyCombo: shortcutId != null,
  onRun: onRun,
);

List<PaletteEntry> _buildWorkspaceActions({
  required BistreLocalizationController l10n,
  required FolioController controller,
  required String section,
  required VoidCallback onTriggerSearch,
}) => <PaletteEntry>[
  _paletteAction(
    l10n,
    controller,
    section,
    BistreUiIcon.key,
    L10nKey.settingsTabProviders,
    controller.openSettings,
    shortcutId: 'settings',
  ),
  _paletteAction(
    l10n,
    controller,
    section,
    BistreUiIcon.newChat,
    L10nKey.shortcutNewFolio,
    () => unawaited(controller.createNewFolio()),
    shortcutId: 'new_chat',
  ),
  _paletteAction(
    l10n,
    controller,
    section,
    BistreUiIcon.sliders,
    L10nKey.chatInspectorTitle,
    controller.toggleInspector,
  ),
  _paletteAction(
    l10n,
    controller,
    section,
    BistreUiIcon.sidebar,
    L10nKey.shortcutSidebar,
    controller.toggleSidebar,
    shortcutId: 'sidebar',
  ),
  _paletteAction(
    l10n,
    controller,
    section,
    controller.isDark ? BistreUiIcon.sun : BistreUiIcon.moon,
    L10nKey.shortcutTheme,
    controller.toggleTheme,
    shortcutId: 'theme',
  ),
  _paletteAction(
    l10n,
    controller,
    section,
    controller.layoutMode == FolioLayoutMode.openFolio
        ? BistreUiIcon.bubbles
        : BistreUiIcon.document,
    L10nKey.shortcutLayout,
    controller.toggleLayoutMode,
    shortcutId: 'layout',
  ),
  _paletteAction(
    l10n,
    controller,
    section,
    BistreUiIcon.search,
    L10nKey.shortcutSearch,
    onTriggerSearch,
    shortcutId: 'search',
  ),
];

List<PaletteEntry> _buildPanelAndSettingsActions({
  required BistreLocalizationController l10n,
  required FolioController controller,
  required String section,
}) => <PaletteEntry>[
  _paletteAction(
    l10n,
    controller,
    section,
    BistreUiIcon.think,
    L10nKey.settingsTabDefaultModels,
    () => controller.openSettingsAt(
      SettingsTab.providers,
      sectionKey: 'default_models',
    ),
  ),
  _paletteAction(
    l10n,
    controller,
    section,
    BistreUiIcon.server,
    L10nKey.studioTitle,
    controller.toggleStudioPane,
  ),
  _paletteAction(
    l10n,
    controller,
    section,
    BistreUiIcon.sidebar,
    L10nKey.paletteSplitView,
    controller.toggleSplitView,
  ),
  _paletteAction(
    l10n,
    controller,
    section,
    BistreUiIcon.download,
    L10nKey.settingsTabUpdates,
    () => controller.openSettings(SettingsTab.updates),
  ),
  _paletteAction(
    l10n,
    controller,
    section,
    BistreUiIcon.keyboard,
    L10nKey.shortcutShortcuts,
    () => controller.openSettingsAt(
      SettingsTab.appearance,
      sectionKey: 'shortcuts',
    ),
    shortcutId: 'shortcuts',
  ),
];

/// Builds and filters Command Palette entries across Actions, Chats, and Assistants.
List<PaletteEntry> buildCommandPaletteEntries({
  required BistreLocalizationController l10n,
  required FolioController controller,
  required VoidCallback onTriggerSearch,
  required String query,
}) {
  final actionsSection = l10n.t(L10nKey.paletteSectionActions);
  final chatsSection = l10n.t(L10nKey.paletteSectionFolios);
  final assistantsSection = l10n.t(L10nKey.paletteSectionAssistants);
  final all = <PaletteEntry>[
    ..._buildWorkspaceActions(
      l10n: l10n,
      controller: controller,
      section: actionsSection,
      onTriggerSearch: onTriggerSearch,
    ),
    ..._buildPanelAndSettingsActions(
      l10n: l10n,
      controller: controller,
      section: actionsSection,
    ),
    for (final thread in controller.threads)
      PaletteEntry(
        section: chatsSection,
        icon: thread.isPinned ? BistreUiIcon.pinFilled : BistreUiIcon.chat,
        label: thread.title,
        onRun: () => unawaited(controller.selectThread(thread.id)),
      ),
    for (final assistant in controller.assistants)
      PaletteEntry(
        section: assistantsSection,
        icon: BistreUiIcon.assistant,
        label: assistant.name,
        shortcut: assistant.roleSubtitle,
        onRun: () => unawaited(controller.selectAssistant(assistant.id)),
      ),
  ];

  final q = query.trim().toLowerCase();
  if (q.isEmpty) return all;
  return all
      .where(
        (e) =>
            e.label.toLowerCase().contains(q) ||
            e.section.toLowerCase().contains(q) ||
            e.shortcut.toLowerCase().contains(q),
      )
      .toList(growable: false);
}
