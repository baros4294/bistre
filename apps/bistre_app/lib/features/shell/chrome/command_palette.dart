import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../controller/folio_controller.dart';
import 'chat_header_actions.dart' show ChatExportFormat;
import 'global_search_hit_card.dart';

/// Instant keyboard-driven Command Menu across Actions, Projects, Chats, and Assistants.
class CommandPalette extends StatefulWidget {
  const CommandPalette({
    super.key,
    required this.controller,
    required this.onTriggerFindInChat,
    required this.onTriggerSearch,
  });

  final FolioController controller;
  final VoidCallback onTriggerFindInChat;
  final VoidCallback onTriggerSearch;

  @override
  State<CommandPalette> createState() => _CommandPaletteState();
}

class _CommandPaletteState extends State<CommandPalette>
    with PaletteModalStateMixin<CommandPalette> {
  String _query = '';

  @override
  bool get paletteReduceMotion => widget.controller.reduceMotionOverride;

  List<_PaletteEntry> _buildEntries(
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final actionsSection = l10n.t(L10nKey.paletteSectionActions);
    final projectsSection = l10n.t(L10nKey.paletteSectionProjects);
    final chatsSection = l10n.t(L10nKey.paletteSectionFolios);
    final assistantsSection = l10n.t(L10nKey.paletteSectionAssistants);
    _PaletteEntry act(
      BistreUiIcon icon,
      L10nKey key,
      VoidCallback onRun, [
      String? sid,
    ]) => (
      section: actionsSection,
      icon: icon,
      label: l10n.t(key),
      shortcut: sid == null ? '' : ctrl.shortcutFor(sid),
      isKeyCombo: sid != null,
      onRun: onRun,
    );

    final all = <_PaletteEntry>[
      act(
        BistreUiIcon.key,
        L10nKey.settingsTabProviders,
        ctrl.openSettings,
        'settings',
      ),
      act(
        BistreUiIcon.newChat,
        L10nKey.shortcutNewFolio,
        () => unawaited(ctrl.createNewFolio()),
        'new_chat',
      ),
      act(
        BistreUiIcon.sliders,
        L10nKey.chatInspectorTitle,
        ctrl.toggleInspector,
      ),
      act(
        BistreUiIcon.sidebar,
        L10nKey.shortcutSidebar,
        ctrl.toggleSidebar,
        'sidebar',
      ),
      act(
        ctrl.isDark ? BistreUiIcon.sun : BistreUiIcon.moon,
        L10nKey.shortcutTheme,
        ctrl.toggleTheme,
        'theme',
      ),
      act(
        ctrl.layoutMode == FolioLayoutMode.openFolio
            ? BistreUiIcon.bubbles
            : BistreUiIcon.document,
        L10nKey.shortcutLayout,
        ctrl.toggleLayoutMode,
        'layout',
      ),
      act(
        BistreUiIcon.search,
        L10nKey.shortcutFindInChat,
        widget.onTriggerFindInChat,
        'find_in_chat',
      ),
      act(
        BistreUiIcon.search,
        L10nKey.shortcutSearch,
        widget.onTriggerSearch,
        'search',
      ),
      act(
        BistreUiIcon.think,
        L10nKey.settingsTabDefaultModels,
        () => ctrl.openSettingsAt(
          SettingsTab.providers,
          sectionKey: 'default_models',
        ),
      ),
      act(BistreUiIcon.server, L10nKey.studioTitle, ctrl.toggleStudioPane),
      act(BistreUiIcon.sidebar, L10nKey.paletteSplitView, ctrl.toggleSplitView),
      act(
        BistreUiIcon.download,
        L10nKey.settingsTabUpdates,
        () => ctrl.openSettings(SettingsTab.updates),
      ),
      act(
        BistreUiIcon.keyboard,
        L10nKey.shortcutShortcuts,
        () => ctrl.openSettingsAt(
          SettingsTab.appearance,
          sectionKey: 'shortcuts',
        ),
        'shortcuts',
      ),
      if (ctrl.activeThread != null)
        for (final f in ChatExportFormat.values)
          act(f.icon, f.paletteKey, () => f.run(l10n, ctrl, palette: true)),
      for (final project in ctrl.projects)
        (
          section: projectsSection,
          icon: BistreUiIcon.folder,
          label: project.name,
          shortcut: project.folderPath,
          isKeyCombo: false,
          onRun: () => ctrl.openProjectWorkspace(project.id),
        ),
      for (final thread in ctrl.threads)
        (
          section: chatsSection,
          icon: thread.isPinned ? BistreUiIcon.pinFilled : BistreUiIcon.chat,
          label: thread.title,
          shortcut: '',
          isKeyCombo: false,
          onRun: () => unawaited(ctrl.selectThread(thread.id)),
        ),
      for (final assistant in ctrl.assistants)
        (
          section: assistantsSection,
          icon: BistreUiIcon.assistant,
          label: assistant.name,
          shortcut: assistant.roleSubtitle,
          isKeyCombo: false,
          onRun: () => unawaited(ctrl.selectAssistant(assistant.id)),
        ),
    ];

    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return all;
    bool hit(String s) => s.toLowerCase().contains(q);
    return all
        .where((e) => hit(e.label) || hit(e.section) || hit(e.shortcut))
        .toList(growable: false);
  }

  void _runEntry(_PaletteEntry entry) {
    widget.controller.closeCommandPalette();
    entry.onRun();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final entries = _buildEntries(l10n, ctrl);
    final clampedIndex = entries.isEmpty
        ? 0
        : selectedIndex.clamp(0, entries.length - 1);

    final placeholder = l10n.t(L10nKey.palettePlaceholder);
    return PaletteModalFrame(
      onDismiss: ctrl.closeCommandPalette,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      topPadding: 68,
      maxWidth: 580,
      maxHeight: 460,
      queryController: queryController,
      queryFocus: queryFocus,
      placeholder: placeholder,
      semanticsLabel: placeholder,
      onSubmitted: () {
        if (entries.isNotEmpty) _runEntry(entries[clampedIndex]);
      },
      onChanged: (q) => setState(() {
        _query = q;
        selectedIndex = 0;
      }),
      onKeyEvent: (_, event) => handlePaletteKeyEvent(
        event: event,
        editingValue: queryController.value,
        itemCount: entries.length,
        selectedIndex: clampedIndex,
        onSelect: selectAndReveal,
        onActivate: () => _runEntry(entries[clampedIndex]),
      ),
      children: [
        BistreListboxLiveAnnouncement(
          announcement: entries.isEmpty ? '' : entries[clampedIndex].label,
        ),
        (entries.isEmpty
                ? BistreLiveStatus.text(
                    l10n.t(L10nKey.paletteEmpty),
                    role: InkTextRole.bodyCompact,
                    color: theme.inkMuted,
                    textAlign: TextAlign.center,
                    padding: const EdgeInsetsDirectional.all(BistreSpacing.s24),
                    debounce: BistreLiveStatus.defaultDebounce,
                  )
                : ScrollEdgeFade.singleChild(
                    fadeColor: theme.bgElevated,
                    controller: scrollCtrl,
                    padding: BistreSpacing.steb(8, 6, 8, 10),
                    child: bistreColumn([
                      for (var index = 0; index < entries.length; index++)
                        _buildPaletteRow(theme, entries, index, clampedIndex),
                    ]),
                  ))
            .flexible,
      ],
    );
  }

  Widget _buildPaletteRow(
    BistreThemeData theme,
    List<_PaletteEntry> entries,
    int index,
    int clampedIndex,
  ) {
    final entry = entries[index];
    final isSelected = index == clampedIndex;
    return Column(
      key: itemKeys.putIfAbsent(index, GlobalKey.new),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (index == 0 || entries[index - 1].section != entry.section)
          BistreSpacing.steb(
            10,
            index == 0 ? 4 : 10,
            10,
            4,
          ).pad(InkText.caption(entry.section, isHeader: true)),
        buildPaletteTile(
          theme: theme,
          semanticsLabel: joinSemanticsLabel(entry.label, entry.shortcut),
          isSelected: isSelected,
          onHoverEnter: () {
            if (selectedIndex != index) setState(() => selectedIndex = index);
          },
          onTap: () => _runEntry(entry),
          padding: BistreSpacing.xy(10, 7),
          child: Row(
            children: [
              entry.icon.glyph(
                14,
                isSelected ? theme.accentBrass : theme.inkSecondary,
              ),
              const SizedBox(width: 10),
              InkText(
                entry.label,
                role: isSelected
                    ? InkTextRole.labelStrong
                    : InkTextRole.bodyCompact,
                color: theme.inkPrimary,
                singleLine: true,
              ).exp,
              if (entry.shortcut.isNotEmpty) ...[
                const SizedBox(width: 8),
                if (entry.isKeyCombo && isTouchPlatform)
                  const SizedBox.shrink()
                else if (entry.isKeyCombo)
                  buildPaletteKeycaps(theme, entry.shortcut)
                else
                  InkText.caption(entry.shortcut),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

typedef _PaletteEntry = ({
  String section,
  BistreUiIcon icon,
  String label,
  String shortcut,
  bool isKeyCombo,
  VoidCallback onRun,
});
