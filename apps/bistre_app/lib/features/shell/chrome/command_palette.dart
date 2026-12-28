import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../bridge/action_stream.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/primitives/ink_text_style.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../assistants/assistant_icon_catalog.dart';
import '../controller/folio_controller.dart';
import 'palette_modal_frame.dart';
import 'shortcuts_overlay_parts.dart';

/// Retains [CommandPalette] through its GPU-composited VSYNC exit animation
/// (snapping instantly under `reducedEffects` / `MediaQuery.disableAnimations`).
class CommandPaletteHost extends StatefulWidget {
  const CommandPaletteHost({
    super.key,
    required this.controller,
    required this.onTriggerFindInChat,
    required this.onTriggerSearch,
    required this.onToggleSidebar,
    this.onTriggerExport,
  });

  final FolioController controller;
  final VoidCallback onTriggerFindInChat, onTriggerSearch, onToggleSidebar;
  final VoidCallback? onTriggerExport;

  @override
  State<CommandPaletteHost> createState() => _CommandPaletteHostState();
}

class _CommandPaletteHostState extends State<CommandPaletteHost> {
  bool _mounted = false, _visible = false;

  @override
  void initState() {
    super.initState();
    _mounted = _visible = widget.controller.commandPaletteOpen;
    widget.controller.addListener(_sync);
  }

  @override
  void didUpdateWidget(covariant CommandPaletteHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_sync);
      widget.controller.addListener(_sync);
      _sync();
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_sync);
    super.dispose();
  }

  void _sync() {
    final open = widget.controller.commandPaletteOpen;
    if (open) {
      if (!_mounted || !_visible) setState(() => _mounted = _visible = true);
      return;
    }
    if (!_mounted) return;
    final reduced =
        mounted &&
        BistreMotion.shouldReduceMotion(
          context,
          reduceMotionOverride: widget.controller.reduceMotionOverride,
        );
    setState(() {
      _visible = false;
      if (reduced) _mounted = false;
    });
  }

  @override
  Widget build(BuildContext context) => !_mounted
      ? const SizedBox.shrink()
      : CommandPalette(
          controller: widget.controller,
          onTriggerFindInChat: widget.onTriggerFindInChat,
          onTriggerSearch: widget.onTriggerSearch,
          onToggleSidebar: widget.onToggleSidebar,
          onTriggerExport: widget.onTriggerExport,
          visible: _visible,
          onExitComplete: () {
            if (mounted && !_visible) setState(() => _mounted = false);
          },
        );
}

/// Instant keyboard-driven Command Menu across Actions, Chats, Assistants, and Models.
class CommandPalette extends StatefulWidget {
  const CommandPalette({
    super.key,
    required this.controller,
    required this.onTriggerFindInChat,
    required this.onTriggerSearch,
    required this.onToggleSidebar,
    this.onTriggerExport,
    this.visible = true,
    this.onExitComplete,
  });

  final FolioController controller;
  final VoidCallback onTriggerFindInChat;
  final VoidCallback onTriggerSearch;
  final VoidCallback onToggleSidebar;
  final VoidCallback? onTriggerExport;
  final bool visible;
  final VoidCallback? onExitComplete;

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
    final modelsSection = l10n.t(L10nKey.paletteSectionModels);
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
        ctrl.openShortcutsOverlay,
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
          icon: resolveAssistantIcon(assistant.iconSlug),
          label: assistant.name,
          shortcut: assistant.roleSubtitle,
          isKeyCombo: false,
          onRun: () => unawaited(
            ctrl.assistantCatalogController.selectAssistant(assistant.id),
          ),
        ),
      for (final p in ctrl.providers)
        if (p.isReady)
          ..._modelEntries(ctrl, modelsSection, p.id, p.name, p.defaultModel),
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
          trigger: ActionTriggerKind.palette,
          source: e.section == actionsSection
              ? ActionSourceKind.builtinCommand
              : e.section == chatsSection
              ? ActionSourceKind.thread
              : e.section == assistantsSection
              ? ActionSourceKind.assistant
              : ActionSourceKind.builtinCommand,
          label: e.label,
          section: e.section,
          shortcut: e.shortcut,
          isKeyCombo: e.isKeyCombo,
        ),
      );
    }
    final proj = queryActionStream(
      trigger: ActionTriggerKind.palette,
      query: _query,
      limit: math.max(1, all.length),
      items: inputs,
    );
    return <_PaletteEntry>[
      for (final item in proj.items)
        if (byId[item.id] case final entry?) entry,
    ];
  }

  Iterable<_PaletteEntry> _modelEntries(
    FolioController ctrl,
    String section,
    String providerId,
    String providerName,
    String defaultModel,
  ) {
    final loaded = ctrl.modelsForProvider(providerId);
    final ids = loaded.isNotEmpty
        ? loaded.map((m) => m.id)
        : (defaultModel.trim().isEmpty
              ? const <String>[]
              : <String>[defaultModel.trim()]);
    return [
      for (final id in ids)
        (
          section: section,
          icon: BistreUiIcon.sliders,
          label: id,
          shortcut: providerName,
          isKeyCombo: false,
          onRun: () => unawaited(
            ctrl.providerCatalogController.setActiveProviderAndModel(
              providerId,
              id,
              forOpenChat: true,
            ),
          ),
        ),
    ];
  }

  void _clearQuery() {
    queryController.clear();
    setState(() {
      _query = '';
      selectedIndex = 0;
    });
    queryFocus.requestFocus();
  }

  void _runEntry(_PaletteEntry entry) {
    widget.controller.closeCommandPalette();
    entry.onRun();
  }

  static const double _kListTopPad = 4;
  static const double _kListBottomPad = 8;

  bool _showKeycapsForContext(BuildContext context) =>
      !(isTouchPlatform && isPhoneWidth(context));

  double _measureLineHeight(
    String sample,
    TextStyle style,
    TextScaler scaler,
    TextDirection dir,
  ) {
    final painter = TextPainter(
      text: TextSpan(text: sample.isEmpty ? 'Ag' : sample, style: style),
      textDirection: dir,
      textScaler: scaler,
      maxLines: 1,
    );
    try {
      painter.layout();
      return painter.height;
    } finally {
      painter.dispose();
    }
  }

  double? _snapListViewportHeight({
    required double availableHeight,
    required BistreThemeData theme,
    required List<_PaletteEntry> entries,
    required TextScaler scaler,
    required TextDirection dir,
    required bool showKeycaps,
  }) {
    if (!availableHeight.isFinite || availableHeight <= 0 || entries.isEmpty) {
      return null;
    }
    final eyebrowStyle = resolveInkTextStyle(
      InkTextRole.sectionEyebrow,
      theme,
      color: theme.inkMuted,
      boldText: false,
    );
    final captionStyle = resolveInkTextStyle(
      InkTextRole.captionMeta,
      theme,
      color: theme.inkMuted,
      boldText: false,
    );
    final rowStyle = resolveInkTextStyle(
      InkTextRole.bodyCompact,
      theme,
      color: theme.inkPrimary,
      boldText: false,
    );
    final kbdLineH = _measureLineHeight(
      'Esc',
      BistreTypography.kbdKey(theme.inkSecondary, config: theme.typography),
      scaler,
      dir,
    );
    final captionLineH = _measureLineHeight('9', captionStyle, scaler, dir);
    const bevelExtra = 0.0;
    var used = _kListTopPad;
    var snapped = 0.0;
    var overflowed = false;
    for (var i = 0; i < entries.length; i++) {
      final entry = entries[i];
      final isHeader = i == 0 || entries[i - 1].section != entry.section;
      final headerH = isHeader
          ? (i == 0 ? 12.0 : 21.0) +
                math.max(
                  _measureLineHeight(entry.section, eyebrowStyle, scaler, dir),
                  captionLineH,
                )
          : 0.0;
      final rowLineH = _measureLineHeight(entry.label, rowStyle, scaler, dir);
      final hasKeycaps =
          entry.shortcut.isNotEmpty && entry.isKeyCombo && showKeycaps;
      final capH = math.max(
        20.0,
        kbdLineH + (theme.reducedEffects ? 7.0 : 6.0) + bevelExtra,
      );
      final contentH = hasKeycaps
          ? math.max(math.max(14.0, rowLineH), capH)
          : math.max(14.0, rowLineH);
      final tileH = contentH + 18.0;
      final itemH = headerH + tileH;
      if (used + itemH <= availableHeight + 0.5) {
        used += itemH;
        snapped = used;
      } else {
        overflowed = true;
        break;
      }
    }
    if (!overflowed || snapped <= 0) return null;
    return math.min(snapped, availableHeight);
  }

  Map<String, int> _sectionCounts(List<_PaletteEntry> entries) {
    final counts = <String, int>{};
    for (final e in entries) {
      counts[e.section] = (counts[e.section] ?? 0) + 1;
    }
    return counts;
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final entries = _buildEntries(l10n, ctrl);
    final sectionCounts = _sectionCounts(entries);
    final clampedIndex = entries.isEmpty
        ? 0
        : selectedIndex.clamp(0, entries.length - 1);
    final counter = entries.isEmpty
        ? '0 / 0'
        : '${clampedIndex + 1} / ${entries.length}';
    final showKeycaps = _showKeycapsForContext(context);

    final placeholder = l10n.t(L10nKey.palettePlaceholder);
    return PaletteModalFrame(
      onDismiss: ctrl.closeCommandPalette,
      visible: widget.visible,
      onExitComplete: widget.onExitComplete,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      topPadding: 68,
      maxWidth: 580,
      maxHeight: 454,
      flushHeader: true,
      matchCounter: counter,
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
        onClearQuery: _clearQuery,
        onActivate: () => _runEntry(entries[clampedIndex]),
      ),
      children: [
        BistreListboxLiveAnnouncement(
          announcement: entries.isEmpty ? '' : entries[clampedIndex].label,
        ),
        (entries.isEmpty
                ? FolioEmptyState(
                    icon: BistreUiIcon.search,
                    title: l10n.t(L10nKey.paletteEmpty),
                    actionLabel: _query.trim().isEmpty
                        ? null
                        : l10n.t(L10nKey.settingsClearSearch),
                    actionKey: _query.trim().isEmpty
                        ? null
                        : const ValueKey<String>('palette_empty_clear_search'),
                    onAction: _query.trim().isEmpty ? null : _clearQuery,
                    announce: true,
                    padding: BistreSpacing.xy(20, BistreSpacing.s24),
                  )
                : LayoutBuilder(
                    builder: (context, constraints) {
                      final snappedHeight = _snapListViewportHeight(
                        availableHeight: constraints.maxHeight,
                        theme: theme,
                        entries: entries,
                        scaler: MediaQuery.textScalerOf(context),
                        dir: Directionality.of(context),
                        showKeycaps: showKeycaps,
                      );
                      final list = ScrollEdgeFade.singleChild(
                        fadeColor: theme.bgElevated,
                        controller: scrollCtrl,
                        padding: BistreSpacing.steb(
                          0,
                          _kListTopPad,
                          0,
                          _kListBottomPad,
                        ),
                        child: PaletteSelectionGlide(
                          activeKey: tileKeys.putIfAbsent(
                            clampedIndex,
                            GlobalKey.new,
                          ),
                          reduceMotionOverride: ctrl.reduceMotionOverride,
                          flush: true,
                          child: bistreColumn([
                            for (var index = 0; index < entries.length; index++)
                              _buildPaletteRow(
                                context,
                                theme,
                                entries,
                                sectionCounts,
                                index,
                                clampedIndex,
                                showKeycaps: showKeycaps,
                              ),
                          ]),
                        ),
                      );
                      return SizedBox(height: snappedHeight, child: list);
                    },
                  ))
            .flexible,
      ],
    );
  }

  Widget _buildPaletteRow(
    BuildContext context,
    BistreThemeData theme,
    List<_PaletteEntry> entries,
    Map<String, int> sectionCounts,
    int index,
    int clampedIndex, {
    required bool showKeycaps,
  }) {
    final entry = entries[index];
    final isSelected = index == clampedIndex;
    final showHeader =
        index == 0 || entries[index - 1].section != entry.section;
    return Column(
      key: itemKeys.putIfAbsent(index, GlobalKey.new),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (showHeader)
          buildEditorialSectionHeader(
            theme: theme,
            label: entry.section,
            count: sectionCounts[entry.section] ?? 0,
            showTopDivider: index > 0,
          ),
        buildPaletteTile(
          tileKey: tileKeys.putIfAbsent(index, GlobalKey.new),
          theme: theme,
          semanticsLabel: joinSemanticsLabel(entry.label, entry.shortcut),
          isSelected: isSelected,
          externalSelectionHighlight: true,
          flush: true,
          onHoverEnter: () {
            if (selectedIndex != index) setState(() => selectedIndex = index);
          },
          onTap: () => _runEntry(entry),
          padding: BistreSpacing.xy(16, 9),
          child: bistreRow([
            entry.icon.glyph(
              14,
              isSelected ? theme.accentWax : theme.inkSecondary,
            ),
            const SizedBox(width: 10),
            buildFuzzyHighlightedLabel(
              context: context,
              theme: theme,
              text: entry.label,
              query: _query,
              isSelected: isSelected,
            ).exp,
            if (entry.shortcut.isNotEmpty) ...[
              const SizedBox(width: 10),
              if (entry.isKeyCombo && !showKeycaps)
                const SizedBox.shrink()
              else if (entry.isKeyCombo)
                buildPaletteKeycaps(
                  theme,
                  entry.shortcut,
                  highlighted: isSelected,
                  query: _query,
                )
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
