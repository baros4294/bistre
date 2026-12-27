import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../bridge/action_stream.dart' show parseActionTrigger;
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart' show textScaleOf;
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/chrome/model_picker_metadata.dart'
    show buildMatchCountReadout, editorialActiveRailDecoration;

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
    this.labelDirection = TextDirection.ltr,
    this.descriptionDirection,
  });

  final String token, label, description;
  final BistreUiIcon icon;
  final String? badge;
  final TextDirection? labelDirection, descriptionDirection;

  String get semanticLabel =>
      description.isEmpty ? label : '$label $description';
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
      BistreListboxScroll.revealScrollIndex(
        context,
        _scrollCtrl,
        index: widget.selectedIndex,
        itemCount: widget.items.length,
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
    final height = MediaQuery.sizeOf(context).height;
    final insetB = MediaQuery.viewInsetsOf(context).bottom;
    final padV = MediaQuery.paddingOf(context).vertical;
    final scale = math.max(1.0, textScaleOf(context));
    final availH = math.max(0.0, height - insetB - padV) * 0.44;
    final rowH = 34.0 * scale + 15.0;
    final chromeH = 64.0 * scale;
    final availListH = math.max(rowH + 12.0, availH - chromeH);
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

    return FolioFadeSlide(
      beginOffset: const Offset(0, 0.04),
      reduceMotionOverride: widget.reduceMotionOverride,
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
              color: theme.bgSurface.withValues(
                alpha: theme.isDark ? 0.55 : 0.65,
              ),
              child: BistreSpacing.steb(14, 8, 14, 7).pad(
                bistreRow(
                  [
                    InkText.caption(
                      widget.title,
                      color: theme.accentBrass,
                      fontWeight: FontWeight.w600,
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
              child: ListView.separated(
                key: const Key('composer_trigger_list'),
                controller: _scrollCtrl,
                shrinkWrap: items.length <= visibleRows,
                padding: EdgeInsetsDirectional.zero,
                itemCount: items.length,
                separatorBuilder: (_, _) => const FolioDivider(),
                itemBuilder: (_, index) {
                  final item = items[index];
                  return _triggerRow(
                    theme,
                    item,
                    selected: index == safeIdx,
                    onHover: () => widget.onHoverIndex(index),
                    onTap: () => widget.onSelect(item),
                  );
                },
              ),
            ).constrain(maxHeight: listMaxH).flexible,
            const FolioDivider(),
            Semantics(
              key: const Key('composer_trigger_nav_hint'),
              container: true,
              label: navHint,
              excludeSemantics: true,
              child: BistreSpacing.steb(12, 6, 12, 7).pad(
                bistreWrap(
                  [
                    bistreRow([
                      buildPaletteKeycaps(theme, '↑+↓'),
                      buildPaletteKeycaps(theme, 'Enter'),
                    ], spacing: 10),
                    buildPaletteKeycaps(theme, 'Esc'),
                  ],
                  spacing: 10,
                  runSpacing: 4,
                  alignment: WrapAlignment.spaceBetween,
                  center: true,
                ),
              ),
            ),
          ]),
        ),
      ),
    );
  }
}

Widget _triggerRow(
  BistreThemeData theme,
  ComposerTriggerItem item, {
  required bool selected,
  required VoidCallback onHover,
  required VoidCallback onTap,
}) => BistreInteractive(
  onTap: onTap,
  selected: selected,
  semanticsLabel: item.semanticLabel,
  onHoverChanged: (inside) {
    if (inside) onHover();
  },
  builder: (_, hovered, _) => DecoratedBox(
    decoration: editorialActiveRailDecoration(
      theme,
      selected: selected,
      hovered: hovered,
    ),
    child: BistreSpacing.steb(12, 8, 14, 8).pad(
      bistreRow([
        item.icon.glyph(14, selected ? theme.accentBrass : theme.inkSecondary),
        const SizedBox(width: 10),
        bistreColumn([
          InkText.label(
            item.label,
            color: selected ? theme.accentBrass : theme.inkPrimary,
            singleLine: true,
            textDirection: item.labelDirection,
          ),
          if (item.description.isNotEmpty)
            InkText.caption(
              item.description,
              singleLine: true,
              textDirection: item.descriptionDirection,
            ),
        ], start: true).exp,
        if (item.badge != null && item.badge!.isNotEmpty) ...[
          const SizedBox(width: 8),
          InkText.caption(
            item.badge!,
            color: selected ? theme.accentBrass : theme.inkMuted,
            singleLine: true,
          ),
        ],
      ], max: true),
    ),
  ),
);
