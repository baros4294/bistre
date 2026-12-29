import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/layout/fuzzy_search.dart'
    show buildFuzzyHighlightedLabel;
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart'
    show isCompactHeight, isPhoneWidth, paletteElevatedShadows, textScaleOf;
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../model_picker/model_picker_metadata.dart' show buildMatchCountReadout;
import 'composer_trigger_model.dart';

export 'composer_trigger_model.dart'
    show ComposerTriggerItem, parseComposerTrigger, replaceComposerMentionToken;

/// Vertical, virtualized, keyboard-navigable (`ArrowUp`/`ArrowDown`/`Home`/`End`/`Enter`/`Tab`/`Esc`)
/// menu shown directly above the composer when typing `@` mentions or `/` slash commands.
class ComposerTriggerMenu extends StatefulWidget {
  const ComposerTriggerMenu({
    super.key,
    required this.title,
    required this.items,
    required this.selectedIndex,
    required this.onSelect,
    required this.onHoverIndex,
    this.totalCount,
    this.query = '',
    this.reduceMotionOverride = false,
  });

  final String title;
  final List<ComposerTriggerItem> items;
  final int selectedIndex;
  final ValueChanged<ComposerTriggerItem> onSelect;
  final ValueChanged<int> onHoverIndex;
  final int? totalCount;
  final String query;
  final bool reduceMotionOverride;

  @override
  State<ComposerTriggerMenu> createState() => _ComposerTriggerMenuState();
}

class _ComposerTriggerMenuState extends State<ComposerTriggerMenu> {
  final ScrollController _scrollCtrl = ScrollController();
  late List<TriggerListEntry> _entries = buildTriggerEntries(
    widget.items,
    menuTitle: widget.title,
  );

  @override
  void didUpdateWidget(covariant ComposerTriggerMenu oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.items, widget.items) ||
        oldWidget.title != widget.title) {
      _entries = buildTriggerEntries(widget.items, menuTitle: widget.title);
    }
    if (oldWidget.selectedIndex != widget.selectedIndex ||
        oldWidget.items.length != widget.items.length) {
      final flatIndex = flatIndexForTriggerItem(_entries, widget.selectedIndex);
      BistreListboxScroll.revealScrollIndex(
        context,
        _scrollCtrl,
        index: flatIndex,
        itemCount: _entries.length,
        reduceMotionOverride: widget.reduceMotionOverride,
      );
    }
  }

  @override
  void dispose() {
    _scrollCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final items = widget.items;
    if (items.isEmpty) return const SizedBox.shrink();

    final safeIdx = widget.selectedIndex.clamp(0, items.length - 1);
    final total = math.max(items.length, widget.totalCount ?? items.length);
    final filtered = widget.query.trim().isNotEmpty || total != items.length;
    final phone = isPhoneWidth(context);
    final metrics = computeTriggerMenuMetrics(
      viewportHeight: MediaQuery.sizeOf(context).height,
      viewInsetBottom: MediaQuery.viewInsetsOf(context).bottom,
      verticalPadding: MediaQuery.paddingOf(context).vertical,
      textScale: textScaleOf(context),
      phone: phone,
      compactHeight: isCompactHeight(context),
    );
    final navHint =
        context
            .dependOnInheritedWidgetOfExactType<BistreLocalizations>()
            ?.notifier
            ?.t(L10nKey.composerTriggerNavHint) ??
        'Up/Down navigate · Enter select · Esc close';
    Color recessed(double l, double d) => theme.reducedEffects
        ? theme.bgSurface
        : theme.recessedSurfaceOn(
            theme.bgElevated,
            lightDepth: l,
            darkDepth: d,
          );
    final recessedHeader = recessed(0.04, 0.24);
    final recessedFooter = recessed(0.035, 0.22);
    final reducedMotion = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );

    return FolioFadeSlide(
      beginOffset: const Offset(0, 0.04),
      reduceMotionOverride: widget.reduceMotionOverride,
      child: bistrePanel(
        null,
        radius: BistreRadius.surface,
        boxShadow: paletteElevatedShadows(theme),
        child: ClipRRect(
          borderRadius: BistreRadius.surface,
          child: bistrePanel(
            theme.bgElevated,
            radius: BistreRadius.surface,
            border: theme.reducedEffects
                ? theme.borderControl
                : theme.borderHairline,
            child: bistreColumn([
              ColoredBox(
                key: const ValueKey<String>('composer_trigger_header_well'),
                color: recessedHeader,
                child: BistreSpacing.steb(14, 8, 14, 7).pad(
                  bistreRow(
                    [
                      InkText(
                        widget.title,
                        role: InkTextRole.sectionEyebrow,
                        color: theme.inkMuted,
                        isHeader: true,
                        singleLine: true,
                      ).exp,
                      KeyedSubtree(
                        key: const Key('composer_trigger_match_count'),
                        child: buildMatchCountReadout(
                          theme,
                          matched: items.length,
                          total: total,
                          filtered: filtered,
                        ),
                      ),
                    ],
                    spacing: 8,
                    max: true,
                  ),
                ),
              ),
              const FolioDivider(),
              BistreListboxLiveAnnouncement(
                announcement: items[safeIdx].semanticLabel,
              ),
              ScrollEdgeFade(
                fadeColor: theme.bgElevated,
                child: ListView.builder(
                  key: const Key('composer_trigger_list'),
                  controller: _scrollCtrl,
                  shrinkWrap: _entries.length <= metrics.visibleRows,
                  padding: EdgeInsetsDirectional.zero,
                  itemCount: _entries.length,
                  itemBuilder: (_, index) => switch (_entries[index]) {
                    final TriggerGroupHeaderEntry e => _triggerGroupHeader(
                      theme,
                      e,
                    ),
                    final TriggerRowEntry e => _triggerRow(
                      context,
                      theme,
                      e,
                      query: widget.query,
                      selected: e.itemIndex == safeIdx,
                      phone: phone,
                      reducedMotion: reducedMotion,
                      onHover: () => widget.onHoverIndex(e.itemIndex),
                      onTap: () => widget.onSelect(e.item),
                    ),
                  },
                ),
              ).constrain(maxHeight: metrics.listMaxHeight).flexible,
              if (metrics.showKeyFooter) const FolioDivider(),
              Semantics(
                key: const Key('composer_trigger_nav_hint'),
                container: true,
                label: navHint,
                excludeSemantics: true,
                child: metrics.showKeyFooter
                    ? ColoredBox(
                        color: recessedFooter,
                        child: BistreSpacing.steb(12, 7, 12, 7).pad(
                          bistreRow(
                            [
                              buildPaletteKeycaps(theme, '↑+↓'),
                              buildPaletteKeycaps(theme, 'Tab'),
                              buildPaletteKeycaps(theme, 'Enter'),
                              const Spacer(),
                              buildPaletteKeycaps(theme, 'Esc'),
                            ],
                            spacing: 8,
                            max: true,
                          ),
                        ),
                      )
                    : const SizedBox.shrink(),
              ),
            ]),
          ),
        ),
      ),
    );
  }
}

Widget _triggerGroupHeader(
  BistreThemeData theme,
  TriggerGroupHeaderEntry entry,
) => bistreColumn([
  if (entry.showTopDivider) const FolioDivider(),
  BistreSpacing.steb(14, 7, 14, 4).pad(
    bistreRow(
      [
        InkText(
          entry.title,
          role: InkTextRole.sectionEyebrow,
          color: theme.inkMuted,
          isHeader: true,
          singleLine: true,
        ).exp,
        Directionality(
          textDirection: TextDirection.ltr,
          child: InkText.caption(
            '${entry.count}',
            color: theme.inkMuted,
            tabularFigures: true,
            singleLine: true,
          ),
        ),
      ],
      spacing: 8,
      max: true,
    ),
  ),
]);

Widget _triggerRow(
  BuildContext context,
  BistreThemeData theme,
  TriggerRowEntry entry, {
  required String query,
  required bool selected,
  required bool phone,
  required bool reducedMotion,
  required VoidCallback onHover,
  required VoidCallback onTap,
}) {
  final item = entry.item;
  final hairline = theme.reducedEffects
      ? theme.borderControl
      : theme.borderHairline;
  final selectedFill = theme.reducedEffects ? theme.hoverTint : theme.bgSurface;
  final hasDesc = item.description.isNotEmpty;
  final row = BistreInteractive(
    onTap: onTap,
    selected: selected,
    focusBorderRadius: 6,
    semanticsLabel: item.semanticLabel,
    onHoverChanged: (inside) {
      if (inside) onHover();
    },
    builder: (_, hovered, focused) {
      final box = BoxDecoration(
        color: selected
            ? selectedFill
            : (hovered || focused ? theme.hoverTint : null),
        borderRadius: BistreRadius.control,
        border: Border.all(
          color: selected ? hairline : const Color(0x00000000),
        ),
      );
      final body = BistreSpacing.xy(12, 8)
          .pad(
            bistreRow(
              [
                Padding(
                  padding: EdgeInsetsDirectional.only(top: hasDesc ? 2 : 0),
                  child: item.icon.glyph(
                    14,
                    selected ? theme.accentWax : theme.inkSecondary,
                  ),
                ),
                bistreColumn([
                  buildFuzzyHighlightedLabel(
                    context: context,
                    theme: theme,
                    text: item.label,
                    query: query,
                    isSelected: selected,
                    textDirection: item.labelDirection,
                  ),
                  if (hasDesc)
                    InkText.caption(
                      item.description,
                      color: theme.inkMuted,
                      singleLine: true,
                      textDirection: item.descriptionDirection,
                    ),
                ], start: true).exp,
                if (item.badge case final badge? when badge.isNotEmpty)
                  Flexible(
                    flex: 0,
                    child: Padding(
                      padding: EdgeInsetsDirectional.only(top: hasDesc ? 1 : 0),
                      child: InkText.caption(
                        badge,
                        color: selected ? theme.accentWax : theme.inkMuted,
                        singleLine: true,
                      ),
                    ),
                  ),
              ],
              spacing: 10,
              max: true,
              crossAxisAlignment: hasDesc
                  ? CrossAxisAlignment.start
                  : CrossAxisAlignment.center,
            ),
          )
          .constrain(minHeight: phone ? 48.0 : 0.0);
      final key = (selected || hovered || focused)
          ? const ValueKey<String>('composer_trigger_active_rail')
          : null;
      return BistreSpacing.xy(6, 2).pad(
        reducedMotion
            ? DecoratedBox(key: key, decoration: box, child: body)
            : EaseDecoration(key: key, decoration: box, child: body),
      );
    },
  );
  return bistreColumn([
    if (entry.showTopDivider) const FolioDivider(),
    phone ? AdaptiveTapTarget(child: row) : row,
  ]);
}
