import 'package:flutter/widgets.dart';

import '../theme/bistre_theme.dart';

enum InkTextRole {
  titleLarge,
  titleMedium,
  bodyProse,
  bodyCompact,
  labelStrong,
  captionMeta,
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
        InkTextRole.captionMeta => theme.inkMuted,
        InkTextRole.labelStrong => theme.inkSecondary,
        _ => theme.inkPrimary,
      };
  final styleBuilder = switch (role) {
    InkTextRole.titleLarge => BistreTypography.titleLarge,
    InkTextRole.titleMedium => BistreTypography.titleMedium,
    InkTextRole.bodyProse => BistreTypography.bodyProse,
    InkTextRole.bodyCompact => BistreTypography.bodyCompact,
    InkTextRole.labelStrong => BistreTypography.labelStrong,
    InkTextRole.captionMeta => BistreTypography.captionMeta,
    InkTextRole.codeBlock => BistreTypography.codeBlock,
    InkTextRole.kbdKey => BistreTypography.kbdKey,
  };
  final style = styleBuilder(
    baseColor,
    config: theme.typography,
    tabularFigures: tabularFigures,
  );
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
