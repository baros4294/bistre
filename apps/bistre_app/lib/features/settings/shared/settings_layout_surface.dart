import 'package:flutter/widgets.dart';

import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';

/// Semantic tone for [SettingsStatusIndicator], mapped to WCAG 2.2 AA readable inks.
enum SettingsStatusTone { ok, warn, error, accent, neutral }

/// Quiet, flat hairline panel used across Settings surfaces.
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

/// Compact status indicator pairing a 6 dp status dot with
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

/// Highlighted warning or error callout box shared by Settings views.
class SettingsNoticeBox extends StatelessWidget {
  const SettingsNoticeBox({
    super.key,
    this.message,
    this.child,
    this.isError = false,
    this.flat = false,
  }) : assert(message != null || child != null);

  final String? message;
  final Widget? child;
  final bool isError, flat;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final accent = isError ? theme.statusErr : theme.statusWarn;
    final body = child ?? InkText.caption(message!, color: accent);
    final flatFill = theme.reducedEffects
        ? theme.bgSurface
        : Color.alphaBlend(
            accent.withValues(alpha: theme.isDark ? 0.14 : 0.08),
            theme.bgElevated,
          );
    return Semantics(
      liveRegion: true,
      child: flat
          ? ColoredBox(
              color: flatFill,
              child: BistreSpacing.xy(
                BistreSpacing.s16,
                BistreSpacing.s12,
              ).pad(body),
            )
          : bistrePanel(
              theme.bgSurface,
              radius: BistreRadius.card,
              border: accent.withValues(alpha: isError ? 0.45 : 0.55),
              padding: EdgeInsetsDirectional.all(isError ? 12 : 10),
              child: body,
            ),
    );
  }
}
