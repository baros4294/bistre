import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../controller/folio_controller.dart';
import 'palette_modal_frame.dart';
import 'shortcuts_overlay_parts.dart';

/// Retains [ShortcutsOverlay] through its GPU-composited VSYNC exit animation.
class ShortcutsOverlayHost extends StatelessWidget {
  const ShortcutsOverlayHost({
    super.key,
    required this.controller,
    required this.onTriggerFindInChat,
    required this.onTriggerSearch,
    required this.onToggleSidebar,
  });

  final FolioController controller;
  final VoidCallback onTriggerFindInChat;
  final VoidCallback onTriggerSearch;
  final VoidCallback onToggleSidebar;

  @override
  Widget build(BuildContext context) => PaletteOverlayHost(
    listenable: controller.stores.panes,
    isOpen: () => controller.shortcutsOverlayOpen,
    reduceMotionOverride: () => controller.reduceMotionOverride,
    builder: (visible, onExitComplete) => ShortcutsOverlay(
      controller: controller,
      onTriggerFindInChat: onTriggerFindInChat,
      onTriggerSearch: onTriggerSearch,
      onToggleSidebar: onToggleSidebar,
      visible: visible,
      onExitComplete: onExitComplete,
    ),
  );
}

/// Keyboard Shortcuts Overlay with built-in fuzzy search, vertical section
/// rail (desktop) or searchable dropdown (mobile), and tabular keycaps.
class ShortcutsOverlay extends StatefulWidget {
  const ShortcutsOverlay({
    super.key,
    required this.controller,
    required this.onTriggerFindInChat,
    required this.onTriggerSearch,
    required this.onToggleSidebar,
    this.visible = true,
    this.onExitComplete,
  });

  final FolioController controller;
  final VoidCallback onTriggerFindInChat;
  final VoidCallback onTriggerSearch;
  final VoidCallback onToggleSidebar;
  final bool visible;
  final VoidCallback? onExitComplete;

  @override
  State<ShortcutsOverlay> createState() => _ShortcutsOverlayState();
}

class _ShortcutsOverlayState extends State<ShortcutsOverlay>
    with PaletteModalStateMixin<ShortcutsOverlay> {
  ShortcutSection _section = ShortcutSection.all;
  String _query = '';
  String _cachedIndexSignature = '';
  List<ShortcutDirectoryEntry> _cachedEntries = const [];
  FuzzySearchIndex<ShortcutDirectoryEntry>? _cachedIndex;

  @override
  bool get paletteReduceMotion => widget.controller.reduceMotionOverride;

  List<ShortcutDirectoryEntry> _ensureDirectory(
    BistreLocalizationController l10n,
  ) {
    final sig =
        '${l10n.activeLocale}|${widget.controller.settings.customShortcutsJson}|${widget.controller.isStreaming}';
    if (_cachedIndex != null && _cachedIndexSignature == sig) {
      return _cachedEntries;
    }
    final entries = buildShortcutDirectory(
      ctrl: widget.controller,
      l10n: l10n,
      onTriggerFindInChat: widget.onTriggerFindInChat,
      onTriggerSearch: widget.onTriggerSearch,
      onToggleSidebar: widget.onToggleSidebar,
    );
    _cachedEntries = entries;
    _cachedIndexSignature = sig;
    _cachedIndex = FuzzySearchIndex<ShortcutDirectoryEntry>(
      entries,
      fieldsOf: (e) => <String>[
        e.label,
        shortcutSectionLabel(l10n, e.section),
        e.combo,
        shortcutChordSearchAliases(e.combo),
      ],
    );
    return entries;
  }

  List<ShortcutDirectoryEntry> _filterEntries(
    BistreLocalizationController l10n,
  ) {
    _ensureDirectory(l10n);
    return _cachedIndex!.search(
      _query,
      where: _section == ShortcutSection.all
          ? null
          : (e) => e.section == _section,
    );
  }

  void _clearQuery() {
    queryController.clear();
    setState(() {
      _query = '';
      selectedIndex = 0;
    });
    queryFocus.requestFocus();
  }

  void _activateEntry(ShortcutDirectoryEntry entry) {
    widget.controller.closeShortcutsOverlay();
    entry.onRun?.call();
  }

  void _openCustomize() {
    widget.controller.closeShortcutsOverlay();
    widget.controller.openSettingsAt(
      SettingsTab.general,
      sectionKey: 'shortcuts',
    );
  }

  KeyEventResult _onOverlayKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent || isImeComposing(queryController.value)) {
      return KeyEventResult.ignored;
    }
    final filtered = _filterEntries(BistreLocalizations.of(context));
    final clamped = filtered.isEmpty
        ? 0
        : selectedIndex.clamp(0, filtered.length - 1);
    return handlePaletteKeyEvent(
      event: event,
      editingValue: queryController.value,
      itemCount: filtered.length,
      selectedIndex: clamped,
      onSelect: selectAndReveal,
      onClearQuery: _clearQuery,
      onActivate: () {
        if (filtered.isNotEmpty) _activateEntry(filtered[clamped]);
      },
    );
  }

  Widget _buildHeader(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final compact = isPhoneWidth(context);
    return BistreSpacing.xy(compact ? 12 : 16, 12).pad(
      bistreRow([
        BistreUiIcon.keyboard.glyph(16, theme.accentWax),
        const SizedBox(width: 10),
        InkText.title(
          l10n.t(L10nKey.shortcutsOverlayTitle),
          singleLine: true,
        ).exp,
        const SizedBox(width: 8),
        if (compact)
          BistreIconButton(
            key: const ValueKey<String>('shortcuts_overlay_customize'),
            icon: BistreUiIcon.settings,
            size: 14,
            dimension: 32,
            semanticsLabel: l10n.t(L10nKey.shortcutsCustomize),
            onPressed: _openCustomize,
          )
        else
          AdaptiveTapTarget(
            child: BistreInteractive(
              key: const ValueKey<String>('shortcuts_overlay_customize'),
              semanticsLabel: l10n.t(L10nKey.shortcutsCustomize),
              onTap: _openCustomize,
              builder: (_, hovered, _) => DecoratedBox(
                decoration: bistreBox(
                  color: hovered ? theme.hoverTint : null,
                  radius: BistreRadius.control,
                ),
                child: BistreSpacing.xy(8, 6).pad(
                  bistreRow([
                    BistreUiIcon.settings.glyph(13, theme.inkSecondary),
                    const SizedBox(width: 6),
                    InkText.label(
                      l10n.t(L10nKey.shortcutsCustomize),
                      color: theme.inkSecondary,
                      singleLine: true,
                    ),
                  ]),
                ),
              ),
            ),
          ),
        const SizedBox(width: 4),
        BistreIconButton(
          key: const ValueKey<String>('shortcuts_overlay_close'),
          icon: BistreUiIcon.close,
          size: 14,
          dimension: 32,
          semanticsLabel: l10n.t(L10nKey.shellDismiss),
          onPressed: widget.controller.closeShortcutsOverlay,
        ),
      ], max: true),
    );
  }

  Widget _buildDirectoryList(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    List<ShortcutDirectoryEntry> entries,
    int clampedIndex,
  ) {
    if (entries.isEmpty) {
      return FolioEmptyState(
        icon: BistreUiIcon.search,
        title: l10n.t(L10nKey.commonNoMatches),
        actionLabel: _query.trim().isEmpty
            ? null
            : l10n.t(L10nKey.settingsClearSearch),
        actionKey: _query.trim().isEmpty
            ? null
            : const ValueKey<String>('shortcuts_empty_clear_search'),
        onAction: _query.trim().isEmpty ? null : _clearQuery,
        announce: true,
        padding: const EdgeInsetsDirectional.all(BistreSpacing.s24),
      );
    }
    final filteredCounts = shortcutSectionCounts(entries, (e) => e.section);
    return RepaintBoundary(
      child: ScrollEdgeFade.singleChild(
        fadeColor: theme.bgElevated,
        controller: scrollCtrl,
        padding: BistreSpacing.steb(0, 4, 0, 8),
        child: PaletteSelectionGlide(
          activeKey: tileKeys.putIfAbsent(clampedIndex, GlobalKey.new),
          reduceMotionOverride: widget.controller.reduceMotionOverride,
          flush: true,
          railWidth: 2.0,
          railColor: theme.reducedEffects
              ? theme.borderControl
              : theme.accentBrass,
          child: bistreColumn([
            for (var i = 0; i < entries.length; i++)
              buildShortcutDirectoryRow(
                context: context,
                theme: theme,
                entry: entries[i],
                isSelected: i == clampedIndex,
                showHeader:
                    i == 0 || entries[i - 1].section != entries[i].section,
                showTopDivider:
                    i > 0 && entries[i - 1].section != entries[i].section,
                sectionLabel: shortcutSectionLabel(l10n, entries[i].section),
                sectionCount: filteredCounts[entries[i].section] ?? 0,
                query: _query,
                itemKey: itemKeys.putIfAbsent(i, GlobalKey.new),
                tileKey: tileKeys.putIfAbsent(i, GlobalKey.new),
                onHoverEnter: () {
                  if (selectedIndex != i) setState(() => selectedIndex = i);
                },
                onTap: () => _activateEntry(entries[i]),
                reduceMotionOverride: widget.controller.reduceMotionOverride,
              ),
          ]),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final all = _ensureDirectory(l10n);
    final counts = shortcutSectionCounts(all, (e) => e.section);
    final entries = _filterEntries(l10n);
    final clampedIndex = entries.isEmpty
        ? 0
        : selectedIndex.clamp(0, entries.length - 1);
    final size = MediaQuery.sizeOf(context);
    final useTwoPane =
        !isPhoneWidth(context) &&
        size.width >= 680 &&
        textScaleOf(context) < 1.5;
    final showFooter =
        useTwoPane && !isCompactHeight(context) && textScaleOf(context) < 1.5;
    final placeholder = l10n.t(L10nKey.shortcutsSearchPlaceholder);

    final mainColumn = ColoredBox(
      color: theme.bgElevated,
      child: bistreColumn([
        BistreSpacing.xy(16, 10).pad(
          PaletteSearchInput(
            controller: queryController,
            focusNode: queryFocus,
            placeholder: placeholder,
            semanticsLabel: placeholder,
            matchCounter: '${entries.length} / ${all.length}',
            inputKey: const ValueKey<String>('shortcuts_overlay_search'),
            clearKey: const ValueKey<String>('shortcuts_overlay_clear'),
            counterKey: const ValueKey<String>('shortcuts_overlay_count'),
            reduceMotionOverride: widget.controller.reduceMotionOverride,
            onClear: _clearQuery,
            onChanged: (q) => setState(() {
              _query = q;
              selectedIndex = 0;
            }),
            onSubmitted: () {
              final filtered = _filterEntries(l10n);
              if (filtered.isEmpty) return;
              _activateEntry(
                filtered[selectedIndex.clamp(0, filtered.length - 1)],
              );
            },
          ),
        ),
        const FolioDivider(),
        if (!useTwoPane) ...[
          BistreSpacing.xy(12, 8).pad(
            buildCompactSectionFilter(
              l10n: l10n,
              selected: _section,
              counts: counts,
              reduceMotionOverride: widget.controller.reduceMotionOverride,
              onSelected: (sec) => setState(() {
                _section = sec;
                selectedIndex = 0;
              }),
            ),
          ),
          const FolioDivider(),
        ],
        BistreListboxLiveAnnouncement(
          announcement: entries.isEmpty ? '' : entries[clampedIndex].label,
        ),
        _buildDirectoryList(context, theme, l10n, entries, clampedIndex).exp,
      ], max: true),
    );

    return PaletteModalShell(
      onDismiss: widget.controller.closeShortcutsOverlay,
      visible: widget.visible,
      onExitComplete: widget.onExitComplete,
      reduceMotionOverride: widget.controller.reduceMotionOverride,
      onKeyEvent: _onOverlayKey,
      surfaceKey: const ValueKey<String>('shortcuts_overlay_sheet'),
      padding: EdgeInsetsDirectional.all(useTwoPane ? 16 : 12),
      maxWidth: useTwoPane ? 780.0 : math.min(540.0, size.width - 24),
      maxHeight: math.min(
        useTwoPane ? 560.0 : size.height * 0.84,
        size.height - 40,
      ),
      child: bistreColumn([
        _buildHeader(context, theme, l10n),
        const FolioDivider(),
        (useTwoPane
                ? Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      ShortcutsSectionRail(
                        selected: _section,
                        counts: counts,
                        onSelected: (sec) => setState(() {
                          _section = sec;
                          selectedIndex = 0;
                        }),
                      ),
                      const FolioDivider(vertical: true),
                      mainColumn.exp,
                    ],
                  )
                : mainColumn)
            .exp,
        if (showFooter) ...[
          const FolioDivider(),
          PaletteKeyHintFooter(
            leadingCombos: const <String>['↑+↓', 'Tab', 'Enter'],
            trailingCombo: 'Esc',
            reduceMotionOverride: widget.controller.reduceMotionOverride,
          ),
        ],
      ], max: true),
    );
  }
}
