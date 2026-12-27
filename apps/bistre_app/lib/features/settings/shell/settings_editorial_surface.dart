import 'package:flutter/widgets.dart';

import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';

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
