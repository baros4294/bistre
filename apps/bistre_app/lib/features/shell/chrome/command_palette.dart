import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../controller/folio_controller.dart';
import 'command_palette_entries.dart';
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
    listenable: controller.stores.panes,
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

sealed class _CommandListRow {
  const _CommandListRow();
}

final class _CommandSectionRow extends _CommandListRow {
  const _CommandSectionRow(
    this.section,
    this.count, {
    required this.showTopDivider,
  });

  final String section;
  final int count;
  final bool showTopDivider;
}

final class _CommandItemRow extends _CommandListRow {
  const _CommandItemRow(this.entry, this.entryIndex);

  final CommandPaletteEntry entry;
  final int entryIndex;
}

/// Virtualized keyboard-driven command menu across DAG actions, built-in
/// actions, chats, assistants, and models.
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
  String _query = '';

  @override
  bool get paletteReduceMotion => widget.controller.reduceMotionOverride;

  void _clearQuery() {
    queryController.clear();
    setState(() {
      _query = '';
      selectedIndex = 0;
    });
    queryFocus.requestFocus();
  }

  void _runEntry(CommandPaletteEntry entry) {
    widget.controller.settingsController.closeCommandPalette();
    entry.onRun();
  }

  Widget? _buildTrailing(
    BistreThemeData theme,
    CommandPaletteEntry entry, {
    required bool isSelected,
    required bool showKeycaps,
    required bool stackTrailing,
  }) {
    if (entry.shortcut.isEmpty) return null;
    if (entry.isKeyCombo && !showKeycaps) return null;
    if (entry.isKeyCombo) {
      return buildPaletteKeycaps(
        theme,
        entry.shortcut,
        highlighted: isSelected,
        query: _query,
      );
    }
    final caption = InkText.caption(
      entry.shortcut,
      singleLine: !stackTrailing,
      textAlign: TextAlign.end,
    );
    return stackTrailing
        ? caption
        : caption.align(AlignmentDirectional.centerEnd).flexible;
  }

  List<_CommandListRow> _buildFlatRows(List<CommandPaletteEntry> entries) {
    final counts = <String, int>{};
    for (final e in entries) {
      counts[e.section] = (counts[e.section] ?? 0) + 1;
    }
    final rows = <_CommandListRow>[];
    for (var i = 0; i < entries.length; i++) {
      final entry = entries[i];
      if (i == 0 || entries[i - 1].section != entry.section) {
        rows.add(
          _CommandSectionRow(
            entry.section,
            counts[entry.section] ?? 0,
            showTopDivider: i > 0,
          ),
        );
      }
      rows.add(_CommandItemRow(entry, i));
    }
    return rows;
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final entries = buildCommandPaletteEntries(
      l10n: l10n,
      ctrl: ctrl,
      query: _query,
      onTriggerFindInChat: widget.onTriggerFindInChat,
      onTriggerSearch: widget.onTriggerSearch,
      onToggleSidebar: widget.onToggleSidebar,
      onTriggerExport: widget.onTriggerExport,
    );
    final rows = _buildFlatRows(entries);
    final clampedIndex = entries.isEmpty
        ? 0
        : selectedIndex.clamp(0, entries.length - 1);
    final showKeycaps = !(isTouchPlatform && isPhoneWidth(context));
    final stackTrailing =
        MediaQuery.textScalerOf(context).scale(1.0) >= 1.5 ||
        isPhoneWidth(context);
    final placeholder = l10n.t(L10nKey.palettePlaceholder);
    final activeIconColor = BistreAccentOption.readableInk(
      theme.accentWax,
      <Color>[theme.bgElevated],
      theme.inkPrimary,
      minRatio: theme.reducedEffects ? 7.0 : 4.5,
    );

    return PaletteModalFrame(
      onDismiss: ctrl.settingsController.closeCommandPalette,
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
        onSelect: (idx) =>
            selectAndRevealIndex(idx, totalCount: entries.length),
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
                : RepaintBoundary(
                    child: ScrollEdgeFade(
                      fadeColor: theme.bgElevated,
                      child: ListView.builder(
                        controller: scrollCtrl,
                        padding: BistreSpacing.steb(0, 4, 0, 8),
                        scrollCacheExtent: const ScrollCacheExtent.pixels(160),
                        addAutomaticKeepAlives: false,
                        itemCount: rows.length,
                        itemBuilder: (_, i) => switch (rows[i]) {
                          _CommandSectionRow(
                            :final section,
                            :final count,
                            :final showTopDivider,
                          ) =>
                            buildEditorialSectionHeader(
                              theme: theme,
                              label: section,
                              count: count,
                              showTopDivider: showTopDivider,
                            ),
                          _CommandItemRow(:final entry, :final entryIndex) =>
                            PaletteActionRow(
                              icon: entry.icon,
                              iconColor: entryIndex == clampedIndex
                                  ? activeIconColor
                                  : theme.inkSecondary,
                              label: entry.label,
                              semanticsLabel: joinSemanticsLabel(
                                entry.label,
                                entry.shortcut,
                              ),
                              query: _query,
                              isSelected: entryIndex == clampedIndex,
                              stackTrailing: stackTrailing,
                              trailing: _buildTrailing(
                                theme,
                                entry,
                                isSelected: entryIndex == clampedIndex,
                                showKeycaps: showKeycaps,
                                stackTrailing: stackTrailing,
                              ),
                              onHoverEnter: () {
                                if (selectedIndex != entryIndex) {
                                  setState(() => selectedIndex = entryIndex);
                                }
                              },
                              onTap: () => _runEntry(entry),
                            ),
                        },
                      ),
                    ),
                  ))
            .flexible,
      ],
    );
  }
}
