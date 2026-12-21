import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';

/// One selectable entry in the vertical `@` mention or `/` slash command menu.
@immutable
class ComposerTriggerItem {
  const ComposerTriggerItem({
    required this.token,
    required this.label,
    required this.description,
    required this.icon,
    this.badge,
  });

  final String token;
  final String label;
  final String description;
  final BistreUiIcon icon;
  final String? badge;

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
    final maxH = math.min(272.0, math.max(0.0, height - insetB - padV) * 0.38);

    return FolioFadeSlide(
      beginOffset: const Offset(0, 0.05),
      reduceMotionOverride: widget.reduceMotionOverride,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: theme.bgElevated,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(15)),
        ),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxH),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(14, 8, 14, 6),
                child: InkText(
                  widget.title,
                  role: InkTextRole.captionMeta,
                  color: theme.accentBrass,
                ),
              ),
              const FolioDivider(),
              BistreListboxLiveAnnouncement(
                announcement: items[safeIdx].semanticLabel,
              ),
              // A row cut at the bottom fades out: the list scrolls.
              Flexible(
                child: ScrollEdgeFade(
                  fadeColor: theme.bgElevated,
                  child: ListView.builder(
                    controller: _scrollCtrl,
                    shrinkWrap: items.length <= 6,
                    padding: const EdgeInsetsDirectional.symmetric(
                      horizontal: 6,
                      vertical: 4,
                    ),
                    itemCount: items.length,
                    itemBuilder: (_, index) {
                      final item = items[index];
                      return _TriggerRow(
                        item: item,
                        selected: index == safeIdx,
                        onHover: () => widget.onHoverIndex(index),
                        onTap: () => widget.onSelect(item),
                      );
                    },
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _TriggerRow extends StatelessWidget {
  const _TriggerRow({
    required this.item,
    required this.selected,
    required this.onHover,
    required this.onTap,
  });

  final ComposerTriggerItem item;
  final bool selected;
  final VoidCallback onHover;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return BistreInteractive(
      onTap: onTap,
      selected: selected,
      semanticsLabel: item.semanticLabel,
      onHoverChanged: (inside) {
        if (inside) onHover();
      },
      builder: (_, _, _) => DecoratedBox(
        decoration: BoxDecoration(
          color: selected ? theme.hoverTint : null,
          borderRadius: BistreRadius.control,
        ),
        child: Padding(
          padding: const EdgeInsetsDirectional.symmetric(
            horizontal: 10,
            vertical: 7,
          ),
          child: Row(
            children: [
              BistreIcon(
                item.icon,
                size: 14,
                color: selected ? theme.accentBrass : theme.inkSecondary,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    InkText(
                      item.label,
                      role: InkTextRole.labelStrong,
                      color: selected ? theme.accentBrass : theme.inkPrimary,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    if (item.description.isNotEmpty)
                      InkText(
                        item.description,
                        role: InkTextRole.captionMeta,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                  ],
                ),
              ),
              if (item.badge != null && item.badge!.isNotEmpty) ...[
                const SizedBox(width: 8),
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
                    child: InkText(
                      item.badge!,
                      role: InkTextRole.captionMeta,
                      color: theme.inkSecondary,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
