import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../bridge/action_stream.dart' show parseActionTrigger;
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

/// Extracts the active `/` slash or `@` mention trigger prefix and query from composer [text]
/// via the single Rust trigger-prefix router (`bistre_protocol::parse_action_trigger`).
(String prefix, String query) parseComposerTrigger(String text) {
  final route = parseActionTrigger(text);
  return route.prefix.isEmpty ? ('', '') : (route.prefix, route.query);
}

/// Replaces the trailing `@mention` token in [text] with [replacement].
String replaceComposerMentionToken(String text, String replacement) =>
    text.replaceFirst(RegExp(r'@[a-zA-Z0-9._/:-]*$'), replacement);

/// One selectable entry in the vertical `@` mention or `/` slash command menu.
@immutable
class ComposerTriggerItem {
  const ComposerTriggerItem({
    required this.token,
    required this.label,
    required this.description,
    required this.icon,
    this.badge,
    this.group,
    this.labelDirection = TextDirection.ltr,
    this.descriptionDirection,
  });

  final String token, label, description;
  final BistreUiIcon icon;
  final String? badge, group;
  final TextDirection? labelDirection, descriptionDirection;

  String get semanticLabel =>
      description.isEmpty ? label : '$label $description';
}

sealed class _TriggerListEntry {
  const _TriggerListEntry();
}

final class _TriggerGroupHeaderEntry extends _TriggerListEntry {
  const _TriggerGroupHeaderEntry({
    required this.title,
    required this.count,
    required this.showTopDivider,
  });

  final String title;
  final int count;
  final bool showTopDivider;
}

final class _TriggerRowEntry extends _TriggerListEntry {
  const _TriggerRowEntry({
    required this.item,
    required this.itemIndex,
    required this.showTopDivider,
  });

  final ComposerTriggerItem item;
  final int itemIndex;
  final bool showTopDivider;
}

List<_TriggerListEntry> _buildTriggerEntries(
  List<ComposerTriggerItem> items, {
  required String menuTitle,
}) {
  final hasGroups = items.any((item) => (item.group ?? '').trim().isNotEmpty);
  if (!hasGroups) {
    return <_TriggerListEntry>[
      for (var i = 0; i < items.length; i++)
        _TriggerRowEntry(item: items[i], itemIndex: i, showTopDivider: i > 0),
    ];
  }
  final out = <_TriggerListEntry>[];
  final cleanTitle = menuTitle.trim();
  var i = 0;
  while (i < items.length) {
    final grp = (items[i].group ?? '').trim();
    var j = i + 1;
    while (j < items.length && (items[j].group ?? '').trim() == grp) {
      j++;
    }
    final emitHeader = grp.isNotEmpty && !(out.isEmpty && grp == cleanTitle);
    if (emitHeader) {
      out.add(
        _TriggerGroupHeaderEntry(
          title: grp,
          count: j - i,
          showTopDivider: out.isNotEmpty,
        ),
      );
    }
    for (var k = i; k < j; k++) {
      out.add(
        _TriggerRowEntry(
          item: items[k],
          itemIndex: k,
          showTopDivider: k > i || (!emitHeader && out.isNotEmpty),
        ),
      );
    }
    i = j;
  }
  return out;
}

int _flatIndexForItem(List<_TriggerListEntry> entries, int itemIndex) {
  for (var i = 0; i < entries.length; i++) {
    final e = entries[i];
    if (e is _TriggerRowEntry && e.itemIndex == itemIndex) return i;
  }
  return 0;
}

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

  @override
  void didUpdateWidget(covariant ComposerTriggerMenu oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.selectedIndex != widget.selectedIndex ||
        oldWidget.items.length != widget.items.length) {
      final entries = _buildTriggerEntries(
        widget.items,
        menuTitle: widget.title,
      );
      final flatIndex = _flatIndexForItem(entries, widget.selectedIndex);
      BistreListboxScroll.revealScrollIndex(
        context,
        _scrollCtrl,
        index: flatIndex,
        itemCount: entries.length,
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

    final entries = _buildTriggerEntries(items, menuTitle: widget.title);
    final safeIdx = widget.selectedIndex.clamp(0, items.length - 1);
    final total = math.max(items.length, widget.totalCount ?? items.length);
    final filtered = widget.query.trim().isNotEmpty || total != items.length;
    final height = MediaQuery.sizeOf(context).height;
    final insetB = MediaQuery.viewInsetsOf(context).bottom;
    final padV = MediaQuery.paddingOf(context).vertical;
    final scale = math.max(1.0, textScaleOf(context));
    final phone = isPhoneWidth(context);
    final showKeyFooter = !phone && !isCompactHeight(context) && scale < 1.5;
    final availH = math.max(0.0, height - insetB - padV) * 0.44;
    final rowH = (phone ? 48.0 : 34.0) * scale + 12.0;
    final chromeH = (showKeyFooter ? 64.0 : 34.0) * scale;
    final availListH = math.max(rowH + 8.0, availH - chromeH);
    final visibleRows = (math.max(0.0, availListH - 8.0) / rowH).floor().clamp(
      2,
      6,
    );
    final listMaxH = visibleRows * rowH;
    final navHint =
        context
            .dependOnInheritedWidgetOfExactType<BistreLocalizations>()
            ?.notifier
            ?.t(L10nKey.composerTriggerNavHint) ??
        'Up/Down navigate · Enter select · Esc close';
    final recessedHeader = theme.reducedEffects
        ? theme.bgSurface
        : theme.recessedSurfaceOn(
            theme.bgElevated,
            lightDepth: 0.04,
            darkDepth: 0.24,
          );
    final recessedFooter = theme.reducedEffects
        ? theme.bgSurface
        : theme.recessedSurfaceOn(
            theme.bgElevated,
            lightDepth: 0.035,
            darkDepth: 0.22,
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
                  shrinkWrap: entries.length <= visibleRows,
                  padding: EdgeInsetsDirectional.zero,
                  itemCount: entries.length,
                  itemBuilder: (_, index) => switch (entries[index]) {
                    _TriggerGroupHeaderEntry(
                      :final title,
                      :final count,
                      :final showTopDivider,
                    ) =>
                      _triggerGroupHeader(
                        theme,
                        title: title,
                        count: count,
                        showTopDivider: showTopDivider,
                      ),
                    _TriggerRowEntry(
                      :final item,
                      :final itemIndex,
                      :final showTopDivider,
                    ) =>
                      _triggerRow(
                        context,
                        theme,
                        item,
                        query: widget.query,
                        selected: itemIndex == safeIdx,
                        phone: phone,
                        showTopDivider: showTopDivider,
                        reduceMotionOverride: widget.reduceMotionOverride,
                        onHover: () => widget.onHoverIndex(itemIndex),
                        onTap: () => widget.onSelect(item),
                      ),
                  },
                ),
              ).constrain(maxHeight: listMaxH).flexible,
              if (showKeyFooter) const FolioDivider(),
              Semantics(
                key: const Key('composer_trigger_nav_hint'),
                container: true,
                label: navHint,
                excludeSemantics: true,
                child: showKeyFooter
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
  BistreThemeData theme, {
  required String title,
  required int count,
  required bool showTopDivider,
}) => bistreColumn([
  if (showTopDivider) const FolioDivider(),
  BistreSpacing.steb(14, 7, 14, 4).pad(
    bistreRow(
      [
        InkText(
          title,
          role: InkTextRole.sectionEyebrow,
          color: theme.inkMuted,
          isHeader: true,
          singleLine: true,
        ).exp,
        Directionality(
          textDirection: TextDirection.ltr,
          child: InkText.caption(
            '$count',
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
  ComposerTriggerItem item, {
  required String query,
  required bool selected,
  required bool phone,
  required bool showTopDivider,
  required bool reduceMotionOverride,
  required VoidCallback onHover,
  required VoidCallback onTap,
}) {
  final selectedFill = theme.reducedEffects
      ? theme.hoverTint
      : theme.accentBrass.withValues(alpha: theme.isDark ? 0.14 : 0.08);
  final row = BistreInteractive(
    onTap: onTap,
    selected: selected,
    focusBorderRadius: BistreRadius.r6,
    semanticsLabel: item.semanticLabel,
    onHoverChanged: (inside) {
      if (inside) onHover();
    },
    builder: (_, hovered, focused) {
      final showActive = selected || hovered || focused;
      final fill = selected
          ? selectedFill
          : (hovered || focused ? theme.hoverTint : null);
      final rowBox = BoxDecoration(
        color: fill,
        borderRadius: BistreRadius.chip,
        border: selected
            ? Border.all(
                color: theme.reducedEffects
                    ? theme.borderControl
                    : theme.borderHairline,
              )
            : null,
      );
      final rowBody = BistreSpacing.steb(11.5, 8, 14, 8)
          .pad(
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsetsDirectional.only(top: 2),
                  child: item.icon.glyph(
                    14,
                    selected ? theme.accentWax : theme.inkSecondary,
                  ),
                ),
                const SizedBox(width: 10),
                bistreColumn([
                  buildFuzzyHighlightedLabel(
                    context: context,
                    theme: theme,
                    text: item.label,
                    query: query,
                    isSelected: selected,
                    textDirection: item.labelDirection,
                  ),
                  if (item.description.isNotEmpty)
                    InkText.caption(
                      item.description,
                      color: theme.inkMuted,
                      singleLine: true,
                      textDirection: item.descriptionDirection,
                    ),
                ], start: true).exp,
                if (item.badge != null && item.badge!.isNotEmpty) ...[
                  const SizedBox(width: 8),
                  Padding(
                    padding: const EdgeInsetsDirectional.only(top: 1),
                    child: InkText.caption(
                      item.badge!,
                      color: selected ? theme.accentWax : theme.inkMuted,
                      singleLine: true,
                    ),
                  ),
                ],
              ],
            ),
          )
          .constrain(minHeight: phone ? 48.0 : 0.0);
      return reduceMotionOverride
          ? DecoratedBox(
              key: showActive
                  ? const ValueKey<String>('composer_trigger_active_rail')
                  : null,
              decoration: rowBox,
              child: rowBody,
            )
          : EaseDecoration(
              key: showActive
                  ? const ValueKey<String>('composer_trigger_active_rail')
                  : null,
              decoration: rowBox,
              child: rowBody,
            );
    },
  );
  return bistreColumn([
    if (showTopDivider) const FolioDivider(),
    phone ? AdaptiveTapTarget(child: row) : row,
  ]);
}
