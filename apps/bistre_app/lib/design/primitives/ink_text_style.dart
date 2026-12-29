import 'package:flutter/widgets.dart';

import '../theme/bistre_theme.dart';
import '../theme/lazy_font_gate.dart';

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

typedef _InkTextStyleKey = (
  InkTextRole,
  int,
  BistreTypographyConfig,
  bool,
  FontWeight?,
  bool,
  bool,
  bool,
  bool,
);

final Map<_InkTextStyleKey, TextStyle> _inkTextStyleCache =
    <_InkTextStyleKey, TextStyle>{};

/// Resolves the effective [TextStyle] for [InkTextRole], applying accessible bold text scaling
/// and RTL cursive-safe letter-spacing suppression.
TextStyle resolveInkTextStyle(
  InkTextRole role,
  BistreThemeData theme, {
  required Color? color,
  required bool boldText,
  FontWeight? fontWeight,
  bool tabularFigures = false,
  bool isRtl = false,
}) {
  final baseColor =
      color ??
      switch (role) {
        InkTextRole.captionMeta || InkTextRole.sectionEyebrow => theme.inkMuted,
        InkTextRole.labelStrong => theme.inkSecondary,
        InkTextRole.displayHero ||
        InkTextRole.titleLarge ||
        InkTextRole.titleMedium ||
        InkTextRole.bodyProse ||
        InkTextRole.bodyCompact ||
        InkTextRole.codeBlock ||
        InkTextRole.kbdKey => theme.inkPrimary,
      };
  final cacheKey = (
    role,
    baseColor.toARGB32(),
    theme.typography,
    boldText,
    fontWeight,
    tabularFigures,
    isRtl,
    LazyFontGate.mono.isLoaded,
    LazyFontGate.arabic.isLoaded,
  );
  if (_inkTextStyleCache[cacheKey] case final cached?) return cached;
  if (_inkTextStyleCache.length >= 64) _inkTextStyleCache.clear();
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
        height: 1.28,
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
        fontFeatures: isRtl
            ? (tabularFigures
                  ? const <FontFeature>[FontFeature.tabularFigures()]
                  : const <FontFeature>[])
            : (tabularFigures
                  ? const <FontFeature>[
                      FontFeature.enable('smcp'),
                      FontFeature.tabularFigures(),
                    ]
                  : const <FontFeature>[FontFeature.enable('smcp')]),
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
  final zeroRtlTracking =
      isRtl &&
      role != InkTextRole.codeBlock &&
      role != InkTextRole.kbdKey &&
      style.letterSpacing != 0.0;
  final resolved = (effectiveWeight == style.fontWeight && !zeroRtlTracking)
      ? style
      : style.copyWith(
          fontWeight: effectiveWeight,
          letterSpacing: zeroRtlTracking ? 0.0 : style.letterSpacing,
        );
  return _inkTextStyleCache[cacheKey] = resolved;
}
