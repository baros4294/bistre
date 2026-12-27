import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../bridge/action_stream.dart' show parseActionTrigger;
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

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

/// Vertical, keyboard-navigable (`↑`/`↓`/`Enter`/`Tab`/`Esc`) menu shown directly above
/// the composer when typing `@` mentions or `/` slash commands.
class ComposerTriggerMenu extends StatefulWidget {
  const ComposerTriggerMenu({
    super.key,
    required this.title,
    required this.items,
    required this.selectedIndex,
    required this.onSelect,
    required this.onHoverIndex,
    this.reduceMotionOverride = false,
  });

  final String title;
  final List<ComposerTriggerItem> items;
  final int selectedIndex;
  final ValueChanged<ComposerTriggerItem> onSelect;
  final ValueChanged<int> onHoverIndex;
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
    final height = MediaQuery.sizeOf(context).height;
    final insetB = MediaQuery.viewInsetsOf(context).bottom;
    final padV = MediaQuery.paddingOf(context).vertical;
    final scale = math.max(1.0, textScaleOf(context));
    final availH = math.max(0.0, height - insetB - padV) * 0.44;
    final rowH = 33.0 * scale + 15.5;
    final chromeH = 64.0 * scale;
    final availListH = math.max(rowH + 12.0, availH - chromeH);
    final visibleRows = (math.max(0.0, availListH - 12.0) / rowH).floor().clamp(
      2,
      5,
    );
    final listMaxH = visibleRows * rowH + 8.0;
    final navHint =
        context
            .dependOnInheritedWidgetOfExactType<BistreLocalizations>()
            ?.notifier
            ?.t(L10nKey.composerTriggerNavHint) ??
        'Up/Down navigate · Enter select · Esc close';

    return FolioFadeSlide(
      beginOffset: const Offset(0, 0.05),
      reduceMotionOverride: widget.reduceMotionOverride,
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BistreRadius.surface,
          boxShadow: folioFloatingShadows(theme),
        ),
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
                child: BistreSpacing.steb(
                  14,
                  8,
                  14,
                  7,
                ).pad(InkText.caption(widget.title, color: theme.accentBrass)),
              ),
              const FolioDivider(),
              BistreListboxLiveAnnouncement(
                announcement: items[safeIdx].semanticLabel,
              ),
              ScrollEdgeFade(
                fadeColor: theme.bgElevated,
                child: ListView.builder(
                  controller: _scrollCtrl,
                  shrinkWrap: items.length <= visibleRows,
                  padding: BistreSpacing.xy(0, 4),
                  itemCount: items.length,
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
}) {
  final hcRule = BorderSide(color: theme.borderControl);
  return BistreInteractive(
    onTap: onTap,
    selected: selected,
    semanticsLabel: item.semanticLabel,
    onHoverChanged: (inside) {
      if (inside) onHover();
    },
    builder: (_, hovered, _) => DecoratedBox(
      decoration: BoxDecoration(
        color: selected
            ? BistreHsv.blendOver(
                theme.accentBrass.withValues(alpha: theme.isDark ? 0.14 : 0.08),
                theme.bgElevated,
              )
            : (hovered ? theme.hoverTint : null),
        border: selected
            ? BorderDirectional(
                start: BorderSide(
                  color: theme.accentBrass,
                  width: kRubricMarkWidth,
                ),
                top: theme.reducedEffects ? hcRule : BorderSide.none,
                bottom: theme.reducedEffects ? hcRule : BorderSide.none,
              )
            : null,
      ),
      child: BistreSpacing.steb(selected ? 11.5 : 14, 8, 14, 8).pad(
        bistreRow([
          item.icon.glyph(
            14,
            selected ? theme.accentBrass : theme.inkSecondary,
          ),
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
            bistrePanel(
              theme.bgSurface,
              radius: BistreRadius.chip,
              border: theme.reducedEffects ? theme.borderControl : null,
              padding: BistreSpacing.xy(6, 2),
              child: InkText.caption(item.badge!, color: theme.inkSecondary),
            ),
          ],
        ], max: true),
      ),
    ),
  );
}
