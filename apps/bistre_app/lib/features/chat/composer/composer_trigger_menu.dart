import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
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
class ComposerTriggerMenu extends StatelessWidget {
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
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    if (items.isEmpty) return const SizedBox.shrink();

    final height = MediaQuery.sizeOf(context).height;
    final insetB = MediaQuery.viewInsetsOf(context).bottom;
    final padV = MediaQuery.paddingOf(context).vertical;
    final maxH = math.min(272.0, math.max(0.0, height - insetB - padV) * 0.38);
    Widget buildRow(int index) {
      final item = items[index];
      return _TriggerRow(
        item: item,
        selected: index == selectedIndex,
        onHover: () => onHoverIndex(index),
        onTap: () => onSelect(item),
      );
    }

    return FolioFadeSlide(
      beginOffset: const Offset(0, 0.05),
      reduceMotionOverride: reduceMotionOverride,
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
                  title,
                  role: InkTextRole.captionMeta,
                  color: theme.accentBrass,
                ),
              ),
              const FolioDivider(),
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
                                buildRow(i),
                            ],
                          ),
                        )
                      : ListView.builder(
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
