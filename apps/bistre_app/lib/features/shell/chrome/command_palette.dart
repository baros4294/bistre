import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../controller/folio_controller.dart';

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
  final TextEditingController _queryController = TextEditingController();
  final FocusNode _queryFocus = FocusNode();
  final ScrollController _scrollCtrl = ScrollController();
  final Map<int, GlobalKey> _itemKeys = <int, GlobalKey>{};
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
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final ctx = _itemKeys[index]?.currentContext;
      if (ctx != null) {
        Scrollable.ensureVisible(
          ctx,
          duration:
              BistreMotion.shouldReduceMotion(
                context,
                reduceMotionOverride: widget.controller.reduceMotionOverride,
              )
              ? Duration.zero
              : BistreMotion.leaving,
          alignment: 0.5,
        );
      }
    });
  }

  List<_PaletteEntry> _buildEntries(
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final actionsSection = l10n.t(L10nKey.paletteSectionActions);
    final chatsSection = l10n.t(L10nKey.paletteSectionFolios);
    final assistantsSection = l10n.t(L10nKey.paletteSectionAssistants);
    _PaletteEntry action(
      BistreUiIcon icon,
      L10nKey labelKey,
      VoidCallback onRun, {
      String? shortcutId,
    }) => _PaletteEntry(
      section: actionsSection,
      icon: icon,
      label: l10n.t(labelKey),
      shortcut: shortcutId == null ? '' : ctrl.shortcutFor(shortcutId),
      isKeyCombo: shortcutId != null,
      onRun: onRun,
    );

    final all = <_PaletteEntry>[
      action(
        BistreUiIcon.key,
        L10nKey.settingsTabProviders,
        ctrl.openSettings,
        shortcutId: 'settings',
      ),
      action(
        BistreUiIcon.newChat,
        L10nKey.shortcutNewFolio,
        () => unawaited(ctrl.createNewFolio()),
        shortcutId: 'new_chat',
      ),
      action(
        BistreUiIcon.sliders,
        L10nKey.chatInspectorTitle,
        ctrl.toggleInspector,
      ),
      action(
        BistreUiIcon.sidebar,
        L10nKey.shortcutSidebar,
        ctrl.toggleSidebar,
        shortcutId: 'sidebar',
      ),
      action(
        ctrl.isDark ? BistreUiIcon.sun : BistreUiIcon.moon,
        L10nKey.shortcutTheme,
        ctrl.toggleTheme,
        shortcutId: 'theme',
      ),
      action(
        ctrl.layoutMode == FolioLayoutMode.openFolio
            ? BistreUiIcon.bubbles
            : BistreUiIcon.document,
        L10nKey.shortcutLayout,
        ctrl.toggleLayoutMode,
        shortcutId: 'layout',
      ),
      action(
        BistreUiIcon.search,
        L10nKey.shortcutSearch,
        widget.onTriggerSearch,
        shortcutId: 'search',
      ),
      action(
        BistreUiIcon.think,
        L10nKey.settingsTabDefaultModels,
        () => ctrl.openSettingsAt(
          SettingsTab.providers,
          sectionKey: 'default_models',
        ),
      ),
      action(BistreUiIcon.server, L10nKey.studioTitle, ctrl.toggleStudioPane),
      action(
        BistreUiIcon.sidebar,
        L10nKey.paletteSplitView,
        ctrl.toggleSplitView,
      ),
      action(
        BistreUiIcon.download,
        L10nKey.settingsTabUpdates,
        () => ctrl.openSettings(SettingsTab.updates),
      ),
      action(
        BistreUiIcon.keyboard,
        L10nKey.shortcutShortcuts,
        () => ctrl.openSettingsAt(
          SettingsTab.appearance,
          sectionKey: 'shortcuts',
        ),
        shortcutId: 'shortcuts',
      ),
      for (final thread in ctrl.threads)
        _PaletteEntry(
          section: chatsSection,
          icon: thread.isPinned ? BistreUiIcon.pinFilled : BistreUiIcon.chat,
          label: thread.title,
          onRun: () => unawaited(ctrl.selectThread(thread.id)),
        ),
      for (final assistant in ctrl.assistants)
        _PaletteEntry(
          section: assistantsSection,
          icon: BistreUiIcon.assistant,
          label: assistant.name,
          shortcut: assistant.roleSubtitle,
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
            if (event.logicalKey == LogicalKeyboardKey.arrowDown &&
                entries.isNotEmpty) {
              _selectAndReveal((clampedIndex + 1) % entries.length);
              return KeyEventResult.handled;
            }
            if (event.logicalKey == LogicalKeyboardKey.arrowUp &&
                entries.isNotEmpty) {
              _selectAndReveal(
                (clampedIndex - 1 + entries.length) % entries.length,
              );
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
                            BistreIcon(
                              BistreUiIcon.search,
                              size: 16,
                              color: theme.accentBrass,
                            ),
                            const SizedBox(width: BistreSpacing.s12),
                            Expanded(
                              child: QuillInput(
                                controller: _queryController,
                                focusNode: _queryFocus,
                                placeholder: l10n.t(L10nKey.palettePlaceholder),
                                maxLines: 1,
                                submitOnEnter: false,
                                frameless: true,
                                onSubmitted: () {
                                  if (entries.isNotEmpty) {
                                    _runEntry(entries[clampedIndex]);
                                  }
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
                            : ScrollEdgeFade(
                                fadeColor: theme.bgElevated,
                                child: SingleChildScrollView(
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
                      ),
                      if (!isTouchPlatform) ...[
                        const FolioDivider(),
                        ColoredBox(
                          color: theme.bgSurface,
                          child: const Padding(
                            padding: EdgeInsetsDirectional.symmetric(
                              horizontal: 14,
                              vertical: 7,
                            ),
                            child: Row(
                              children: [
                                _PaletteKeycaps(combo: _kArrowsKey),
                                SizedBox(width: 10),
                                _PaletteKeycaps(combo: _kEnterKey),
                                Spacer(),
                                _PaletteKeycaps(combo: _kEscKey),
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

  static const String _kArrowsKey = '↑+↓';
  static const String _kEnterKey = 'Enter';
  static const String _kEscKey = 'Esc';

  Widget _buildPaletteRow(
    BistreThemeData theme,
    List<_PaletteEntry> entries,
    int index,
    int clampedIndex,
  ) {
    final entry = entries[index];
    final showHeader =
        index == 0 || entries[index - 1].section != entry.section;
    final isSelected = index == clampedIndex;
    return Column(
      key: _itemKeys.putIfAbsent(index, GlobalKey.new),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (showHeader)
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
              color: theme.inkMuted,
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
          builder: (_, _, focused) => DecoratedBox(
            decoration: BoxDecoration(
              color: isSelected ? theme.bgSurface : null,
              borderRadius: BistreRadius.control,
              border: focused
                  ? Border.all(color: theme.accentBrass, width: 1.5)
                  : isSelected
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
                  if (entry.shortcut.isNotEmpty) ...[
                    const SizedBox(width: 8),
                    if (entry.isKeyCombo && isTouchPlatform)
                      const SizedBox.shrink()
                    else if (entry.isKeyCombo)
                      _PaletteKeycaps(combo: entry.shortcut)
                    else
                      InkText(
                        entry.shortcut,
                        role: InkTextRole.captionMeta,
                        color: theme.inkMuted,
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

class _PaletteKeycaps extends StatelessWidget {
  const _PaletteKeycaps({required this.combo});

  final String combo;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final keys = combo.split('+');
    return Directionality(
      textDirection: TextDirection.ltr,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 0; i < keys.length; i++) ...[
            if (i > 0) const SizedBox(width: 3),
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
                  keys[i],
                  style: BistreTypography.codeBlock(
                    theme.inkMuted,
                    config: theme.typography,
                  ).copyWith(fontSize: 11, height: 14 / 11),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _PaletteEntry {
  const _PaletteEntry({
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
