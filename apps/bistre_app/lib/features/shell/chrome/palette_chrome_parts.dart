import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_search_field.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import 'palette_modal_frame.dart' show buildPaletteTile;

export '../screen/shell_overlay_host.dart'
    show PaletteOverlayHost, ShellOverlayHost;

/// Shared backdrop, keyboard focus wrapper, and elevated sheet shell for
/// `CommandPalette`, `GlobalSearchModal`, and `ShortcutsOverlay`.
class PaletteModalShell extends StatelessWidget {
  const PaletteModalShell({
    super.key,
    required this.onDismiss,
    required this.reduceMotionOverride,
    required this.onKeyEvent,
    required this.padding,
    required this.maxWidth,
    required this.maxHeight,
    required this.child,
    this.surfaceKey,
    this.alignment = AlignmentDirectional.center,
    this.scaleAlignment = Alignment.center,
    this.visible = true,
    this.onExitComplete,
  });

  final VoidCallback onDismiss;
  final VoidCallback? onExitComplete;
  final bool reduceMotionOverride, visible;
  final FocusOnKeyEventCallback onKeyEvent;
  final EdgeInsetsGeometry padding;
  final double maxWidth, maxHeight;
  final Key? surfaceKey;
  final AlignmentGeometry alignment;
  final Alignment scaleAlignment;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return FolioModalBackdrop(
      onDismiss: onDismiss,
      visible: visible,
      onExitComplete: onExitComplete,
      reduceMotionOverride: reduceMotionOverride,
      alignment: alignment,
      scaleAlignment: scaleAlignment,
      child: padding.pad(
        Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onKeyEvent: onKeyEvent,
          child: DecoratedBox(
            decoration: ShapeDecoration(
              color: theme.reducedEffects ? theme.bgElevated : null,
              gradient: folioCardSurfaceGradient(
                theme,
                base: theme.isDark ? theme.bgElevated : theme.bgCanvas,
              ),
              shape: RoundedSuperellipseBorder(
                borderRadius: BistreRadius.sheet,
                side: BorderSide(color: folioBorderColor(theme)),
              ),
              shadows: paletteElevatedShadows(theme),
            ),
            child: ClipRSuperellipse(
              borderRadius: BistreRadius.sheet,
              child: Folio3DBevelOverlay(
                radius: BistreRadius.sheet,
                superellipse: true,
                child: folioTopRimOverlay(
                  theme,
                  inset: 20,
                  child: KeyedSubtree(key: surfaceKey, child: child),
                ),
              ),
            ),
          ).constrain(maxWidth: maxWidth, maxHeight: maxHeight),
        ),
      ),
    );
  }
}

/// Shared recessed search bar delegating to [BistreSearchField] with flush
/// header mode, recessed inline clear button, and trailing divider separation.
class PaletteSearchInput extends StatelessWidget {
  const PaletteSearchInput({
    super.key,
    required this.controller,
    required this.focusNode,
    required this.placeholder,
    required this.semanticsLabel,
    required this.onChanged,
    required this.onSubmitted,
    required this.reduceMotionOverride,
    this.onClear,
    this.matchCounter,
    this.trailing,
    this.flush = false,
    this.canvasBase = false,
    this.borderRadius,
    this.inputKey,
    this.clearKey = const ValueKey<String>('palette_clear_query'),
    this.counterKey = const ValueKey<String>('palette_match_counter'),
    this.wellKey = const ValueKey<String>('palette_search_well'),
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final String placeholder, semanticsLabel;
  final String? matchCounter;
  final ValueChanged<String> onChanged;
  final VoidCallback onSubmitted;
  final VoidCallback? onClear;
  final bool reduceMotionOverride, flush, canvasBase;
  final BorderRadius? borderRadius;
  final Widget? trailing;
  final Key? inputKey, clearKey, counterKey, wellKey;

  @override
  Widget build(BuildContext context) => BistreSearchField(
    controller: controller,
    focusNode: focusNode,
    placeholder: placeholder,
    semanticsLabel: semanticsLabel,
    onChanged: onChanged,
    onSubmitted: onSubmitted,
    onClear: onClear,
    counterText: matchCounter,
    flushHeader: flush,
    showBottomDivider: !flush,
    showTrailingDivider: flush && trailing != null,
    canvasBase: canvasBase,
    borderRadius: borderRadius,
    submitOnEnter: false,
    inputKey: inputKey,
    clearKey: clearKey,
    counterKey: counterKey,
    wellKey: wellKey,
    trailing: trailing,
  );
}

/// Shared recessed keycap hint footer for chrome modals.
class PaletteKeyHintFooter extends StatelessWidget {
  const PaletteKeyHintFooter({
    super.key,
    required this.leadingCombos,
    required this.trailingCombo,
    required this.reduceMotionOverride,
    this.horizontalPadding = 16,
  });

  final List<String> leadingCombos;
  final String trailingCombo;
  final bool reduceMotionOverride;
  final double horizontalPadding;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return ColoredBox(
      color: theme.reducedEffects
          ? theme.bgSurface
          : theme.recessedSurfaceOn(
              theme.bgElevated,
              lightDepth: 0.035,
              darkDepth: 0.22,
            ),
      child: BistreSpacing.xy(horizontalPadding, 8).pad(
        bistreRow(
          [
            for (final combo in leadingCombos)
              BistreKeycapGroup(
                combo: combo,
                reduceMotionOverride: reduceMotionOverride,
              ),
            const Spacer(),
            BistreKeycapGroup(
              combo: trailingCombo,
              reduceMotionOverride: reduceMotionOverride,
            ),
          ],
          spacing: 8,
          max: true,
        ),
      ),
    );
  }
}

/// Shared selectable action row with icon, fuzzy-highlighted label, and
/// trailing widget (keycaps or caption), used by `CommandPalette` and
/// `ShortcutsOverlay`.
class PaletteActionRow extends StatelessWidget {
  const PaletteActionRow({
    super.key,
    required this.icon,
    required this.iconColor,
    required this.label,
    required this.semanticsLabel,
    required this.query,
    required this.isSelected,
    required this.onHoverEnter,
    required this.onTap,
    this.trailing,
    this.stackTrailing = false,
  });

  final BistreUiIcon icon;
  final Color iconColor;
  final String label, semanticsLabel, query;
  final bool isSelected, stackTrailing;
  final VoidCallback onHoverEnter, onTap;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final labelRow = bistreRow([
      SizedBox.square(
        dimension: 18.0 * iconScaleOf(context),
        child: Center(child: icon.glyph(15, iconColor)),
      ),
      const SizedBox(width: 10),
      buildFuzzyHighlightedLabel(
        context: context,
        theme: theme,
        text: label,
        query: query,
        isSelected: isSelected,
        singleLine: !stackTrailing,
      ).exp,
    ], max: true);
    final content = trailing == null
        ? labelRow
        : stackTrailing
        ? bistreColumn([
            labelRow,
            Align(alignment: AlignmentDirectional.centerEnd, child: trailing),
          ], spacing: 6)
        : bistreRow([
            labelRow.exp,
            const SizedBox(width: 10),
            trailing!,
          ], max: true);
    return BistreSpacing.xy(8, 1).pad(
      buildPaletteTile(
        theme: theme,
        semanticsLabel: semanticsLabel,
        isSelected: isSelected,
        onHoverEnter: onHoverEnter,
        onTap: onTap,
        padding: BistreSpacing.steb(13, 8, 10, 8),
        child: content,
      ),
    );
  }
}
