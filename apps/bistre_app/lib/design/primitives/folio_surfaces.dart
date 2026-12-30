import 'package:flutter/widgets.dart';

import '../layout/bistre_safe_area.dart';
import '../theme/bistre_theme.dart';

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

  /// Global top `dy` of the nearest ancestor [BistreScaffoldBody], if laid out.
  static double? topOf(BuildContext context) => boundsOf(context)?.top;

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

enum FolioTone { canvas, surface, elevated }

/// 2. `FolioSurface`: Tonal paper container with subtle 1px hairline border.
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
    this.boxShadow,
  });

  /// Restrained rounded-rectangle container for callouts, blockquotes, banners,
  /// and info panels with a 1px hairline border and zero left-edge accent bars.
  const FolioSurface.callout({
    super.key,
    required this.child,
    this.tone = FolioTone.surface,
    this.padding = const EdgeInsetsDirectional.fromSTEB(14, 10, 14, 10),
    this.borderRadius = BistreRadius.r10,
    this.customBorderRadius,
    this.backgroundColor,
    this.borderColor,
    this.boxShadow,
  }) : bordered = true;

  final Widget child;
  final FolioTone tone;
  final EdgeInsetsGeometry padding;
  final double borderRadius;
  final BorderRadiusGeometry? customBorderRadius;
  final bool bordered;
  final Color? backgroundColor, borderColor;
  final List<BoxShadow>? boxShadow;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        color:
            backgroundColor ??
            switch (tone) {
              FolioTone.canvas => theme.bgCanvas,
              FolioTone.surface => theme.bgSurface,
              FolioTone.elevated => theme.bgElevated,
            },
        borderRadius: customBorderRadius ?? BistreRadius.circular(borderRadius),
        border: bordered
            ? Border.all(
                color:
                    borderColor ??
                    (theme.reducedEffects
                        ? theme.borderControl
                        : theme.borderHairline),
              )
            : null,
        boxShadow: boxShadow,
      ),
      child: padding.pad(child),
    );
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
