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
  final Map<int, GlobalKey> _itemKeys = <int, GlobalKey>{};

  @override
  void didUpdateWidget(covariant ComposerTriggerMenu oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.selectedIndex != widget.selectedIndex ||
        oldWidget.items.length != widget.items.length) {
      _revealSelected();
    }
  }

  @override
  void dispose() {
    _scrollCtrl.dispose();
    super.dispose();
  }

  void _revealSelected() {
    final count = widget.items.length;
    if (count <= 0) return;
    final safeIdx = widget.selectedIndex.clamp(0, count - 1);
    if (count <= 6) {
      BistreListboxScroll.revealKeyedItem(
        context,
        _itemKeys[safeIdx],
        reduceMotionOverride: widget.reduceMotionOverride,
      );
    } else {
      BistreListboxScroll.revealScrollIndex(
        context,
        _scrollCtrl,
        index: safeIdx,
        itemCount: count,
        reduceMotionOverride: widget.reduceMotionOverride,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final items = widget.items;
    if (items.isEmpty) return const SizedBox.shrink();

    final safeIdx = widget.selectedIndex.clamp(0, items.length - 1);
    final activeItem = items[safeIdx];
    final activeAnnouncement = activeItem.description.isEmpty
        ? activeItem.label
        : '${activeItem.label} ${activeItem.description}';
    final mq = MediaQuery.of(context);
    final avail = math.max(
      0.0,
      mq.size.height - mq.viewInsets.bottom - mq.padding.vertical,
    );
    final maxH = math.min(272.0, avail * 0.38);
    Widget buildRow(int index, {Key? key}) {
      final item = items[index];
      return _TriggerRow(
        key: key,
        item: item,
        selected: index == safeIdx,
        onHover: () => widget.onHoverIndex(index),
        onTap: () => widget.onSelect(item),
      );
    }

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
              BistreListboxLiveAnnouncement(announcement: activeAnnouncement),
              // A row cut at the bottom fades out: the list scrolls.
              Flexible(
                child: ScrollEdgeFade(
                  fadeColor: theme.bgElevated,
                  child: items.length <= 6
                      ? SingleChildScrollView(
                          padding: const EdgeInsetsDirectional.symmetric(
                            horizontal: 6,
                            vertical: 4,
                          ),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              for (var i = 0; i < items.length; i++)
                                buildRow(
                                  i,
                                  key: _itemKeys.putIfAbsent(i, GlobalKey.new),
                                ),
                            ],
                          ),
                        )
                      : ListView.builder(
                          controller: _scrollCtrl,
                          padding: const EdgeInsetsDirectional.symmetric(
                            horizontal: 6,
                            vertical: 4,
                          ),
                          itemCount: items.length,
                          itemBuilder: (_, index) => buildRow(index),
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
    super.key,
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
    final semanticName = item.description.isEmpty
        ? item.label
        : '${item.label} ${item.description}';
    return BistreInteractive(
      onTap: onTap,
      selected: selected,
      semanticsLabel: semanticName,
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
