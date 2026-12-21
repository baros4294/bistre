import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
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
  });

  final FolioController controller;
  final VoidCallback onTriggerFindInChat;
  final VoidCallback onTriggerSearch;

  @override
  State<CommandPalette> createState() => _CommandPaletteState();
}

class _CommandPaletteState extends State<CommandPalette> {
  final TextEditingController _queryController = TextEditingController();
  final FocusNode _queryFocus = FocusNode();
  final ScrollController _scrollCtrl = ScrollController();
  final Map<int, GlobalKey> _itemKeys = {};
  String _query = '';
  int _selectedIndex = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _queryFocus.requestFocus();
    });
  }

  @override
  void dispose() {
    _queryController.dispose();
    _queryFocus.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  void _selectAndReveal(int index) {
    setState(() => _selectedIndex = index);
    revealPaletteItem(
      context,
      _itemKeys[index],
      widget.controller.reduceMotionOverride,
    );
  }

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
    return all
        .where(
          (e) =>
              e.label.toLowerCase().contains(q) ||
              e.section.toLowerCase().contains(q) ||
              e.shortcut.toLowerCase().contains(q),
        )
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
        : _selectedIndex.clamp(0, entries.length - 1);

    final placeholder = l10n.t(L10nKey.palettePlaceholder);
    return PaletteModalFrame(
      onDismiss: ctrl.closeCommandPalette,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      topPadding: 68,
      maxWidth: 580,
      maxHeight: 460,
      onKeyEvent: (_, event) => handlePaletteKeyEvent(
        event: event,
        editingValue: _queryController.value,
        itemCount: entries.length,
        selectedIndex: clampedIndex,
        onSelect: _selectAndReveal,
        onActivate: () => _runEntry(entries[clampedIndex]),
      ),
      children: [
        Padding(
          padding: BistreSpacing.steb(16, 13, 12, 13),
          child: Row(
            children: [
              const BistreIcon.accent(BistreUiIcon.search),
              const SizedBox(width: BistreSpacing.s12),
              Expanded(
                child: QuillInput(
                  controller: _queryController,
                  focusNode: _queryFocus,
                  placeholder: placeholder,
                  semanticsLabel: placeholder,
                  maxLines: 1,
                  submitOnEnter: false,
                  frameless: true,
                  onSubmitted: () {
                    if (entries.isNotEmpty) _runEntry(entries[clampedIndex]);
                  },
                  onChanged: (q) => setState(() {
                    _query = q;
                    _selectedIndex = 0;
                  }),
                ),
              ),
            ],
          ),
        ),
        const FolioDivider(),
        BistreListboxLiveAnnouncement(
          announcement: entries.isEmpty ? '' : entries[clampedIndex].label,
        ),
        Flexible(
          child: entries.isEmpty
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
                  controller: _scrollCtrl,
                  padding: const EdgeInsetsDirectional.fromSTEB(8, 6, 8, 10),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (var index = 0; index < entries.length; index++)
                        _buildPaletteRow(theme, entries, index, clampedIndex),
                    ],
                  ),
                ),
        ),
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
      key: _itemKeys.putIfAbsent(index, GlobalKey.new),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (index == 0 || entries[index - 1].section != entry.section)
          Padding(
            padding: BistreSpacing.steb(10, index == 0 ? 4 : 10, 10, 4),
            child: InkText(
              entry.section,
              role: InkTextRole.captionMeta,
              isHeader: true,
            ),
          ),
        BistreInteractive(
          semanticsLabel: entry.label,
          selected: isSelected,
          onHoverChanged: (inside) {
            if (inside && _selectedIndex != index) {
              setState(() => _selectedIndex = index);
            }
          },
          onTap: () => _runEntry(entry),
          builder: (_, _, _) => DecoratedBox(
            decoration: bistreBox(
              color: isSelected ? theme.bgSurface : null,
              borderColor: isSelected ? theme.borderControl : null,
              radius: BistreRadius.control,
            ),
            child: Padding(
              padding: BistreSpacing.xy(10, 7),
              child: Row(
                children: [
                  BistreIcon(
                    entry.icon,
                    size: 14,
                    color: isSelected ? theme.accentBrass : theme.inkSecondary,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: InkText(
                      entry.label,
                      role: isSelected
                          ? InkTextRole.labelStrong
                          : InkTextRole.bodyCompact,
                      color: theme.inkPrimary,
                      singleLine: true,
                    ),
                  ),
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
