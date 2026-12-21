import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../controller/folio_controller.dart';
import 'chat_header_actions.dart' show ChatExportFormat;

/// Instant keyboard-driven Command Menu across Actions, Chats, and Assistants.
class CommandPalette extends StatefulWidget {
  const CommandPalette({
    super.key,
    required this.controller,
    required this.onTriggerSearch,
  });

  final FolioController controller;
  final VoidCallback onTriggerSearch;

  @override
  State<CommandPalette> createState() => _CommandPaletteState();
}

class _CommandPaletteState extends State<CommandPalette> {
  final _queryController = TextEditingController();
  final _queryFocus = FocusNode();
  final _scrollCtrl = ScrollController();
  final _itemKeys = <int, GlobalKey>{};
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
    for (final c in <ChangeNotifier>[
      _queryController,
      _queryFocus,
      _scrollCtrl,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  void _selectAndReveal(int index) {
    setState(() => _selectedIndex = index);
    BistreListboxScroll.revealKeyedItem(
      context,
      _itemKeys[index],
      alignment: 0.5,
      alignmentPolicy: ScrollPositionAlignmentPolicy.explicit,
      reduceMotionOverride: widget.controller.reduceMotionOverride,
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
      String? sc,
    ]) => _PaletteEntry(
      actionsSection,
      icon,
      l10n.t(key),
      onRun,
      sc == null ? '' : ctrl.shortcutFor(sc),
      sc != null,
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
      for (final t in ctrl.threads)
        _PaletteEntry(
          chatsSection,
          t.isPinned ? BistreUiIcon.pinFilled : BistreUiIcon.chat,
          t.title,
          () => unawaited(ctrl.selectThread(t.id)),
        ),
      for (final a in ctrl.assistants)
        _PaletteEntry(
          assistantsSection,
          BistreUiIcon.assistant,
          a.name,
          () => unawaited(ctrl.selectAssistant(a.id)),
          a.roleSubtitle,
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
        : _selectedIndex.clamp(0, entries.length - 1);

    final placeholder = l10n.t(L10nKey.palettePlaceholder);
    return FolioModalBackdrop(
      onDismiss: ctrl.closeCommandPalette,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      alignment: AlignmentDirectional.topCenter,
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(
          BistreSpacing.s16,
          68,
          BistreSpacing.s16,
          BistreSpacing.s16,
        ),
        child: Focus(
          onKeyEvent: (_, event) {
            // Arrows and Enter belong to the IME while it composes.
            if (event is! KeyDownEvent ||
                isImeComposing(_queryController.value)) {
              return KeyEventResult.ignored;
            }
            final next = BistreListboxStep.nextIndex(
              event,
              currentIndex: clampedIndex,
              itemCount: entries.length,
              composingValue: _queryController.value,
            );
            if (next != null) {
              _selectAndReveal(next);
              return KeyEventResult.handled;
            }
            if (event.logicalKey == LogicalKeyboardKey.enter &&
                entries.isNotEmpty) {
              _runEntry(entries[clampedIndex]);
              return KeyEventResult.handled;
            }
            return KeyEventResult.ignored;
          },
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 580, maxHeight: 460),
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BistreRadius.surface,
                boxShadow: theme.floatingShadow,
              ),
              child: ClipRRect(
                borderRadius: BistreRadius.surface,
                child: FolioSurface(
                  tone: FolioTone.elevated,
                  padding: EdgeInsetsDirectional.zero,
                  borderRadius: 14,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Padding(
                        padding: const EdgeInsetsDirectional.fromSTEB(
                          16,
                          13,
                          12,
                          13,
                        ),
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
                                  if (entries.isNotEmpty)
                                    _runEntry(entries[clampedIndex]);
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
                        announcement: entries.isEmpty
                            ? ''
                            : entries[clampedIndex].label,
                      ),
                      Flexible(
                        child: entries.isEmpty
                            ? BistreLiveStatus.text(
                                l10n.t(L10nKey.paletteEmpty),
                                role: InkTextRole.bodyCompact,
                                color: theme.inkMuted,
                                textAlign: TextAlign.center,
                                padding: const EdgeInsetsDirectional.all(
                                  BistreSpacing.s24,
                                ),
                                debounce: BistreLiveStatus.defaultDebounce,
                              )
                            : ScrollEdgeFade.singleChild(
                                fadeColor: theme.bgElevated,
                                controller: _scrollCtrl,
                                padding: const EdgeInsetsDirectional.fromSTEB(
                                  8,
                                  6,
                                  8,
                                  10,
                                ),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    for (
                                      var index = 0;
                                      index < entries.length;
                                      index++
                                    )
                                      _buildPaletteRow(
                                        theme,
                                        entries,
                                        index,
                                        clampedIndex,
                                      ),
                                  ],
                                ),
                              ),
                      ),
                      if (!isTouchPlatform) ...[
                        const FolioDivider(),
                        ColoredBox(
                          color: theme.bgSurface,
                          child: Padding(
                            padding: const EdgeInsetsDirectional.symmetric(
                              horizontal: 14,
                              vertical: 7,
                            ),
                            child: Row(
                              children: [
                                _paletteKeycaps(theme, '↑+↓'),
                                const SizedBox(width: 10),
                                _paletteKeycaps(theme, 'Enter'),
                                const Spacer(),
                                _paletteKeycaps(theme, 'Esc'),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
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
            padding: EdgeInsetsDirectional.fromSTEB(
              10,
              index == 0 ? 4 : 10,
              10,
              4,
            ),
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
            decoration: BoxDecoration(
              color: isSelected ? theme.bgSurface : null,
              borderRadius: BistreRadius.control,
              border: isSelected
                  ? Border.all(color: theme.borderControl)
                  : null,
            ),
            child: Padding(
              padding: const EdgeInsetsDirectional.symmetric(
                horizontal: 10,
                vertical: 7,
              ),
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
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (entry.shortcut.isNotEmpty &&
                      !(entry.isKeyCombo && isTouchPlatform)) ...[
                    const SizedBox(width: 8),
                    entry.isKeyCombo
                        ? _paletteKeycaps(theme, entry.shortcut)
                        : InkText(
                            entry.shortcut,
                            role: InkTextRole.captionMeta,
                          ),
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

Widget _paletteKeycaps(BistreThemeData theme, String combo) => Directionality(
  textDirection: TextDirection.ltr,
  child: Row(
    mainAxisSize: MainAxisSize.min,
    spacing: 3,
    children: [
      for (final k in combo.split('+'))
        DecoratedBox(
          decoration: BoxDecoration(
            color: theme.bgSurface,
            borderRadius: BistreRadius.chip,
            border: Border.all(color: theme.borderHairline),
          ),
          child: Padding(
            padding: const EdgeInsetsDirectional.symmetric(
              horizontal: 6,
              vertical: 2,
            ),
            child: Text(
              k,
              style: BistreTypography.codeBlock(
                theme.inkMuted,
                config: theme.typography,
              ).copyWith(fontSize: 11, height: 14 / 11),
            ),
          ),
        ),
    ],
  ),
);

class _PaletteEntry {
  const _PaletteEntry(
    this.section,
    this.icon,
    this.label,
    this.onRun, [
    this.shortcut = '',
    this.isKeyCombo = false,
  ]);
  final String section, label, shortcut;
  final BistreUiIcon icon;
  final bool isKeyCombo;
  final VoidCallback onRun;
}
