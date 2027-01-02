import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../controls/bistre_focus_ring.dart' show calibratedFocusRingShadows;
import 'bistre_atelier_materials.dart';
import 'bistre_theme.dart';

export 'bistre_atelier_materials.dart';
export 'bistre_viewport.dart';

/// Dual-focus ring widths (W3C C40 / G195).
const double kDualFocusInnerWidth = 1.5, kDualFocusOuterWidth = 2.0;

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

/// Tactile letterpress bottom lip bevel for shortcut keycaps (empty in High Contrast).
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
      ? theme.accentWax.withValues(alpha: theme.isDark ? 0.62 : 0.42)
      : (theme.isDark ? const Color(0xFF14100C) : const Color(0xFFC5B49C))
            .withValues(alpha: theme.isDark ? 0.85 : 0.92);
  final dropColor = (theme.isDark ? theme.scrim : const Color(0xFF3A2512))
      .withValues(alpha: theme.isDark ? 0.44 : 0.14);
  return _cachePut(
    _keycapBevelCache,
    key,
    List<BoxShadow>.unmodifiable(<BoxShadow>[
      BoxShadow(color: lipColor, offset: const Offset(0, 2.0)),
      BoxShadow(
        color: dropColor,
        blurRadius: 3.0,
        offset: const Offset(0, 2.8),
      ),
    ]),
  );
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

/// Layered warm 4-tier exponential 3D tactile paper elevation for the Author
/// Inquiry Card, Drafting Deck, Onboarding gallery card, Floating Update Pill,
/// and popovers (empty in `reducedEffects`).
List<BoxShadow> folioFloatingShadows(
  BistreThemeData theme, {
  bool focused = false,
}) => _cachedElevation(
  theme,
  0,
  focused: focused,
  extraColor: theme.accentBrass.toARGB32(),
  (dark, _) {
    final tint = dark ? const Color(0xFF14100C) : const Color(0xFF3A2512);
    return <BoxShadow>[
      BoxShadow(
        color: tint.withValues(alpha: dark ? 0.58 : 0.14),
        blurRadius: 2.0,
        offset: const Offset(0, 1.0),
      ),
      BoxShadow(
        color: tint.withValues(alpha: dark ? 0.54 : 0.12),
        blurRadius: dark ? 8 : 7,
        spreadRadius: -0.8,
        offset: Offset(0, dark ? 3.5 : 3.0),
      ),
      BoxShadow(
        color: tint.withValues(alpha: dark ? 0.58 : 0.13),
        blurRadius: dark ? 20 : 18,
        spreadRadius: -2.0,
        offset: Offset(0, dark ? 9 : 8),
      ),
      BoxShadow(
        color: tint.withValues(alpha: dark ? 0.52 : 0.105),
        blurRadius: dark ? 38 : 34,
        spreadRadius: -4.5,
        offset: Offset(0, dark ? 18 : 16),
      ),
      if (focused)
        BoxShadow(
          color: theme.accentBrass.withValues(alpha: dark ? 0.42 : 0.30),
          spreadRadius: 1.5,
        ),
    ];
  },
);

/// Architectural 4-tier elevation shadow for Command Palette, Shortcuts Overlay,
/// and Composer trigger popovers (empty in `reducedEffects`).
List<BoxShadow> paletteElevatedShadows(BistreThemeData theme) =>
    _cachedElevation(theme, 1, (dark, _) {
      final tint = dark ? const Color(0xFF14100C) : const Color(0xFF3A2512);
      return <BoxShadow>[
        BoxShadow(
          color: tint.withValues(alpha: dark ? 0.56 : 0.14),
          blurRadius: 2.5,
          offset: const Offset(0, 1.2),
        ),
        BoxShadow(
          color: tint.withValues(alpha: dark ? 0.54 : 0.12),
          blurRadius: 10,
          spreadRadius: -1,
          offset: const Offset(0, 4.5),
        ),
        BoxShadow(
          color: tint.withValues(alpha: dark ? 0.58 : 0.14),
          blurRadius: 24,
          spreadRadius: -2.5,
          offset: Offset(0, dark ? 11 : 10),
        ),
        BoxShadow(
          color: tint.withValues(alpha: dark ? 0.52 : 0.11),
          blurRadius: 44,
          spreadRadius: -5,
          offset: Offset(0, dark ? 22 : 20),
        ),
      ];
    });

/// Tactile 4-tier sculpted slab elevation for Settings cards, Provider cards,
/// active sidebar & branch cards, branch pager capsules, and Studio cards.
List<BoxShadow> folioCardShadows(BistreThemeData theme) =>
    _cachedElevation(theme, 2, (dark, _) {
      final tint = dark ? const Color(0xFF14100C) : const Color(0xFF3A2512);
      return <BoxShadow>[
        BoxShadow(
          color: tint.withValues(alpha: dark ? 0.52 : 0.14),
          blurRadius: 1.8,
          offset: const Offset(0, 1.0),
        ),
        BoxShadow(
          color: tint.withValues(alpha: dark ? 0.48 : 0.11),
          blurRadius: dark ? 6.5 : 5.5,
          spreadRadius: -0.8,
          offset: Offset(0, dark ? 3.0 : 2.5),
        ),
        BoxShadow(
          color: tint.withValues(alpha: dark ? 0.50 : 0.105),
          blurRadius: dark ? 15 : 13,
          spreadRadius: -1.8,
          offset: Offset(0, dark ? 6.5 : 5.5),
        ),
        BoxShadow(
          color: tint.withValues(alpha: dark ? 0.42 : 0.08),
          blurRadius: dark ? 26 : 22,
          spreadRadius: -3.5,
          offset: Offset(0, dark ? 12 : 10),
        ),
      ];
    });

/// Warm milled metallic 3D satin-bronze top-face gradient for primary tactile
/// keycaps (Connect, Update, Add provider, New Chat, Approve).
/// Anisotropic satin-bronze lighting with champagne top highlight, deep burnished
/// core, and warm reflected bounce right above the grounded base bevel.
/// Returns `null` in `reducedEffects` / High Contrast.
LinearGradient? satinBronzeGradient(
  BistreThemeData theme, {
  Color? baseColor,
  bool hovered = false,
  bool pressed = false,
}) {
  if (theme.reducedEffects) return null;
  final base = baseColor ?? theme.accentWax;
  final topLift = pressed ? 0.02 : (hovered ? 0.28 : 0.22);
  final upperLift = pressed ? 0.0 : (hovered ? 0.14 : 0.09);
  final botShade = pressed ? 0.26 : (hovered ? 0.16 : 0.20);
  final top = pressed
      ? Color.lerp(base, const Color(0xFF2E1505), 0.06)!
      : Color.lerp(
          base,
          theme.isDark ? const Color(0xFFFFF6E4) : const Color(0xFFFFF0D4),
          topLift,
        )!;
  final upper = pressed
      ? base
      : Color.lerp(
          base,
          theme.isDark ? const Color(0xFFF6D9AE) : const Color(0xFFF2CE9C),
          upperLift,
        )!;
  final lower = Color.lerp(
    base,
    theme.isDark ? const Color(0xFF3A1E08) : const Color(0xFF301504),
    botShade,
  )!;
  final bounce = Color.lerp(
    lower,
    theme.isDark ? const Color(0xFFC69354) : const Color(0xFF9F6530),
    pressed ? 0.04 : 0.16,
  )!;
  return LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: <Color>[top, upper, base, lower, bounce],
    stops: const <double>[0.0, 0.18, 0.54, 0.88, 1.0],
  );
}

/// Physical pushable 3D satin-bronze keycap shadows: a crisp unblurred `2.5 px`
/// machined-bronze lower thickness wall + tight contact occlusion + soft ambient drop.
List<BoxShadow> satinBronzeShadows(BistreThemeData theme, {Color? baseColor}) =>
    _cachedElevation(
      theme,
      3,
      extraColor: (baseColor ?? theme.accentWax).toARGB32(),
      (dark, _) {
        final base = baseColor ?? theme.accentWax;
        final plinth = Color.lerp(
          base,
          dark ? const Color(0xFF1A0D04) : const Color(0xFF2C1405),
          dark ? 0.56 : 0.46,
        )!;
        final shadowInk = dark
            ? theme.scrim
            : Color.lerp(base, theme.inkPrimary, 0.55)!;
        return <BoxShadow>[
          BoxShadow(color: plinth, offset: const Offset(0, 2.5)),
          BoxShadow(
            color: shadowInk.withValues(alpha: dark ? 0.52 : 0.26),
            blurRadius: 3.0,
            offset: const Offset(0, 3.2),
          ),
          BoxShadow(
            color: shadowInk.withValues(alpha: dark ? 0.48 : 0.22),
            blurRadius: 10.0,
            spreadRadius: -1.5,
            offset: const Offset(0, 6.0),
          ),
        ];
      },
    );

/// Compressed physical shadow when a milled bronze keycap is depressed flush.
List<BoxShadow> satinBronzePressedShadows(
  BistreThemeData theme, {
  Color? baseColor,
}) => _cachedElevation(
  theme,
  6,
  extraColor: (baseColor ?? theme.accentWax).toARGB32(),
  (dark, _) {
    final base = baseColor ?? theme.accentWax;
    final plinth = Color.lerp(
      base,
      dark ? const Color(0xFF1A0D04) : const Color(0xFF2C1405),
      dark ? 0.56 : 0.46,
    )!;
    final shadowInk = dark
        ? theme.scrim
        : Color.lerp(base, theme.inkPrimary, 0.55)!;
    return <BoxShadow>[
      BoxShadow(color: plinth, offset: const Offset(0, 0.5)),
      BoxShadow(
        color: shadowInk.withValues(alpha: dark ? 0.42 : 0.24),
        blurRadius: 1.8,
        offset: const Offset(0, 0.8),
      ),
    ];
  },
);

/// Physical pushable 3D porcelain/walnut keycap shadows for interactive secondary
/// buttons, active segmented pills, chips, and floating keycap controls:
/// solid unblurred `2.0 px` chiseled lower plinth + contact occlusion + soft ambient drop.
List<BoxShadow> folioKeycapShadows(
  BistreThemeData theme, {
  Color? plinthTint,
}) => _cachedElevation(theme, 8, extraColor: plinthTint?.toARGB32() ?? 0, (
  dark,
  tint,
) {
  final defaultPlinth = dark
      ? const Color(0xFF14100C)
      : const Color(0xFFCBBBA4);
  final plinth = plinthTint != null
      ? Color.lerp(defaultPlinth, plinthTint, dark ? 0.36 : 0.30)!
      : defaultPlinth;
  return <BoxShadow>[
    BoxShadow(color: plinth, offset: const Offset(0, 2.0)),
    BoxShadow(
      color: tint.withValues(alpha: dark ? 0.46 : 0.13),
      blurRadius: 2.5,
      offset: const Offset(0, 2.6),
    ),
    BoxShadow(
      color: tint.withValues(alpha: dark ? 0.42 : 0.095),
      blurRadius: 8.5,
      spreadRadius: -1.2,
      offset: const Offset(0, 4.8),
    ),
  ];
});

/// Compressed tactile contact shadow when a sculpted porcelain keycap is depressed flush.
List<BoxShadow> folioCardPressedShadows(
  BistreThemeData theme, {
  Color? plinthTint,
}) => _cachedElevation(theme, 7, extraColor: plinthTint?.toARGB32() ?? 0, (
  dark,
  tint,
) {
  final defaultPlinth = dark
      ? const Color(0xFF14100C)
      : const Color(0xFFCBBBA4);
  final plinth = plinthTint != null
      ? Color.lerp(defaultPlinth, plinthTint, dark ? 0.36 : 0.30)!
      : defaultPlinth;
  return <BoxShadow>[
    BoxShadow(color: plinth, offset: const Offset(0, 0.5)),
    BoxShadow(
      color: tint.withValues(alpha: dark ? 0.38 : 0.12),
      blurRadius: 1.8,
      offset: const Offset(0, 0.8),
    ),
  ];
});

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

/// Continuous scroll-coupled cast shadow for top headers (`depthFraction` in `0..1`):
/// flush (`empty`) at scroll `0`, scaling smoothly into a grounded drop shadow as
/// content scrolls underneath the header.
List<BoxShadow> folioScrollHeaderCastShadows(
  BistreThemeData theme,
  double depthFraction,
) {
  final t = depthFraction.clamp(0.0, 1.0);
  if (theme.reducedEffects || t <= 0.005) return const <BoxShadow>[];
  final dark = theme.isDark;
  final tint = dark ? theme.scrim : theme.inkPrimary;
  return <BoxShadow>[
    BoxShadow(
      color: tint.withValues(alpha: (dark ? 0.34 : 0.068) * t),
      blurRadius: 3.0 + 7.0 * t,
      offset: Offset(0, 1.0 + 1.5 * t),
    ),
  ];
}

/// Deep symmetrical 3D elevation cast by the raised center Floating Folio Sheet
/// onto the surrounding antique-linen desk (left sidebar and right inspector rail).
List<BoxShadow> folioSheetShadows(BistreThemeData theme) => _cachedElevation(
  theme,
  4,
  (dark, tint) => <BoxShadow>[
    BoxShadow(
      color: tint.withValues(alpha: dark ? 0.52 : 0.13),
      blurRadius: 4,
      offset: const Offset(0, 1),
    ),
    BoxShadow(
      color: tint.withValues(alpha: dark ? 0.58 : 0.15),
      blurRadius: 22,
      spreadRadius: -1,
      offset: const Offset(0, 3),
    ),
    BoxShadow(
      color: tint.withValues(alpha: dark ? 0.50 : 0.11),
      blurRadius: 38,
      spreadRadius: -2,
      offset: const Offset(0, 8),
    ),
  ],
);

/// Calibrated surface border color: keeps High Contrast opaque and softens dark
/// decorative card outlines so Night mode reads as candlelit depth, not wireframes.
Color folioBorderColor(BistreThemeData theme, {bool soft = true}) {
  if (theme.reducedEffects) return theme.borderControl;
  if (!soft || !theme.isDark) return theme.borderHairline;
  return theme.borderHairline.withValues(alpha: theme.borderHairline.a * 0.42);
}

/// Unified lifted active card decoration (sidebar thread, assistant, settings tab,
/// branch node, palette row) with multi-layer 3D cardstock elevation and backlit
/// warm amber studio bloom in Dark mode.
BoxDecoration folioActiveCardDecoration(
  BistreThemeData theme, {
  BorderRadius? radius,
  Color? fill,
}) {
  final base = fill ?? theme.bgElevated;
  final Gradient? gradient = theme.reducedEffects
      ? null
      : theme.isDark
      ? LinearGradient(
          begin: AlignmentDirectional.centerStart,
          end: AlignmentDirectional.centerEnd,
          colors: <Color>[
            BistreHsv.blendOver(
              theme.accentBrass.withValues(alpha: 0.28),
              Color.lerp(base, const Color(0xFF473728), 0.26)!,
            ),
            BistreHsv.blendOver(
              theme.accentWax.withValues(alpha: 0.10),
              Color.lerp(base, const Color(0xFF332920), 0.14)!,
            ),
            Color.lerp(base, const Color(0xFF1D1813), 0.22)!,
          ],
          stops: const <double>[0.0, 0.36, 1.0],
        )
      : folioCardSurfaceGradient(theme, base: fill);
  return BoxDecoration(
    color: theme.reducedEffects ? base : null,
    gradient: gradient,
    borderRadius: radius ?? BistreRadius.card,
    border: Border.all(
      color: theme.reducedEffects
          ? theme.borderControl
          : (theme.isDark
                ? theme.accentBrass.withValues(alpha: 0.38)
                : theme.borderHairline),
    ),
    boxShadow: folioCardShadows(theme),
  );
}

/// Sculpted vertical inset brushed-bronze jewel bookmark bar for active cards.
Widget folioBookmarkBar(
  BistreThemeData theme, {
  double width = 3.0,
  double height = 24.0,
}) => SizedBox(
  width: width,
  height: height,
  child: DecoratedBox(
    decoration: BoxDecoration(
      color: theme.reducedEffects ? theme.accentWax : null,
      gradient: theme.reducedEffects
          ? null
          : LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: theme.isDark
                  ? <Color>[
                      const Color(0xFFFFF0D2),
                      theme.accentBrass,
                      const Color(0xFFAA7436),
                    ]
                  : <Color>[
                      const Color(0xFFC28546),
                      theme.accentWax,
                      const Color(0xFF5D3310),
                    ],
            ),
      borderRadius: BistreRadius.full,
      boxShadow: theme.reducedEffects
          ? null
          : <BoxShadow>[
              if (theme.isDark)
                BoxShadow(
                  color: theme.accentBrass.withValues(alpha: 0.42),
                  blurRadius: 6,
                ),
            ],
    ),
  ),
);

/// Subtle 1 px top-edge candlelit specular sheen for elevated dark/light sheets.
Widget folioTopRimOverlay(
  BistreThemeData theme, {
  required Widget child,
  double inset = 12.0,
}) {
  if (theme.reducedEffects) return child;
  final sheen = theme.isDark
      ? theme.accentBrass.withValues(alpha: 0.34)
      : const Color(0xFFFFFFFF).withValues(alpha: 0.72);
  return Stack(
    alignment: AlignmentDirectional.center,
    fit: StackFit.passthrough,
    children: [
      child,
      PositionedDirectional(
        top: 0,
        start: inset,
        end: inset,
        height: 1.0,
        child: IgnorePointer(
          child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: <Color>[
                  sheen.withValues(alpha: 0),
                  sheen,
                  sheen.withValues(alpha: 0),
                ],
                stops: const <double>[0.0, 0.5, 1.0],
              ),
            ),
          ),
        ),
      ),
    ],
  );
}

/// Wraps [child] with an inset vertical brushed-bronze bookmark bar when [active].
Widget folioBookmarkedChild(
  BistreThemeData theme, {
  required bool active,
  required Widget child,
  double start = 3.5,
  double vInset = 6.0,
}) => active
    ? Stack(
        alignment: AlignmentDirectional.centerStart,
        children: [
          PositionedDirectional(
            start: start,
            top: vInset,
            bottom: vInset,
            child: IgnorePointer(
              child: folioBookmarkBar(theme, height: double.infinity),
            ),
          ),
          child,
        ],
      )
    : child;

/// Sculpted rounded icon plaque with subtle bronze wash when [accented] or
/// recessed antique-linen well at rest.
Widget folioIconPlaque(
  BistreThemeData theme, {
  required double size,
  required Widget child,
  bool accented = false,
  Color? host,
  BorderRadius radius = BistreRadius.control,
}) => folioTonePill(
  theme,
  tone: accented ? theme.accentWax : null,
  host: host,
  radius: radius,
  padding: EdgeInsets.zero,
  child: SizedBox.square(
    dimension: size,
    child: Center(child: child),
  ),
);

/// Sculpted tinted status or seal capsule pill (flat with `borderControl` in High Contrast).
Widget folioTonePill(
  BistreThemeData theme, {
  required Color? tone,
  required EdgeInsetsGeometry padding,
  required Widget child,
  Color? host,
  BorderRadius radius = BistreRadius.full,
}) {
  final base = host ?? theme.bgElevated;
  final bg = theme.reducedEffects
      ? theme.bgSurface
      : tone != null
      ? theme.surfaceWash(
          tone,
          darkAlpha: 0.16,
          lightAlpha: 0.10,
          blendOver: base,
        )
      : folioRecessedFill(theme, host: base);
  final border = theme.reducedEffects
      ? theme.borderControl
      : tone != null
      ? tone.withValues(alpha: theme.isDark ? 0.32 : 0.24)
      : folioBorderColor(theme);
  return DecoratedBox(
    decoration: BoxDecoration(
      color: bg,
      borderRadius: radius,
      border: Border.all(color: border),
    ),
    child: Padding(padding: padding, child: child),
  );
}

/// Clipped lifted 3D cardstock slab with domed gradient, multi-layer elevation,
/// and continuous superellipse directional 3D bevel rim.
Widget folioLiftedFrame(
  BistreThemeData theme, {
  Key? key,
  required Widget child,
  double radius = BistreRadius.r10,
  Color? fill,
  Color? borderColor,
  List<BoxShadow>? shadows,
  double rimInset = 14.0,
}) {
  final rad = BorderRadius.all(Radius.circular(radius));
  final innerRad = BorderRadius.all(Radius.circular(math.max(0, radius - 1)));
  return DecoratedBox(
    key: key,
    decoration: BoxDecoration(
      color: theme.reducedEffects ? (fill ?? theme.bgElevated) : null,
      gradient: folioCardSurfaceGradient(theme, base: fill),
      borderRadius: rad,
      border: Border.all(color: borderColor ?? folioBorderColor(theme)),
      boxShadow: shadows ?? folioCardShadows(theme),
    ),
    child: ClipRRect(
      borderRadius: innerRad,
      child: Folio3DBevelOverlay(radius: innerRad, child: child),
    ),
  );
}

/// Raised continuous-curvature Floating Folio Sheet resting in 3D space over
/// the micro-grain linen or oiled-walnut desk.
Widget folioFloatingSheet(
  BistreThemeData theme, {
  required EdgeInsetsGeometry padding,
  required Widget child,
}) {
  const outer = BorderRadius.vertical(top: Radius.circular(16));
  const inner = BorderRadius.vertical(top: Radius.circular(15));
  return Padding(
    padding: padding,
    child: DecoratedBox(
      decoration: ShapeDecoration(
        color: theme.bgCanvas,
        shape: RoundedSuperellipseBorder(
          borderRadius: outer,
          side: BorderSide(color: folioBorderColor(theme)),
        ),
        shadows: folioSheetShadows(theme),
      ),
      child: ClipRSuperellipse(
        borderRadius: inner,
        child: Folio3DBevelOverlay(
          radius: inner,
          topOnly: true,
          superellipse: true,
          child: BistrePaperAtmosphere(
            baseColor: theme.bgCanvas,
            vignette: false,
            subtle: true,
            child: child,
          ),
        ),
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
