import 'package:flutter/widgets.dart';

import '../theme/bistre_theme.dart';

enum InkTextRole {
  displayHero,
  titleLarge,
  titleMedium,
  bodyProse,
  bodyCompact,
  labelStrong,
  captionMeta,
  sectionEyebrow,
  codeBlock,
  kbdKey,
}

/// Resolves the effective [TextStyle] for [InkTextRole], applying accessible bold text scaling.
TextStyle resolveInkTextStyle(
  InkTextRole role,
  BistreThemeData theme, {
  required Color? color,
  required bool boldText,
  FontWeight? fontWeight,
  bool tabularFigures = false,
}) {
  final baseColor =
      color ??
      switch (role) {
        InkTextRole.captionMeta || InkTextRole.sectionEyebrow => theme.inkMuted,
        InkTextRole.labelStrong => theme.inkSecondary,
        _ => theme.inkPrimary,
      };
  final style = switch (role) {
    InkTextRole.displayHero =>
      BistreTypography.titleLarge(
        baseColor,
        config: theme.typography,
        tabularFigures: tabularFigures,
      ).copyWith(
        fontSize: (theme.typography.baseFontSizePx * 1.9).clamp(22.0, 34.0),
        fontWeight: FontWeight.w600,
        letterSpacing: -0.6,
        height: 1.18,
      ),
    InkTextRole.titleLarge => BistreTypography.titleLarge(
      baseColor,
      config: theme.typography,
      tabularFigures: tabularFigures,
    ),
    InkTextRole.titleMedium => BistreTypography.titleMedium(
      baseColor,
      config: theme.typography,
      tabularFigures: tabularFigures,
    ),
    InkTextRole.bodyProse => BistreTypography.bodyProse(
      baseColor,
      config: theme.typography,
      tabularFigures: tabularFigures,
    ),
    InkTextRole.bodyCompact => BistreTypography.bodyCompact(
      baseColor,
      config: theme.typography,
      tabularFigures: tabularFigures,
    ),
    InkTextRole.labelStrong => BistreTypography.labelStrong(
      baseColor,
      config: theme.typography,
      tabularFigures: tabularFigures,
    ),
    InkTextRole.captionMeta => BistreTypography.captionMeta(
      baseColor,
      config: theme.typography,
      tabularFigures: tabularFigures,
    ),
    InkTextRole.sectionEyebrow =>
      BistreTypography.captionMeta(
        baseColor,
        config: theme.typography,
        tabularFigures: tabularFigures,
      ).copyWith(
        fontSize: (theme.typography.baseFontSizePx * 0.72).clamp(10.0, 12.0),
        fontWeight: FontWeight.w600,
        letterSpacing: 0.75,
        fontFeatures: const <FontFeature>[FontFeature.enable('smcp')],
      ),
    InkTextRole.codeBlock => BistreTypography.codeBlock(
      baseColor,
      config: theme.typography,
      tabularFigures: tabularFigures,
    ),
    InkTextRole.kbdKey => BistreTypography.kbdKey(
      baseColor,
      config: theme.typography,
      tabularFigures: tabularFigures,
    ),
  };
  final baseWeight = fontWeight ?? style.fontWeight;
  final effectiveWeight = boldText
      ? switch (baseWeight) {
          FontWeight.w400 || null => FontWeight.w600,
          FontWeight.w500 || FontWeight.w600 => FontWeight.w700,
          final other => other,
        }
      : baseWeight;
  return effectiveWeight == style.fontWeight
      ? style
      : style.copyWith(fontWeight: effectiveWeight);
}
