import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import 'bistre_theme.dart';

export 'bistre_viewport.dart';

/// Rubric bar width and dual-focus ring widths (W3C C40 / G195).
const double kRubricMarkWidth = 3,
    kDualFocusInnerWidth = 1.5,
    kDualFocusOuterWidth = 2.0;

final Map<(int, int, int, int), Color> _dualFocusHaloCache =
    <(int, int, int, int), Color>{};
final Map<(int, int), List<BoxShadow>> _dualFocusShadowCache =
    <(int, int), List<BoxShadow>>{};
final Map<(bool, bool, int, int, int), List<BoxShadow>> _keycapBevelCache =
    <(bool, bool, int, int, int), List<BoxShadow>>{};
final Map<(int, bool, bool, int, int, int), List<BoxShadow>> _elevationCache =
    <(int, bool, bool, int, int, int), List<BoxShadow>>{};
final Map<(int, bool), Border> _menuFocusBorderCache = <(int, bool), Border>{};

T _cachePut<K, T>(Map<K, T> cache, K key, T value, {int maxEntries = 16}) {
  if (cache.length >= maxEntries) cache.clear();
  return cache[key] = value;
}

/// Picks the higher-contrast inner halo (`onAccentWax` or `bgCanvas`) against both accents.
Color dualFocusHaloColor(BistreThemeData theme) {
  final key = (
    theme.onAccentWax.toARGB32(),
    theme.bgCanvas.toARGB32(),
    theme.accentWax.toARGB32(),
    theme.accentBrass.toARGB32(),
  );
  if (_dualFocusHaloCache[key] case final cached?) return cached;
  double minRatio(Color c) => math.min(
    BistreAccentOption.contrastRatio(c, theme.accentWax),
    BistreAccentOption.contrastRatio(c, theme.accentBrass),
  );
  final halo = minRatio(theme.onAccentWax) >= minRatio(theme.bgCanvas)
      ? theme.onAccentWax
      : theme.bgCanvas;
  return _cachePut(_dualFocusHaloCache, key, halo);
}

/// Resolves the WCAG 2.2 AA Focus Appearance ring color (`accentWax`, or `borderControl` in High Contrast).
Color focusRingColor(BistreThemeData theme) =>
    theme.reducedEffects ? theme.borderControl : theme.accentWax;

/// Pure-Widgets dual-color focus ring (`BoxShadow` spread rings, zero `saveLayer`, W3C C40 / G195).
List<BoxShadow> dualFocusRingShadows(
  BistreThemeData theme, {
  List<BoxShadow> baseShadows = const <BoxShadow>[],
}) {
  final ring = focusRingColor(theme);
  final halo = dualFocusHaloColor(theme);
  if (baseShadows.isEmpty) {
    final key = (ring.toARGB32(), halo.toARGB32());
    if (_dualFocusShadowCache[key] case final cached?) return cached;
    return _cachePut(
      _dualFocusShadowCache,
      key,
      List<BoxShadow>.unmodifiable(<BoxShadow>[
        BoxShadow(
          color: ring,
          spreadRadius: kDualFocusInnerWidth + kDualFocusOuterWidth,
        ),
        BoxShadow(color: halo, spreadRadius: kDualFocusInnerWidth),
      ]),
    );
  }
  return <BoxShadow>[
    ...baseShadows,
    BoxShadow(
      color: ring,
      spreadRadius: kDualFocusInnerWidth + kDualFocusOuterWidth,
    ),
    BoxShadow(color: halo, spreadRadius: kDualFocusInnerWidth),
  ];
}

/// Subtle engraved bottom lip bevel for shortcut keycaps (empty in `reducedEffects` / High Contrast).
List<BoxShadow> keycapBevelShadows(
  BistreThemeData theme, {
  bool highlighted = false,
}) {
  if (theme.reducedEffects) return const <BoxShadow>[];
  final key = (
    theme.isDark,
    highlighted,
    theme.accentWax.toARGB32(),
    theme.scrim.toARGB32(),
    theme.inkPrimary.toARGB32(),
  );
  if (_keycapBevelCache[key] case final cached?) return cached;
  final lipColor = highlighted
      ? theme.accentWax.withValues(alpha: theme.isDark ? 0.50 : 0.30)
      : (theme.isDark ? theme.scrim : theme.inkPrimary).withValues(
          alpha: theme.isDark ? 0.48 : 0.12,
        );
  return _cachePut(
    _keycapBevelCache,
    key,
    List<BoxShadow>.unmodifiable(<BoxShadow>[
      BoxShadow(color: lipColor, offset: const Offset(0, 1.0)),
    ]),
  );
}

List<BoxShadow> _ambientPair(
  BistreThemeData theme, {
  required (double alpha, double blur, double dy) near,
  required (double alpha, double blur, double spread, double dy) far,
}) {
  final tint = theme.isDark ? theme.scrim : theme.inkPrimary;
  return <BoxShadow>[
    BoxShadow(
      color: tint.withValues(alpha: near.$1),
      blurRadius: near.$2,
      offset: Offset(0, near.$3),
    ),
    BoxShadow(
      color: tint.withValues(alpha: far.$1),
      blurRadius: far.$2,
      spreadRadius: far.$3,
      offset: Offset(0, far.$4),
    ),
  ];
}

/// Multi-layer warm ambient elevation for the composer dock and anchored popovers.
List<BoxShadow> folioFloatingShadows(
  BistreThemeData theme, {
  bool focused = false,
}) {
  if (theme.reducedEffects) return const <BoxShadow>[];
  final dark = theme.isDark;
  final key = (
    0,
    dark,
    focused,
    theme.scrim.toARGB32(),
    theme.inkPrimary.toARGB32(),
    theme.accentBrass.toARGB32(),
  );
  if (_elevationCache[key] case final cached?) return cached;
  return _cachePut(
    _elevationCache,
    key,
    List<BoxShadow>.unmodifiable(<BoxShadow>[
      ..._ambientPair(
        theme,
        near: (dark ? 0.38 : 0.045, dark ? 6 : 4, dark ? 2 : 1),
        far: (
          dark ? 0.54 : 0.08,
          dark ? 28 : 18,
          dark ? -6 : -4,
          dark ? 14 : 8,
        ),
      ),
      if (focused) ...<BoxShadow>[
        BoxShadow(
          color: theme.accentBrass.withValues(alpha: dark ? 0.34 : 0.20),
          spreadRadius: 2.0,
        ),
        BoxShadow(
          color: theme.accentBrass.withValues(alpha: dark ? 0.22 : 0.11),
          blurRadius: dark ? 20 : 14,
          offset: Offset(0, dark ? 4 : 2),
        ),
      ],
    ]),
  );
}

/// Tightened architectural elevation shadow for Command Palette, Shortcuts Overlay,
/// and Composer trigger popovers (`blurRadius <= 16.0`, empty in `reducedEffects`).
List<BoxShadow> paletteElevatedShadows(BistreThemeData theme) {
  if (theme.reducedEffects) return const <BoxShadow>[];
  final dark = theme.isDark;
  final key = (
    1,
    dark,
    false,
    theme.scrim.toARGB32(),
    theme.inkPrimary.toARGB32(),
    0,
  );
  if (_elevationCache[key] case final cached?) return cached;
  return _cachePut(
    _elevationCache,
    key,
    List<BoxShadow>.unmodifiable(
      _ambientPair(
        theme,
        near: (dark ? 0.34 : 0.05, 4, 1),
        far: (dark ? 0.46 : 0.09, 16, dark ? -4 : -3, dark ? 8 : 6),
      ),
    ),
  );
}

/// Subtle warm micro-elevation for selected sidebar cards, floating pills, and emblem medallions.
List<BoxShadow> folioCardShadows(BistreThemeData theme) {
  if (theme.reducedEffects) return const <BoxShadow>[];
  final dark = theme.isDark;
  final key = (
    2,
    dark,
    false,
    theme.scrim.toARGB32(),
    theme.inkPrimary.toARGB32(),
    0,
  );
  if (_elevationCache[key] case final cached?) return cached;
  return _cachePut(
    _elevationCache,
    key,
    List<BoxShadow>.unmodifiable(
      _ambientPair(
        theme,
        near: (dark ? 0.30 : 0.04, dark ? 3 : 2, 1),
        far: (dark ? 0.36 : 0.055, dark ? 12 : 8, -2, dark ? 4 : 3),
      ),
    ),
  );
}

/// Opaque pressed/hovered fill for primary controls meeting WCAG >= [minRatio] (W3C G18).
Color opaqueStateFill(
  Color fill, {
  required Color onFill,
  double amount = 0.14,
  double minRatio = 4.5,
}) => BistreAccentOption.opaqueStateFill(
  fill,
  onFill: onFill,
  amount: amount,
  minRatio: minRatio,
);

/// 2 px keyboard focus border for menu/dropdown items (`borderControl` in High Contrast).
Border menuFocusBorder(BistreThemeData theme, {required bool focused}) {
  final ring = theme.reducedEffects ? theme.borderControl : theme.accentBrass;
  final key = (ring.toARGB32(), focused);
  if (_menuFocusBorderCache[key] case final cached?) return cached;
  return _cachePut(
    _menuFocusBorderCache,
    key,
    Border.all(color: focused ? ring : ring.withValues(alpha: 0), width: 2),
  );
}

/// Tonal surface container used for active highlights without competing start-edge accent bars.
Widget tonalAccentSurface(
  BistreThemeData theme,
  Widget child, {
  EdgeInsetsGeometry? padding,
}) => bistrePanel(
  theme.accentWax.withValues(alpha: theme.isDark ? 0.11 : 0.07),
  radius: BistreRadius.card,
  border: theme.reducedEffects
      ? theme.accentWax
      : theme.accentWax.withValues(alpha: theme.isDark ? 0.28 : 0.22),
  child: padding?.pad(child) ?? child,
);
