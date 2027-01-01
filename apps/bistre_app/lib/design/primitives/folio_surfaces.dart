import 'package:flutter/widgets.dart';

import '../controls/bistre_interactive.dart';
import '../controls/press_feedback.dart';
import '../layout/bistre_safe_area.dart';
import '../overlays/hover_hint.dart';
import '../theme/bistre_decorations.dart'
    show
        Folio3DBevelOverlay,
        folioBorderColor,
        folioCardPressedShadows,
        folioCardSurfaceGradient,
        folioKeycapShadows,
        folioTopRimOverlay;
import '../theme/bistre_theme.dart';
import 'ink_text.dart';
import 'ink_text_style.dart';

/// Marker widget wrapping [BistreScaffold.body] so anchored popovers can clamp below
/// the real top chrome (header + active banners) instead of a fixed height guess.
class BistreScaffoldBody extends StatelessWidget {
  const BistreScaffoldBody({super.key, required this.child});

  final Widget child;

  /// Global vertical `[top, bottom]` bounds of the nearest ancestor [BistreScaffoldBody], if laid out.
  static ({double top, double bottom})? boundsOf(BuildContext context) {
    ({double top, double bottom})? bounds;
    context.visitAncestorElements((el) {
      if (el.widget is BistreScaffoldBody) {
        final box = el.findRenderObject();
        if (box is RenderBox && box.hasSize && box.attached) {
          final top = box.localToGlobal(Offset.zero).dy;
          bounds = (top: top, bottom: top + box.size.height);
        }
        return false;
      }
      return true;
    });
    return bounds;
  }

  @override
  Widget build(BuildContext context) => child;
}

/// 1. `BistreScaffold`: Edge-to-edge inset-safe page shell (Android 15/16 compliant).
class BistreScaffold extends StatelessWidget {
  const BistreScaffold({
    super.key,
    required this.header,
    required this.body,
    required this.footer,
    this.showHeaderDivider = true,
  });

  final Widget header, body, footer;
  final bool showHeaderDivider;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final kb = MediaQuery.viewInsetsOf(context).bottom;
    final kbDominates = kb > MediaQuery.paddingOf(context).bottom;
    final column = bistreColumn([
      header,
      if (showHeaderDivider) const FolioDivider(),
      BistreScaffoldBody(child: body).exp,
      footer,
    ], max: true);
    return ColoredBox(
      color: theme.bgCanvas,
      child: BistreSafeArea(
        bottom: !kbDominates,
        child: kbDominates
            ? Padding(
                padding: EdgeInsetsDirectional.only(bottom: kb),
                child: column,
              )
            : column,
      ),
    );
  }
}

enum FolioTone { canvas, surface, elevated, plate }

/// 2. `FolioSurface`: Tonal paper container with single-border editorial restraint.
class FolioSurface extends StatelessWidget {
  const FolioSurface({
    super.key,
    required this.child,
    this.tone = FolioTone.surface,
    this.padding = const EdgeInsetsDirectional.all(BistreSpacing.s12),
    this.borderRadius = BistreRadius.r10,
    this.customBorderRadius,
    this.bordered = true,
    this.backgroundColor,
    this.borderColor,
    this.borderWidth = 1.0,
    this.boxShadow,
  });

  final Widget child;
  final FolioTone tone;
  final EdgeInsetsGeometry padding;
  final double borderRadius, borderWidth;
  final BorderRadiusGeometry? customBorderRadius;
  final bool bordered;
  final Color? backgroundColor, borderColor;
  final List<BoxShadow>? boxShadow;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final fill =
        backgroundColor ??
        switch (tone) {
          FolioTone.canvas => theme.bgCanvas,
          FolioTone.surface => theme.bgSurface,
          FolioTone.elevated => theme.bgElevated,
          FolioTone.plate => theme.bgRecessed,
        };
    final body =
        padding == EdgeInsetsDirectional.zero || padding == EdgeInsets.zero
        ? child
        : padding.pad(child);
    final radius = customBorderRadius ?? BistreRadius.circular(borderRadius);
    final is3DElevated =
        !theme.reducedEffects &&
        tone == FolioTone.elevated &&
        boxShadow != null &&
        boxShadow!.isNotEmpty;
    final resolvedRadius = radius is BorderRadius
        ? radius
        : BistreRadius.circular(borderRadius);
    final box = DecoratedBox(
      decoration: BoxDecoration(
        color: is3DElevated ? null : fill,
        gradient: is3DElevated
            ? folioCardSurfaceGradient(theme, base: fill)
            : null,
        borderRadius: radius,
        border: bordered
            ? Border.all(
                color: borderColor ?? folioBorderColor(theme),
                width: borderWidth,
              )
            : null,
        boxShadow: boxShadow,
      ),
      child: is3DElevated
          ? ClipRRect(
              borderRadius: radius,
              child: Folio3DBevelOverlay(
                radius: resolvedRadius,
                child: folioTopRimOverlay(theme, inset: 12, child: body),
              ),
            )
          : body,
    );
    return box;
  }
}

/// 7. `FolioDivider`: Subtle 1px translucent hairline divider (`borderControl` in High Contrast).
class FolioDivider extends StatelessWidget {
  const FolioDivider({
    super.key,
    this.vertical = false,
    this.color,
    this.indent = 0.0,
    this.endIndent = 0.0,
  });

  final bool vertical;
  final Color? color;
  final double indent, endIndent;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final lineColor =
        color ??
        (theme.reducedEffects ? theme.borderControl : theme.borderHairline);
    final line = SizedBox(
      width: vertical ? 1 : double.infinity,
      height: vertical ? double.infinity : 1,
      child: ColoredBox(color: lineColor),
    );
    if (indent <= 0.0 && endIndent <= 0.0) return line;
    final padding = vertical
        ? EdgeInsetsDirectional.only(top: indent, bottom: endIndent)
        : EdgeInsetsDirectional.only(start: indent, end: endIndent);
    return Padding(padding: padding, child: line);
  }
}

/// Shared panel, popover, modal, and section header row with `isHeader: true`
/// semantics enabled by default.
class BistrePanelHeader extends StatelessWidget {
  const BistrePanelHeader({
    super.key,
    required this.title,
    this.role = InkTextRole.labelStrong,
    this.titleColor,
    this.singleLine = false,
    this.isHeader = true,
    this.leading,
    this.subtitle,
    this.badge,
    this.badgeGap = 0,
    this.trailing,
    this.trailingGap = 0,
  });

  final String title;
  final String? subtitle;
  final InkTextRole role;
  final Color? titleColor;
  final bool singleLine, isHeader;
  final Widget? leading, badge, trailing;
  final double badgeGap, trailingGap;

  @override
  Widget build(BuildContext context) {
    final t = InkText(
      title,
      role: role,
      color: titleColor,
      singleLine: singleLine,
      isHeader: isHeader,
    );
    final Widget heading = subtitle == null
        ? t
        : bistreColumn([t, InkText.caption(subtitle!)], start: true);
    if (leading == null && badge == null && trailing == null) return heading;
    return bistreRow([
      ?leading,
      if (leading != null) const SizedBox(width: BistreSpacing.s8),
      heading.exp,
      if (badge != null && badgeGap > 0) SizedBox(width: badgeGap),
      ?badge,
      if (trailing != null && trailingGap > 0) SizedBox(width: trailingGap),
      ?trailing,
    ], max: true);
  }
}

/// 8. `InkChip`: Compact toggleable chip with explicit selected state semantics,
/// constant 1 px hairline border (zero layout shift), and keyboard focus ring.
class InkChip extends StatelessWidget {
  const InkChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onSelected,
    this.semanticsLabel,
    this.tooltip,
    this.leading,
  });

  final String label;
  final bool selected;
  final VoidCallback onSelected;
  final String? semanticsLabel, tooltip;
  final Widget? leading;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final hintMessage =
        tooltip ??
        (semanticsLabel != null && semanticsLabel != label
            ? semanticsLabel!
            : '');
    return AdaptiveTapTarget(
      compact: true,
      child: HoverHint(
        message: hintMessage,
        child: BistreInteractive(
          onTap: onSelected,
          selected: selected,
          semanticsLabel: semanticsLabel ?? label,
          pressScale: 0.978,
          hoverScale: 1.006,
          stateBuilder: (context, hovered, _, pressed) {
            final bg = oklchSurfaceState(
              selected
                  ? theme.activeSelectionFill(theme.bgElevated)
                  : theme.bgElevated,
              theme,
              hovered: hovered,
              pressed: pressed,
            );
            final borderColor = selected
                ? (theme.reducedEffects
                      ? theme.borderControl
                      : theme.accentBrass)
                : (hovered || pressed || theme.reducedEffects
                      ? theme.borderControl
                      : theme.borderHairline);
            final isSculpted = !theme.reducedEffects;
            final chipContent = ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 36, minWidth: 36),
              child: BistreSpacing.xy(BistreSpacing.s12, 6).pad(
                Center(
                  widthFactor: 1,
                  heightFactor: 1,
                  child: bistreRow([
                    ?leading,
                    InkText.caption(
                      label,
                      color: selected ? theme.inkPrimary : theme.inkSecondary,
                      fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    ).flexible,
                  ], spacing: 6),
                ),
              ),
            );
            return Center(
              widthFactor: 1.0,
              heightFactor: 1.0,
              child: EaseDecoration(
                snap: pressed,
                decoration: BoxDecoration(
                  color: bg,
                  gradient: isSculpted
                      ? folioCardSurfaceGradient(theme, base: bg)
                      : null,
                  borderRadius: BistreRadius.control,
                  border: Border.all(color: borderColor),
                  boxShadow: isSculpted
                      ? (pressed
                            ? folioCardPressedShadows(theme)
                            : folioKeycapShadows(theme))
                      : null,
                ),
                child: isSculpted
                    ? ClipRRect(
                        borderRadius: BistreRadius.control,
                        child: Folio3DBevelOverlay(
                          radius: BistreRadius.control,
                          child: chipContent,
                        ),
                      )
                    : chipContent,
              ),
            );
          },
        ),
      ),
    );
  }
}
