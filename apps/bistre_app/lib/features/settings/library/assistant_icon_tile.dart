import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_selection_frame.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/theme/bistre_theme.dart';
import '../shell/settings_helpers.dart';

/// Selectable 36x36 icon tile used by the assistant icon picker.
class AssistantIconTile extends StatelessWidget {
  const AssistantIconTile({
    required this.semanticsLabel,
    required this.selected,
    required this.onTap,
    required this.child,
    super.key,
  });

  final String semanticsLabel;
  final bool selected;
  final VoidCallback onTap;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return TapTargetExpander(
      minSize: minTapTarget,
      child: SettingsHoverTile(
        label: semanticsLabel,
        selected: selected,
        onTap: onTap,
        builder: (_, hovered) => SizedBox.square(
          dimension: 36,
          child: BistreSelectionFrame(
            selected: selected,
            placement: BistreSelectionCheckPlacement.cornerBadge,
            backgroundColor: selected
                ? theme.bgSurface
                : (hovered ? theme.hoverTint : theme.bgCanvas),
            selectedBorderColor: theme.accentBrass,
            badgeColor: theme.accentBrass,
            badgeInset: -4,
            checkSize: 8,
            child: Center(child: child),
          ),
        ),
      ),
    );
  }
}
