import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../controller/folio_controller.dart';
import 'palette_modal_frame.dart';
import 'search_vector_glyphs.dart';
import 'shortcuts_overlay_parts.dart';

/// Retains [ShortcutsOverlay] through its GPU-composited VSYNC exit animation
/// (snapping instantly under `reducedEffects` / `MediaQuery.disableAnimations`).
class ShortcutsOverlayHost extends StatefulWidget {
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
  State<ShortcutsOverlayHost> createState() => _ShortcutsOverlayHostState();
}

class _ShortcutsOverlayHostState extends State<ShortcutsOverlayHost> {
  bool _mountedOverlay = false;
  bool _visible = false;

  @override
  void initState() {
    super.initState();
    _mountedOverlay = _visible = widget.controller.shortcutsOverlayOpen;
    widget.controller.addListener(_sync);
  }

  @override
  void didUpdateWidget(covariant ShortcutsOverlayHost oldWidget) {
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
    final open = widget.controller.shortcutsOverlayOpen;
    if (open) {
      if (!_mountedOverlay || !_visible) {
        setState(() {
          _mountedOverlay = true;
          _visible = true;
        });
      }
      return;
    }
    if (!_mountedOverlay) return;
    final reduced =
        mounted &&
        BistreMotion.shouldReduceMotion(
          context,
          reduceMotionOverride: widget.controller.reduceMotionOverride,
        );
    setState(() {
      _visible = false;
      if (reduced) _mountedOverlay = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    if (!_mountedOverlay) return const SizedBox.shrink();
    return ShortcutsOverlay(
      controller: widget.controller,
      onTriggerFindInChat: widget.onTriggerFindInChat,
      onTriggerSearch: widget.onTriggerSearch,
      onToggleSidebar: widget.onToggleSidebar,
      visible: _visible,
      onExitComplete: () {
        if (!mounted || _visible) return;
        setState(() => _mountedOverlay = false);
      },
    );
  }
}

/// Editorial Keyboard Shortcuts Overlay with built-in fuzzy search, vertical
/// section rail (desktop) / searchable dropdown (mobile), engraved Inter tabular
/// keycaps with live highlight, and GPU-composited VSYNC choreography.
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

  Map<ShortcutSection, int> _sectionCounts(
    List<ShortcutDirectoryEntry> entries,
  ) {
    final counts = <ShortcutSection, int>{
      for (final s in ShortcutSection.values) s: 0,
    };
    counts[ShortcutSection.all] = entries.length;
    for (final e in entries) {
      counts[e.section] = (counts[e.section] ?? 0) + 1;
    }
    return counts;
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
    final l10n = BistreLocalizations.of(context);
    final filtered = _filterEntries(l10n);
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
                  if (!compact) ...[
                    const SizedBox(width: 6),
                    InkText.label(
                      l10n.t(L10nKey.shortcutsCustomize),
                      color: theme.inkSecondary,
                      singleLine: true,
                    ),
                  ],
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

  Widget _buildSearchBand(
    BistreThemeData theme,
    BistreLocalizationController l10n, {
    required int activeIndex,
    required int matchedCount,
    required int totalCount,
  }) {
    final placeholder = l10n.t(L10nKey.shortcutsSearchPlaceholder);
    final counter = matchedCount == 0
        ? '0 / $totalCount'
        : '${activeIndex + 1} / $matchedCount';
    return BistreSpacing.xy(16, 10).pad(
      ListenableBuilder(
        listenable: queryFocus,
        builder: (_, child) {
          final focused = queryFocus.hasFocus;
          final fill = theme.reducedEffects
              ? theme.bgSurface
              : theme.recessedSurfaceOn(
                  theme.bgElevated,
                  lightDepth: focused ? 0.03 : 0.045,
                  darkDepth: focused ? 0.18 : 0.26,
                );
          final border = focused
              ? (theme.reducedEffects ? theme.borderControl : theme.accentBrass)
              : (theme.reducedEffects
                    ? theme.borderControl
                    : theme.borderHairline);
          return EaseDecoration(
            decoration: bistreBox(
              color: fill,
              radius: BistreRadius.control,
              borderColor: border,
              borderWidth: focused && theme.reducedEffects ? 1.5 : 1.0,
            ),
            child: child!,
          );
        },
        child: BistreSpacing.xy(12, 8).pad(
          ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 28),
            child: bistreRow([
              ListenableBuilder(
                listenable: Listenable.merge([queryFocus, queryController]),
                builder: (_, _) => SearchLensGlyph(
                  active:
                      queryController.text.isNotEmpty || queryFocus.hasFocus,
                  size: 16,
                  reduceMotionOverride: widget.controller.reduceMotionOverride,
                ),
              ),
              const SizedBox(width: 10),
              QuillInput(
                key: const ValueKey<String>('shortcuts_overlay_search'),
                controller: queryController,
                focusNode: queryFocus,
                placeholder: placeholder,
                semanticsLabel: placeholder,
                maxLines: 1,
                submitOnEnter: false,
                frameless: true,
                showFocusBorder: false,
                onChanged: (q) => setState(() {
                  _query = q;
                  selectedIndex = 0;
                }),
                onSubmitted: () {
                  final filtered = _filterEntries(l10n);
                  if (filtered.isEmpty) return;
                  final clamped = selectedIndex.clamp(0, filtered.length - 1);
                  _activateEntry(filtered[clamped]);
                },
              ).exp,
              ValueListenableBuilder<TextEditingValue>(
                valueListenable: queryController,
                builder: (_, val, _) => val.text.isEmpty
                    ? const SizedBox.shrink()
                    : BistreIconButton(
                        key: const ValueKey<String>('shortcuts_overlay_clear'),
                        iconBuilder: (c) => SearchClearGlyph(color: c),
                        dimension: 26,
                        semanticsLabel: l10n.t(L10nKey.settingsClearSearch),
                        onPressed: _clearQuery,
                      ),
              ),
              const SizedBox(width: 8),
              InkText.caption(
                counter,
                key: const ValueKey<String>('shortcuts_overlay_count'),
                color: theme.inkMuted,
                tabularFigures: true,
                textDirection: TextDirection.ltr,
                singleLine: true,
              ),
            ], max: true),
          ),
        ),
      ),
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
    final filteredCounts = _sectionCounts(entries);
    return ScrollEdgeFade.singleChild(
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
            ),
        ]),
      ),
    );
  }

  Widget _buildFooter(BistreThemeData theme) => ColoredBox(
    color: theme.reducedEffects
        ? theme.bgSurface
        : theme.recessedSurfaceOn(
            theme.bgElevated,
            lightDepth: 0.035,
            darkDepth: 0.22,
          ),
    child: BistreSpacing.xy(16, 8).pad(
      bistreRow(
        [
          BistreKeycapGroup(
            combo: '↑+↓',
            reduceMotionOverride: widget.controller.reduceMotionOverride,
          ),
          BistreKeycapGroup(
            combo: 'Tab',
            reduceMotionOverride: widget.controller.reduceMotionOverride,
          ),
          BistreKeycapGroup(
            combo: 'Enter',
            reduceMotionOverride: widget.controller.reduceMotionOverride,
          ),
          const Spacer(),
          BistreKeycapGroup(
            combo: 'Esc',
            reduceMotionOverride: widget.controller.reduceMotionOverride,
          ),
        ],
        spacing: 8,
        max: true,
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final all = _ensureDirectory(l10n);
    final counts = _sectionCounts(all);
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
    final maxWidth = useTwoPane ? 780.0 : math.min(540.0, size.width - 24);
    final maxHeight = math.min(
      useTwoPane ? 560.0 : size.height * 0.84,
      size.height - 40,
    );

    final mainColumn = ColoredBox(
      color: theme.bgElevated,
      child: bistreColumn([
        _buildSearchBand(
          theme,
          l10n,
          activeIndex: clampedIndex,
          matchedCount: entries.length,
          totalCount: all.length,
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

    return FolioModalBackdrop(
      onDismiss: widget.controller.closeShortcutsOverlay,
      visible: widget.visible,
      onExitComplete: widget.onExitComplete,
      reduceMotionOverride: widget.controller.reduceMotionOverride,
      child: EdgeInsetsDirectional.all(useTwoPane ? 16 : 12).pad(
        Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onKeyEvent: _onOverlayKey,
          child: bistrePanel(
            null,
            radius: BistreRadius.sheet,
            boxShadow: paletteElevatedShadows(theme),
            child: ClipRRect(
              borderRadius: BistreRadius.sheet,
              child: FolioSurface(
                key: const ValueKey<String>('shortcuts_overlay_sheet'),
                tone: FolioTone.elevated,
                padding: EdgeInsetsDirectional.zero,
                borderRadius: BistreRadius.r16,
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
                    _buildFooter(theme),
                  ],
                ], max: true),
              ),
            ),
          ).constrain(maxWidth: maxWidth, maxHeight: maxHeight),
        ),
      ),
    );
  }
}
