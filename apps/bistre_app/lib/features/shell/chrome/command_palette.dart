import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/action_stream.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../controller/folio_controller.dart';
import 'global_search_hit_card.dart';

/// Instant keyboard-driven Command Menu across Actions, Chats, and Assistants.
class CommandPalette extends StatefulWidget {
  const CommandPalette({
    super.key,
    required this.controller,
    required this.onTriggerFindInChat,
    required this.onTriggerSearch,
    required this.onToggleSidebar,
    this.onTriggerExport,
  });

  final FolioController controller;
  final VoidCallback onTriggerFindInChat;
  final VoidCallback onTriggerSearch;
  final VoidCallback onToggleSidebar;
  final VoidCallback? onTriggerExport;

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
        BistreUiIcon.newChat,
        L10nKey.shortcutNewFolio,
        () => unawaited(ctrl.createNewFolio()),
        'new_chat',
      ),
      act(
        BistreUiIcon.search,
        L10nKey.shortcutFindInChat,
        widget.onTriggerFindInChat,
        'find_in_chat',
      ),
      act(
        BistreUiIcon.chat,
        L10nKey.shortcutSearch,
        widget.onTriggerSearch,
        'search',
      ),
      act(BistreUiIcon.server, L10nKey.studioTitle, ctrl.toggleWorkbench),
      act(
        BistreUiIcon.sidebar,
        L10nKey.shortcutSidebar,
        widget.onToggleSidebar,
        'sidebar',
      ),
      if (ctrl.activeThread != null &&
          ctrl.visibleBranchNodes.isNotEmpty &&
          widget.onTriggerExport != null)
        act(
          BistreUiIcon.exportIcon,
          L10nKey.paletteExportChat,
          widget.onTriggerExport!,
        ),
      act(
        BistreUiIcon.key,
        L10nKey.shortcutSettings,
        ctrl.openSettings,
        'settings',
      ),
      act(
        BistreUiIcon.think,
        L10nKey.settingsTabDefaultModels,
        () => ctrl.openSettings(SettingsTab.defaultModels),
      ),
      act(
        BistreUiIcon.keyboard,
        L10nKey.shortcutShortcuts,
        () => ctrl.openSettingsAt(SettingsTab.general, sectionKey: 'shortcuts'),
        'shortcuts',
      ),
      act(
        BistreUiIcon.download,
        L10nKey.settingsSubtabUpdatesUpdates,
        () => ctrl.openSettingsAt(SettingsTab.data, sectionKey: 'updates'),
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
          onRun: () => unawaited(
            ctrl.assistantCatalogController.selectAssistant(assistant.id),
          ),
        ),
    ];

    final byId = <String, _PaletteEntry>{};
    final inputs = <ActionItemInput>[];
    for (var i = 0; i < all.length; i++) {
      final e = all[i];
      final id = 'p:$i';
      byId[id] = e;
      inputs.add(
        ActionItemInput(
          id: id,
          trigger: 'palette',
          source: e.section == actionsSection
              ? 'builtin_command'
              : e.section == chatsSection
              ? 'thread'
              : 'assistant',
          label: e.label,
          section: e.section,
          shortcut: e.shortcut,
          isKeyCombo: e.isKeyCombo,
        ),
      );
    }
    final proj = queryActionStream(
      trigger: 'palette',
      query: _query,
      limit: all.length.clamp(1, 256),
      items: inputs,
    );
    return <_PaletteEntry>[
      for (final item in proj.items)
        if (byId[item.id] case final entry?) entry,
    ];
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
      maxHeight: 454,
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
          BistreSpacing.steb(10, index == 0 ? 4 : 12, 10, 4).pad(
            InkText.caption(
              entry.section,
              color: theme.inkMuted,
              fontWeight: FontWeight.w600,
              isHeader: true,
            ),
          ),
        buildPaletteTile(
          theme: theme,
          semanticsLabel: joinSemanticsLabel(entry.label, entry.shortcut),
          isSelected: isSelected,
          onHoverEnter: () {
            if (selectedIndex != index) setState(() => selectedIndex = index);
          },
          onTap: () => _runEntry(entry),
          padding: BistreSpacing.xy(10, 8),
          child: bistreRow([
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
                InkText.caption(
                  entry.shortcut,
                  singleLine: true,
                  textAlign: TextAlign.end,
                ).align(AlignmentDirectional.centerEnd).flexible,
            ],
          ], max: true),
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
