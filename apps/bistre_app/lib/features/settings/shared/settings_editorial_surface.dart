import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_settings_section.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';

/// Effective-width breakpoint (dp / textScale) where desktop Settings pages
/// split into balanced two-column editorial bands.
const double kSettingsTwoColumnBreakpoint = 840.0;

/// Responsive two-column editorial band for wide desktop Settings views.
///
/// Lays out [start] and [end] side-by-side when effective width
/// (`maxWidth / textScale`) is at least [breakpoint], and collapses cleanly to
/// a single vertical column on narrower panes, phones, and 200% text scale.
class SettingsTwoColumnBand extends StatelessWidget {
  const SettingsTwoColumnBand({
    super.key,
    required this.start,
    required this.end,
    this.breakpoint = kSettingsTwoColumnBreakpoint,
    this.columnGap = 28.0,
    this.stackedGap,
  });

  final Widget start;
  final Widget end;
  final double breakpoint;
  final double columnGap;
  final double? stackedGap;

  @override
  Widget build(BuildContext context) {
    final gap =
        stackedGap ??
        (isPhoneWidth(context) || textScaleOf(context) >= 1.5 ? 14.0 : 20.0);
    return LayoutBuilder(
      builder: (context, constraints) {
        final effectiveWidth = constraints.maxWidth / textScaleOf(context);
        if (effectiveWidth >= breakpoint) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: start),
              SizedBox(width: columnGap),
              Expanded(child: end),
            ],
          );
        }
        return bistreColumn([start, end], spacing: gap, max: true);
      },
    );
  }
}

/// Hairline-separated 2-column editorial grid for hub drill-downs and dense
/// paired rows on wide desktop viewports, collapsing to 1 column when narrow.
class SettingsEditorialGrid extends StatelessWidget {
  const SettingsEditorialGrid({
    super.key,
    required this.children,
    this.title = '',
    this.subtitle,
    this.anchorKey,
    this.breakpoint = 820.0,
    this.columnGap = 24.0,
  });

  final List<Widget> children;
  final String title;
  final String? subtitle;
  final String? anchorKey;
  final double breakpoint;
  final double columnGap;

  @override
  Widget build(BuildContext context) {
    if (children.isEmpty) return const SizedBox.shrink();
    final theme = BistreTheme.of(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final effectiveWidth = constraints.maxWidth / textScaleOf(context);
        if (effectiveWidth < breakpoint || children.length < 2) {
          return BistreSettingsSection(
            title: title,
            subtitle: subtitle,
            anchorKey: anchorKey,
            children: children,
          );
        }
        final rows = <Widget>[];
        for (var i = 0; i < children.length; i += 2) {
          final hasSecond = i + 1 < children.length;
          rows.add(
            IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(child: children[i]),
                  SizedBox(
                    width: columnGap,
                    child: Center(
                      child: SizedBox(
                        width: 1,
                        child: ColoredBox(color: theme.borderHairline),
                      ),
                    ),
                  ),
                  Expanded(
                    child: hasSecond
                        ? children[i + 1]
                        : const SizedBox.shrink(),
                  ),
                ],
              ),
            ),
          );
        }
        return BistreSettingsSection(
          title: title,
          subtitle: subtitle,
          anchorKey: anchorKey,
          children: rows,
        );
      },
    );
  }
}

/// Semantic tone for [SettingsStatusIndicator], mapped to WCAG 2.2 AA readable inks.
enum SettingsStatusTone { ok, warn, error, accent, neutral }

/// Quiet, flat editorial hairline panel used across Settings surfaces.
///
/// Uses a stepped tonal fill (`bgSurface` or `bgElevated`), a 1 dp translucent
/// hairline border (`borderControl` in High Contrast / `reducedEffects`), and
/// zero drop shadows.
class SettingsEditorialPanel extends StatelessWidget {
  const SettingsEditorialPanel({
    super.key,
    required this.child,
    this.tone = FolioTone.surface,
    this.padding = const EdgeInsetsDirectional.all(BistreSpacing.s12),
    this.borderRadius = BistreRadius.r10,
  });

  final Widget child;
  final FolioTone tone;
  final EdgeInsetsGeometry padding;
  final double borderRadius;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final fill = switch (tone) {
      FolioTone.canvas => theme.bgCanvas,
      FolioTone.surface => theme.bgSurface,
      FolioTone.elevated => theme.bgElevated,
    };
    return bistrePanel(
      fill,
      radius: BistreRadius.circular(borderRadius),
      border: theme.reducedEffects ? theme.borderControl : theme.borderHairline,
      padding: padding,
      child: child,
    );
  }
}

/// Refined editorial status indicator pairing a 6 dp status dot with compact
/// semantic ink typography (never relies on color alone, zero pill chrome).
class SettingsStatusIndicator extends StatelessWidget {
  const SettingsStatusIndicator({
    super.key,
    required this.label,
    this.tone = SettingsStatusTone.ok,
    this.tabularFigures = false,
  });

  final String label;
  final SettingsStatusTone tone;
  final bool tabularFigures;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final color = switch (tone) {
      SettingsStatusTone.ok => theme.statusOk,
      SettingsStatusTone.warn => theme.statusWarn,
      SettingsStatusTone.error => theme.statusErr,
      SettingsStatusTone.accent => theme.accentBrass,
      SettingsStatusTone.neutral => theme.inkSecondary,
    };
    return Semantics(
      label: label,
      child: bistreRow([
        bistreDot(color, 6),
        InkText.caption(
          label,
          color: color,
          fontWeight: FontWeight.w500,
          singleLine: true,
          tabularFigures: tabularFigures,
        ).flexible,
      ], spacing: 6),
    );
  }
}

/// Crisp flat hairline keycap or tag container for keyboard shortcuts and capture cues.
class SettingsKeycapTag extends StatelessWidget {
  const SettingsKeycapTag({
    super.key,
    required this.child,
    this.borderColor,
    this.padding = const EdgeInsetsDirectional.symmetric(
      horizontal: 8,
      vertical: 3,
    ),
  });

  final Widget child;
  final Color? borderColor;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return bistrePanel(
      theme.bgSurface,
      radius: BistreRadius.chip,
      border:
          borderColor ??
          (theme.reducedEffects ? theme.borderControl : theme.borderHairline),
      padding: padding,
      child: child,
    );
  }
}
