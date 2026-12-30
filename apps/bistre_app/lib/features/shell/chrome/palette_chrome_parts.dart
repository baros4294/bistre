import 'package:flutter/widgets.dart';

import '../../../design/controls/press_feedback.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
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
          child: bistrePanel(
            null,
            radius: BistreRadius.sheet,
            boxShadow: paletteElevatedShadows(theme),
            child: ClipRRect(
              borderRadius: BistreRadius.sheet,
              child: FolioSurface(
                key: surfaceKey,
                tone: FolioTone.elevated,
                padding: EdgeInsetsDirectional.zero,
                borderRadius: BistreRadius.r16,
                child: child,
              ),
            ),
          ).constrain(maxWidth: maxWidth, maxHeight: maxHeight),
        ),
      ),
    );
  }
}

/// Shared recessed search bar with vector search glyph, single-line
/// [QuillInput], clear button, optional tabular LTR counter, and trailing slot.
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

  void _clear() {
    if (onClear != null) {
      onClear!();
      return;
    }
    controller.clear();
    onChanged('');
    focusNode.requestFocus();
  }

  Widget _buildRow(BistreThemeData theme, BistreLocalizationController l10n) =>
      ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 28),
        child: bistreRow([
          ListenableBuilder(
            listenable: Listenable.merge([controller, focusNode]),
            builder: (_, _) => BistreUiIcon.search.glyph(
              15,
              controller.text.isNotEmpty || focusNode.hasFocus
                  ? theme.accentBrass
                  : theme.inkMuted,
            ),
          ),
          const SizedBox(width: 10),
          QuillInput(
            key: inputKey,
            controller: controller,
            focusNode: focusNode,
            placeholder: placeholder,
            semanticsLabel: semanticsLabel,
            maxLines: 1,
            submitOnEnter: false,
            frameless: true,
            showFocusBorder: false,
            onSubmitted: onSubmitted,
            onChanged: onChanged,
          ).exp,
          ValueListenableBuilder<TextEditingValue>(
            valueListenable: controller,
            builder: (_, val, _) => val.text.isEmpty
                ? const SizedBox.shrink()
                : bistreCloseButton(
                    l10n.t(L10nKey.settingsClearSearch),
                    _clear,
                    key: clearKey,
                    size: 12,
                    dimension: 26,
                  ),
          ),
          if (matchCounter case final counter?) ...[
            const SizedBox(width: 8),
            InkText.caption(
              counter,
              key: counterKey,
              color: theme.inkSecondary,
              tabularFigures: true,
              textDirection: TextDirection.ltr,
              singleLine: true,
            ),
          ],
        ], max: true),
      );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final row = _buildRow(theme, l10n);
    if (flush) {
      final wellColor = theme.reducedEffects
          ? theme.bgSurface
          : theme.recessedSurfaceOn(
              theme.bgElevated,
              lightDepth: 0.04,
              darkDepth: 0.24,
            );
      final focusColor = theme.reducedEffects
          ? theme.borderControl
          : theme.accentBrass.withValues(alpha: theme.isDark ? 0.65 : 0.55);
      final body = trailing == null
          ? row
          : bistreRow([
              row.exp,
              const SizedBox(width: 8),
              trailing!,
            ], max: true);
      return ListenableBuilder(
        listenable: focusNode,
        child: BistreSpacing.xy(16, 11).pad(body),
        builder: (_, child) => EaseDecoration(
          key: wellKey,
          decoration: BoxDecoration(
            color: wellColor,
            border: Border(
              bottom: BorderSide(
                color: focusNode.hasFocus
                    ? focusColor
                    : const Color(0x00000000),
              ),
            ),
          ),
          child: child!,
        ),
      );
    }
    final radius = borderRadius ?? BistreRadius.control;
    final box = ListenableBuilder(
      listenable: focusNode,
      child: BistreSpacing.xy(12, 8).pad(row),
      builder: (_, child) {
        final focused = focusNode.hasFocus;
        final fill = theme.reducedEffects
            ? (canvasBase ? theme.bgSurface : theme.bgElevated)
            : theme.recessedSurfaceOn(
                canvasBase ? theme.bgCanvas : theme.bgElevated,
                lightDepth: focused
                    ? (canvasBase ? 0.025 : 0.03)
                    : (canvasBase ? 0.04 : 0.045),
                darkDepth: focused
                    ? (canvasBase ? 0.16 : 0.18)
                    : (canvasBase ? 0.24 : 0.26),
              );
        final border = theme.reducedEffects
            ? theme.borderControl
            : (focused ? theme.accentBrass : theme.borderHairline);
        return EaseDecoration(
          decoration: bistreBox(
            color: fill,
            radius: radius,
            borderColor: border,
          ),
          child: child!,
        );
      },
    );
    return trailing == null
        ? box
        : bistreRow([box.exp, const SizedBox(width: 6), trailing!], max: true);
  }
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
        padding: BistreSpacing.xy(10, 8),
        child: content,
      ),
    );
  }
}
