import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';

final RegExp _atMentionPattern = RegExp(r'(?:^|\s)@([a-zA-Z0-9._/-]*)$');

/// Extracts an active `/` slash command or `@` mention trigger and query from composer text.
(String, String) parseComposerTrigger(String text) {
  final trimmedStart = text.trimLeft();
  if (trimmedStart.startsWith('/') && !trimmedStart.contains(' ')) {
    return ('/', trimmedStart.substring(1));
  }
  final match = _atMentionPattern.firstMatch(text);
  return match != null ? ('@', match.group(1) ?? '') : ('', '');
}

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

  final String token, label, description;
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
        decoration: bistreBox(
          color: theme.bgElevated,
          radius: const BorderRadius.vertical(top: Radius.circular(15)),
        ),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxH),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              BistreSpacing.steb(
                14,
                8,
                14,
                6,
              ).pad(InkText.caption(widget.title, color: theme.accentBrass)),
              const FolioDivider(),
              BistreListboxLiveAnnouncement(
                announcement: items[safeIdx].semanticLabel,
              ),
              // A row cut at the bottom fades out: the list scrolls.
              ScrollEdgeFade(
                fadeColor: theme.bgElevated,
                child: ListView.builder(
                  controller: _scrollCtrl,
                  shrinkWrap: items.length <= 6,
                  padding: BistreSpacing.xy(6, 4),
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
              ).flexible,
            ],
          ),
        ),
      ),
    );
  }
}

final RegExp _kAtTriggerRe = RegExp(r'(?:^|\s)@([a-zA-Z0-9._/-]*)$');

/// Extracts an active leading `/` or trailing `@` trigger prefix and query from composer text.
(String prefix, String query) parseComposerTrigger(String text) {
  final trimmedStart = text.trimLeft();
  if (trimmedStart.startsWith('/') && !trimmedStart.contains(' ')) {
    return ('/', trimmedStart.substring(1));
  }
  final match = _kAtTriggerRe.firstMatch(text);
  if (match != null) return ('@', match.group(1) ?? '');
  return ('', '');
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
  builder: (_, _, _) => bistrePanel(
    selected ? theme.hoverTint : null,
    radius: BistreRadius.control,
    child: BistreSpacing.xy(10, 7).pad(
      Row(
        children: [
          item.icon.glyph(
            14,
            selected ? theme.accentBrass : theme.inkSecondary,
          ),
          const SizedBox(width: 10),
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              InkText.label(
                item.label,
                color: selected ? theme.accentBrass : theme.inkPrimary,
                singleLine: true,
              ),
              if (item.description.isNotEmpty)
                InkText.caption(item.description, singleLine: true),
            ],
          ).exp,
          if (item.badge != null && item.badge!.isNotEmpty) ...[
            const SizedBox(width: 8),
            bistrePanel(
              theme.bgSurface,
              radius: BistreRadius.chip,
              border: theme.borderHairline,
              child: BistreSpacing.xy(
                6,
                2,
              ).pad(InkText.caption(item.badge!, color: theme.inkSecondary)),
            ),
          ],
        ],
      ),
    ),
  ),
);
