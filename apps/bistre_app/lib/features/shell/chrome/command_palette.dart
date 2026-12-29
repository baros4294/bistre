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

/// Retains [CommandPalette] through its GPU-composited VSYNC exit animation.
class CommandPaletteHost extends StatelessWidget {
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
  Widget build(BuildContext context) => PaletteOverlayHost(
    listenable: controller,
    isOpen: () => controller.commandPaletteOpen,
    reduceMotionOverride: () => controller.reduceMotionOverride,
    builder: (visible, onExitComplete) => CommandPalette(
      controller: controller,
      onTriggerFindInChat: onTriggerFindInChat,
      onTriggerSearch: onTriggerSearch,
      onToggleSidebar: onToggleSidebar,
      onTriggerExport: onTriggerExport,
      visible: visible,
      onExitComplete: onExitComplete,
    ),
  );
}

/// Keyboard-driven command menu across actions, chats, assistants, and models.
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
  final VoidCallback onTriggerFindInChat, onTriggerSearch, onToggleSidebar;
  final VoidCallback? onTriggerExport;
  final bool visible;
  final VoidCallback? onExitComplete;

  @override
  State<CommandPalette> createState() => _CommandPaletteState();
}

class _CommandPaletteState extends State<CommandPalette>
    with PaletteModalStateMixin<CommandPalette> {
  static const double _kListTopPad = 4;
  static const double _kListBottomPad = 8;

  String _query = '';

  @override
  bool get paletteReduceMotion => widget.controller.reduceMotionOverride;

  List<_PaletteEntry> _buildEntries(
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final actionsSec = l10n.t(L10nKey.paletteSectionActions);
    final chatsSec = l10n.t(L10nKey.paletteSectionFolios);
    final assistantsSec = l10n.t(L10nKey.paletteSectionAssistants);
    final modelsSec = l10n.t(L10nKey.paletteSectionModels);
    final actionSpecs = <(BistreUiIcon, L10nKey, VoidCallback, String?)>[
      (
        BistreUiIcon.newChat,
        L10nKey.shortcutNewFolio,
        () => unawaited(ctrl.createNewFolio()),
        'new_chat',
      ),
      (
        BistreUiIcon.search,
        L10nKey.shortcutFindInChat,
        widget.onTriggerFindInChat,
        'find_in_chat',
      ),
      (
        BistreUiIcon.chat,
        L10nKey.shortcutSearch,
        widget.onTriggerSearch,
        'search',
      ),
      (BistreUiIcon.server, L10nKey.studioTitle, ctrl.toggleWorkbench, null),
      (
        BistreUiIcon.sidebar,
        L10nKey.shortcutSidebar,
        widget.onToggleSidebar,
        'sidebar',
      ),
      if (ctrl.activeThread != null &&
          ctrl.visibleBranchNodes.isNotEmpty &&
          widget.onTriggerExport != null)
        (
          BistreUiIcon.exportIcon,
          L10nKey.paletteExportChat,
          widget.onTriggerExport!,
          null,
        ),
      (
        BistreUiIcon.key,
        L10nKey.shortcutSettings,
        ctrl.openSettings,
        'settings',
      ),
      (
        BistreUiIcon.think,
        L10nKey.settingsTabDefaultModels,
        () => ctrl.openSettings(SettingsTab.defaultModels),
        null,
      ),
      (
        BistreUiIcon.keyboard,
        L10nKey.shortcutShortcuts,
        ctrl.openShortcutsOverlay,
        'shortcuts',
      ),
      (
        BistreUiIcon.download,
        L10nKey.settingsSubtabUpdatesUpdates,
        () => ctrl.openSettingsAt(SettingsTab.data, sectionKey: 'updates'),
        null,
      ),
    ];
    final all = <_PaletteEntry>[
      for (final (icon, key, onRun, sid) in actionSpecs)
        (
          section: actionsSec,
          source: ActionSourceKind.builtinCommand,
          icon: icon,
          label: l10n.t(key),
          shortcut: sid == null ? '' : ctrl.shortcutFor(sid),
          isKeyCombo: sid != null,
          onRun: onRun,
        ),
      for (final thread in ctrl.threads)
        (
          section: chatsSec,
          source: ActionSourceKind.thread,
          icon: thread.isPinned ? BistreUiIcon.pinFilled : BistreUiIcon.chat,
          label: thread.title,
          shortcut: '',
          isKeyCombo: false,
          onRun: () => unawaited(ctrl.selectThread(thread.id)),
        ),
      for (final assistant in ctrl.assistants)
        (
          section: assistantsSec,
          source: ActionSourceKind.assistant,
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
          ..._modelEntries(ctrl, modelsSec, p.id, p.name, p.defaultModel),
    ];
    final byId = <String, _PaletteEntry>{};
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
          source: ActionSourceKind.builtinCommand,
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

  double _lineHeight(
    String sample,
    TextStyle style,
    TextScaler scaler,
    TextDirection dir,
  ) {
    final p = TextPainter(
      text: TextSpan(text: sample.isEmpty ? 'Ag' : sample, style: style),
      textDirection: dir,
      textScaler: scaler,
      maxLines: 1,
    );
    try {
      p.layout();
      return p.height;
    } finally {
      p.dispose();
    }
  }

  double? _snapListViewportHeight(
    double availableHeight,
    BistreThemeData theme,
    List<_PaletteEntry> entries,
    TextScaler scaler,
    TextDirection dir,
    bool showKeycaps,
  ) {
    if (!availableHeight.isFinite || availableHeight <= 0 || entries.isEmpty) {
      return null;
    }
    TextStyle st(InkTextRole r, Color c) =>
        resolveInkTextStyle(r, theme, color: c, boldText: false);
    final eyebrowStyle = st(InkTextRole.sectionEyebrow, theme.inkMuted);
    final captionH = _lineHeight(
      '9',
      st(InkTextRole.captionMeta, theme.inkMuted),
      scaler,
      dir,
    );
    final rowStyle = st(InkTextRole.bodyCompact, theme.inkPrimary);
    final kbdH = _lineHeight(
      'Esc',
      BistreTypography.kbdKey(theme.inkSecondary, config: theme.typography),
      scaler,
      dir,
    );
    final capH = math.max(20.0, kbdH + (theme.reducedEffects ? 7.0 : 6.0));
    var used = _kListTopPad, snapped = 0.0;
    for (var i = 0; i < entries.length; i++) {
      final e = entries[i];
      final headerH = i == 0 || entries[i - 1].section != e.section
          ? (i == 0 ? 12.0 : 21.0) +
                math.max(
                  _lineHeight(e.section, eyebrowStyle, scaler, dir),
                  captionH,
                )
          : 0.0;
      final rowH = math.max(14.0, _lineHeight(e.label, rowStyle, scaler, dir));
      final hasCaps = e.shortcut.isNotEmpty && e.isKeyCombo && showKeycaps;
      final itemH = headerH + (hasCaps ? math.max(rowH, capH) : rowH) + 18.0;
      if (used + itemH <= availableHeight + 0.5) {
        used += itemH;
        snapped = used;
      } else {
        return snapped > 0 ? math.min(snapped, availableHeight) : null;
      }
    }
    return null;
  }

  Widget? _buildTrailing(
    BistreThemeData theme,
    _PaletteEntry entry, {
    required bool isSelected,
    required bool showKeycaps,
  }) {
    if (entry.shortcut.isEmpty) return null;
    if (entry.isKeyCombo && !showKeycaps) return const SizedBox.shrink();
    if (entry.isKeyCombo) {
      return buildPaletteKeycaps(
        theme,
        entry.shortcut,
        highlighted: isSelected,
        query: _query,
      );
    }
    return InkText.caption(
      entry.shortcut,
      singleLine: true,
      textAlign: TextAlign.end,
    ).align(AlignmentDirectional.centerEnd).flexible;
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final entries = _buildEntries(l10n, ctrl);
    final counts = <String, int>{};
    for (final e in entries) {
      counts[e.section] = (counts[e.section] ?? 0) + 1;
    }
    final clampedIndex = entries.isEmpty
        ? 0
        : selectedIndex.clamp(0, entries.length - 1);
    final showKeycaps = !(isTouchPlatform && isPhoneWidth(context));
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
      matchCounter: entries.isEmpty
          ? '0 / 0'
          : '${clampedIndex + 1} / ${entries.length}',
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
                    builder: (context, constraints) => SizedBox(
                      height: _snapListViewportHeight(
                        constraints.maxHeight,
                        theme,
                        entries,
                        MediaQuery.textScalerOf(context),
                        Directionality.of(context),
                        showKeycaps,
                      ),
                      child: RepaintBoundary(
                        child: ScrollEdgeFade.singleChild(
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
                              for (var i = 0; i < entries.length; i++)
                                PaletteActionRow(
                                  key: itemKeys.putIfAbsent(i, GlobalKey.new),
                                  tileKey: tileKeys.putIfAbsent(
                                    i,
                                    GlobalKey.new,
                                  ),
                                  icon: entries[i].icon,
                                  iconColor: i == clampedIndex
                                      ? theme.accentWax
                                      : theme.inkSecondary,
                                  label: entries[i].label,
                                  semanticsLabel: joinSemanticsLabel(
                                    entries[i].label,
                                    entries[i].shortcut,
                                  ),
                                  query: _query,
                                  isSelected: i == clampedIndex,
                                  header:
                                      i == 0 ||
                                          entries[i - 1].section !=
                                              entries[i].section
                                      ? buildEditorialSectionHeader(
                                          theme: theme,
                                          label: entries[i].section,
                                          count:
                                              counts[entries[i].section] ?? 0,
                                          showTopDivider: i > 0,
                                        )
                                      : null,
                                  trailing: _buildTrailing(
                                    theme,
                                    entries[i],
                                    isSelected: i == clampedIndex,
                                    showKeycaps: showKeycaps,
                                  ),
                                  onHoverEnter: () {
                                    if (selectedIndex != i) {
                                      setState(() => selectedIndex = i);
                                    }
                                  },
                                  onTap: () => _runEntry(entries[i]),
                                ),
                            ]),
                          ),
                        ),
                      ),
                    ),
                  ))
            .flexible,
      ],
    );
  }
}

typedef _PaletteEntry = ({
  String section,
  ActionSourceKind source,
  BistreUiIcon icon,
  String label,
  String shortcut,
  bool isKeyCombo,
  VoidCallback onRun,
});
