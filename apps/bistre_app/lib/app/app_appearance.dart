import 'package:flutter/foundation.dart';

import '../design/theme/bistre_theme.dart';

/// Everything the root `WidgetsApp` and theme depend on. The root listens only to this value
/// (plus locale), so ordinary controller notifications never rebuild the whole app.
@immutable
class AppAppearance {
  const AppAppearance({
    required this.isDark,
    this.themeId = '',
    required this.accentPreset,
    required this.customAccentHex,
    required this.typography,
    required this.reducedEffects,
    this.reduceMotion = false,
    this.syntaxThemeId = '',
    this.customTheme = BistreCustomThemeOverrides.empty,
  });

  final bool isDark, reducedEffects;
  final String themeId, accentPreset, customAccentHex;
  final BistreTypographyConfig typography;

  /// The in-app Reduce motion setting; the root turns it into
  /// `MediaQuery.disableAnimations`, so every motion widget honours it.
  final bool reduceMotion;
  final String syntaxThemeId;
  final BistreCustomThemeOverrides customTheme;

  /// Resolves the active [BistreThemeData] for this appearance configuration.
  BistreThemeData resolveTheme({required bool highContrast}) =>
      BistreThemeData.resolve(
        isDark: isDark,
        themeId: themeId,
        accentPreset: accentPreset,
        customAccentHex: customAccentHex,
        typography: typography,
        reducedEffects: reducedEffects,
        syntaxThemeId: syntaxThemeId,
        customTheme: customTheme,
        highContrast: highContrast,
      );

  @override
  bool operator ==(Object other) =>
      other is AppAppearance &&
      other.isDark == isDark &&
      other.themeId == themeId &&
      other.accentPreset == accentPreset &&
      other.customAccentHex == customAccentHex &&
      other.typography == typography &&
      other.reducedEffects == reducedEffects &&
      other.reduceMotion == reduceMotion &&
      other.syntaxThemeId == syntaxThemeId &&
      other.customTheme == customTheme;

  @override
  int get hashCode => Object.hash(
    isDark,
    themeId,
    accentPreset,
    customAccentHex,
    typography,
    reducedEffects,
    reduceMotion,
    syntaxThemeId,
    customTheme,
  );
}
