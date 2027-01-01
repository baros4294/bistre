import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../controls/bistre_focus_ring.dart' show calibratedFocusRingShadows;
import 'bistre_theme.dart';

export 'bistre_viewport.dart';

/// Rubric bar width and dual-focus ring widths (W3C C40 / G195).
const double kRubricMarkWidth = 3,
    kDualFocusInnerWidth = 1.5,
    kDualFocusOuterWidth = 2.0;

final Map<(int, int, int, int), Color> _dualFocusHaloCache =
    <(int, int, int, int), Color>{};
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

/// Pure-Widgets APCA-calibrated dual-color focus ring (`BoxShadow` spread rings, zero `saveLayer`).
List<BoxShadow> dualFocusRingShadows(
  BistreThemeData theme, {
  List<BoxShadow> baseShadows = const <BoxShadow>[],
}) => calibratedFocusRingShadows(theme, baseShadows: baseShadows);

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

List<BoxShadow> _cachedElevation(
  BistreThemeData theme,
  int slot,
  List<BoxShadow> Function(bool dark, Color tint) build, {
  bool focused = false,
  int extraColor = 0,
}) {
  if (theme.reducedEffects) return const <BoxShadow>[];
  final dark = theme.isDark;
  final key = (
    slot,
    dark,
    focused,
    theme.scrim.toARGB32(),
    theme.inkPrimary.toARGB32(),
    extraColor,
  );
  if (_elevationCache[key] case final cached?) return cached;
  final tint = dark ? theme.scrim : theme.inkPrimary;
  return _cachePut(
    _elevationCache,
    key,
    List<BoxShadow>.unmodifiable(build(dark, tint)),
  );
}

/// Layered warm tactile paper elevation for the Author Inquiry Card,
/// Drafting Deck, Onboarding gallery card, and anchored popovers
/// (empty in `reducedEffects`).
List<BoxShadow> folioFloatingShadows(
  BistreThemeData theme, {
  bool focused = false,
}) => _cachedElevation(
  theme,
  0,
  focused: focused,
  extraColor: theme.accentBrass.toARGB32(),
  (dark, tint) => <BoxShadow>[
    BoxShadow(
      color: tint.withValues(alpha: dark ? 0.42 : 0.085),
      blurRadius: dark ? 4 : 3,
      offset: const Offset(0, 1),
    ),
    BoxShadow(
      color: tint.withValues(alpha: dark ? 0.48 : 0.095),
      blurRadius: dark ? 14 : 12,
      spreadRadius: -2,
      offset: Offset(0, dark ? 5 : 4),
    ),
    BoxShadow(
      color: tint.withValues(alpha: dark ? 0.54 : 0.085),
      blurRadius: dark ? 24 : 22,
      spreadRadius: dark ? -5 : -6,
      offset: Offset(0, dark ? 11 : 10),
    ),
    if (focused)
      BoxShadow(
        color: theme.accentBrass.withValues(alpha: dark ? 0.34 : 0.24),
        spreadRadius: 1.5,
      ),
  ],
);

/// Architectural elevation shadow for Command Palette, Shortcuts Overlay,
/// and Composer trigger popovers (empty in `reducedEffects`).
List<BoxShadow> paletteElevatedShadows(BistreThemeData theme) =>
    _cachedElevation(
      theme,
      1,
      (dark, _) => _ambientPair(
        theme,
        near: (dark ? 0.40 : 0.075, 4, 1),
        far: (dark ? 0.54 : 0.11, 18, dark ? -4 : -3, dark ? 9 : 7),
      ),
    );

/// Tactile two-layer card elevation for selected sidebar cards, branch pager
/// capsules, code plates, and floating update bars.
List<BoxShadow> folioCardShadows(BistreThemeData theme) => _cachedElevation(
  theme,
  2,
  (dark, _) => _ambientPair(
    theme,
    near: (dark ? 0.36 : 0.075, dark ? 3 : 2.5, 1),
    far: (dark ? 0.44 : 0.085, dark ? 14 : 11, -2, dark ? 5 : 4),
  ),
);

/// Warm sculpted satin-bronze vertical sheen for primary tactile seals
/// (New Chat medallion, circular Send key, Update/Connect buttons).
/// Returns `null` in `reducedEffects` / High Contrast.
LinearGradient? satinBronzeGradient(
  BistreThemeData theme, {
  Color? baseColor,
  bool hovered = false,
  bool pressed = false,
}) {
  if (theme.reducedEffects) return null;
  final base = baseColor ?? theme.accentWax;
  final topLift = pressed ? 0.02 : (hovered ? 0.19 : 0.15);
  final botShade = pressed ? 0.22 : (hovered ? 0.10 : 0.15);
  final hi = Color.lerp(
    base,
    theme.isDark ? const Color(0xFFFFF6E8) : const Color(0xFFFDF3E2),
    topLift,
  )!;
  final lo = Color.lerp(
    base,
    theme.isDark ? const Color(0xFF4A2B0E) : const Color(0xFF3E2008),
    botShade,
  )!;
  return LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: <Color>[hi, base, lo],
    stops: const <double>[0.0, 0.52, 1.0],
  );
}

/// Warm tactile contact + lift shadow for sculpted satin-bronze controls.
List<BoxShadow> satinBronzeShadows(BistreThemeData theme) => _cachedElevation(
  theme,
  3,
  extraColor: theme.accentWax.toARGB32(),
  (dark, _) {
    final shadowInk = dark
        ? theme.scrim
        : Color.lerp(theme.accentWax, theme.inkPrimary, 0.45)!;
    return <BoxShadow>[
      BoxShadow(
        color: shadowInk.withValues(alpha: dark ? 0.42 : 0.20),
        blurRadius: 2.5,
        offset: const Offset(0, 1),
      ),
      BoxShadow(
        color: shadowInk.withValues(alpha: dark ? 0.48 : 0.26),
        blurRadius: 9,
        spreadRadius: -1.5,
        offset: const Offset(0, 3.5),
      ),
    ];
  },
);

/// Recessed warm-sand well fill for inlaid controls (header twin pill,
/// Thought chip, Search wells, and inline code).
Color folioRecessedFill(BistreThemeData theme, {Color? host}) {
  final base = host ?? theme.bgCanvas;
  if (theme.reducedEffects) return theme.bgSurface;
  return theme.isDark
      ? theme.recessedSurfaceOn(base, darkDepth: 0.34)
      : BistreHsv.blendOver(theme.bgSurface.withValues(alpha: 0.62), base);
}

/// Soft downward bar shadow cast by the top workspace header over scrolling sheets.
List<BoxShadow> folioHeaderCastShadows(BistreThemeData theme) =>
    _cachedElevation(
      theme,
      5,
      (dark, tint) => <BoxShadow>[
        BoxShadow(
          color: tint.withValues(alpha: dark ? 0.32 : 0.055),
          blurRadius: 8,
          offset: const Offset(0, 2),
        ),
      ],
    );

/// Deep symmetrical 3D elevation cast by the raised center Floating Folio Sheet
/// onto the surrounding antique-linen desk (left sidebar and right inspector rail).
List<BoxShadow> folioSheetShadows(BistreThemeData theme) => _cachedElevation(
  theme,
  4,
  (dark, tint) => <BoxShadow>[
    BoxShadow(color: tint.withValues(alpha: dark ? 0.48 : 0.09), blurRadius: 3),
    BoxShadow(
      color: tint.withValues(alpha: dark ? 0.56 : 0.105),
      blurRadius: 18,
      spreadRadius: -1,
      offset: const Offset(0, 2),
    ),
    BoxShadow(
      color: tint.withValues(alpha: dark ? 0.62 : 0.09),
      blurRadius: 32,
      spreadRadius: -4,
      offset: const Offset(0, 6),
    ),
  ],
);

/// Raised rounded-top Floating Folio Sheet resting over the antique-linen desk.
Widget folioFloatingSheet(
  BistreThemeData theme, {
  required EdgeInsetsGeometry padding,
  required Widget child,
}) {
  const outer = BorderRadius.vertical(top: Radius.circular(14));
  const inner = BorderRadius.vertical(top: Radius.circular(13));
  final rim = theme.reducedEffects ? theme.borderControl : theme.borderHairline;
  return Padding(
    padding: padding,
    child: DecoratedBox(
      decoration: BoxDecoration(
        color: theme.bgCanvas,
        borderRadius: outer,
        border: Border.all(color: rim),
        boxShadow: folioSheetShadows(theme),
      ),
      child: ClipRRect(borderRadius: inner, child: child),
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
