import 'package:flutter/widgets.dart';

import '../../design/controls/bistre_controls.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';

/// Slider row inside [ChatInspectorDrawer] supporting local preview (`onChanged`)
/// and single-shot commit (`onChangeEnd`).
class InspectorSliderRow extends StatelessWidget {
  const InspectorSliderRow({
    super.key,
    required this.label,
    required this.displayValue,
    required this.value,
    required this.min,
    required this.max,
    required this.step,
    required this.unset,
    required this.unsetLabel,
    required this.onChanged,
    this.onChangeEnd,
  });

  final String label;
  final String displayValue;
  final double value;
  final double min;
  final double max;
  final double step;
  final bool unset;
  final String unsetLabel;
  final ValueChanged<double> onChanged;
  final ValueChanged<double>? onChangeEnd;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: InkText(
                label,
                role: InkTextRole.captionMeta,
                color: theme.inkSecondary,
              ),
            ),
            InkText(
              displayValue,
              role: InkTextRole.captionMeta,
              color: theme.accentBrass,
            ),
          ],
        ),
        BistreSlider(
          value: value,
          min: min,
          max: max,
          step: step,
          semanticsLabel: label,
          unset: unset,
          valueLabel: unset ? unsetLabel : null,
          onChanged: onChanged,
          onChangeEnd: onChangeEnd,
        ),
      ],
    );
  }
}

/// Compact selectable list for per-chat project / provider overrides.
class InspectorOverrideChoiceList<T> extends StatelessWidget {
  const InspectorOverrideChoiceList({
    super.key,
    required this.items,
    required this.idOf,
    required this.labelOf,
    required this.selectedId,
    required this.noneLabel,
    required this.noneIcon,
    required this.leadingOf,
    required this.onSelect,
  });

  final List<T> items;
  final String Function(T) idOf;
  final String Function(T) labelOf;
  final String? selectedId;
  final String noneLabel;
  final BistreUiIcon noneIcon;
  final Widget Function(T item, bool selected) leadingOf;
  final ValueChanged<String?> onSelect;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return FolioSurface(
      tone: FolioTone.elevated,
      padding: const EdgeInsetsDirectional.all(4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _InspectorOverrideTile(
            label: noneLabel,
            selected: selectedId == null,
            leading: BistreIcon(
              noneIcon,
              size: 14,
              color: selectedId == null ? theme.accentBrass : theme.inkMuted,
            ),
            onTap: () => onSelect(null),
          ),
          for (final item in items)
            _InspectorOverrideTile(
              label: labelOf(item),
              selected: selectedId == idOf(item),
              leading: leadingOf(item, selectedId == idOf(item)),
              onTap: () => onSelect(idOf(item)),
            ),
        ],
      ),
    );
  }
}

class _InspectorOverrideTile extends StatelessWidget {
  const _InspectorOverrideTile({
    required this.label,
    required this.selected,
    required this.leading,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final Widget leading;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return BistreInteractive(
      semanticsLabel: label,
      selected: selected,
      onTap: onTap,
      builder: (_, hovered, focused) => DecoratedBox(
        decoration: BoxDecoration(
          color: selected
              ? theme.bgSurface
              : (hovered ? theme.hoverTint : null),
          borderRadius: BistreRadius.control,
          border: focused
              ? Border.all(color: theme.accentBrass, width: 1.5)
              : null,
        ),
        child: Padding(
          padding: const EdgeInsetsDirectional.symmetric(
            horizontal: 8,
            vertical: 6,
          ),
          child: Row(
            children: [
              leading,
              const SizedBox(width: 8),
              Expanded(
                child: InkText(
                  label,
                  role: selected
                      ? InkTextRole.labelStrong
                      : InkTextRole.captionMeta,
                  color: selected ? theme.inkPrimary : theme.inkSecondary,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (selected)
                BistreIcon(
                  BistreUiIcon.check,
                  size: 13,
                  color: theme.accentBrass,
                ),
            ],
          ),
        ),
      ),
    );
  }
}
