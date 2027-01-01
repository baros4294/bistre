import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import 'bistre_decorations.dart';
import 'bistre_theme.dart';

export 'bistre_sculpt_painters.dart';

/// Subtle tactile cotton-rag paper / oiled-walnut studio atmosphere painted
/// behind the Desk, Floating Folio Sheet, Onboarding, and lifted sheets
/// (`RepaintBoundary`-isolated, zero per-frame allocations, bypassed in HC).
class BistrePaperAtmosphere extends StatelessWidget {
  const BistrePaperAtmosphere({
    super.key,
    required this.child,
    this.baseColor,
    this.vignette = true,
    this.subtle = false,
  });

  final Widget child;
  final Color? baseColor;
  final bool vignette;
  final bool subtle;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final bg = baseColor ?? theme.bgSurface;
    if (theme.reducedEffects) {
      return ColoredBox(color: bg, child: child);
    }
    return Stack(
      fit: StackFit.passthrough,
      children: [
        Positioned.fill(
          child: RepaintBoundary(
            child: IgnorePointer(
              child: CustomPaint(
                painter: _PaperLinenPainter(
                  baseColor: bg,
                  isDark: theme.isDark,
                  accent: theme.accentBrass,
                  vignette: vignette,
                  subtle: subtle,
                ),
              ),
            ),
          ),
        ),
        child,
      ],
    );
  }
}

class _PaperLinenPainter extends CustomPainter {
  const _PaperLinenPainter({
    required this.baseColor,
    required this.isDark,
    required this.accent,
    required this.vignette,
    required this.subtle,
  });

  final Color baseColor;
  final bool isDark;
  final Color accent;
  final bool vignette;
  final bool subtle;

  // Deterministic scattered cotton-rag fiber specs (normalized tile offsets).
  static final List<(double, double, double, bool)> _kFibers = _buildFibers();

  static List<(double, double, double, bool)> _buildFibers() {
    final rng = math.Random(4294);
    return List<(double, double, double, bool)>.unmodifiable(
      List.generate(
        56,
        (_) => (
          rng.nextDouble(),
          rng.nextDouble(),
          2.0 + rng.nextDouble() * 5.0,
          rng.nextBool(),
        ),
      ),
    );
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final rect = Offset.zero & size;
    canvas.drawRect(rect, Paint()..color = baseColor);

    if (vignette) {
      final glowCenter = Offset(size.width * 0.5, size.height * 0.12);
      final glowRadius = math.max(size.width, size.height) * 0.90;
      final glowColor = isDark
          ? accent.withValues(alpha: 0.065)
          : const Color(0xFFFFFFFF).withValues(alpha: 0.42);
      final edgeShade = isDark
          ? const Color(0xFF15120F).withValues(alpha: 0.14)
          : const Color(0xFF3E2916).withValues(alpha: 0.065);
      canvas.drawRect(
        rect,
        Paint()
          ..shader = RadialGradient(
            center: Alignment(
              (glowCenter.dx / size.width) * 2 - 1,
              (glowCenter.dy / size.height) * 2 - 1,
            ),
            radius: glowRadius / math.max(size.width, size.height),
            colors: <Color>[
              glowColor,
              baseColor.withValues(alpha: 0),
              edgeShade,
            ],
            stops: const <double>[0.0, 0.54, 1.0],
          ).createShader(rect),
      );
    }

    // Fine organic woven cotton-rag fibers (subtle multi-scale weave + flecks).
    final fiberInk = isDark ? const Color(0xFFEAD7B8) : const Color(0xFF533B24);
    final strength = subtle ? 0.55 : 1.0;
    final weave = Paint()..strokeWidth = 0.6;
    const tile = 96.0;
    final cols = (size.width / tile).ceil();
    final rows = (size.height / tile).ceil();

    weave.color = fiberInk.withValues(
      alpha: (isDark ? 0.015 : 0.020) * strength,
    );
    for (var y = 0.0; y < size.height; y += 8.0) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), weave);
    }
    weave.color = fiberInk.withValues(
      alpha: (isDark ? 0.010 : 0.014) * strength,
    );
    for (var x = 0.0; x < size.width; x += 8.0) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), weave);
    }

    final fleckDark = Paint()
      ..strokeWidth = 0.75
      ..strokeCap = StrokeCap.round
      ..color = fiberInk.withValues(alpha: (isDark ? 0.022 : 0.032) * strength);
    final fleckLight = Paint()
      ..strokeWidth = 0.75
      ..strokeCap = StrokeCap.round
      ..color = const Color(0xFFFFFFFF)
          .withValues(alpha: (isDark ? 0.016 : 0.065) * strength);

    for (var r = 0; r < rows; r++) {
      final by = r * tile;
      for (var c = 0; c < cols; c++) {
        final bx = c * tile;
        for (final (fx, fy, len, horiz) in _kFibers) {
          final px = bx + fx * tile;
          final py = by + fy * tile;
          if (px > size.width || py > size.height) continue;
          final p = horiz ? fleckDark : fleckLight;
          final end = horiz
              ? Offset(px + len, py + 0.5)
              : Offset(px + 0.5, py + len);
          canvas.drawLine(Offset(px, py), end, p);
        }
      }
    }
  }

  @override
  bool shouldRepaint(_PaperLinenPainter old) =>
      old.baseColor != baseColor ||
      old.isDark != isDark ||
      old.accent != accent ||
      old.vignette != vignette ||
      old.subtle != subtle;
}

/// Physical overhead cardstock / oiled-walnut surface dome gradient for lifted
/// slabs (returns `null` in High Contrast / `reducedEffects`).
LinearGradient? folioCardSurfaceGradient(BistreThemeData theme, {Color? base}) {
  if (theme.reducedEffects) return null;
  final c = base ?? theme.bgElevated;
  final top = theme.isDark
      ? Color.lerp(c, const Color(0xFF45392E), 0.22)!
      : Color.lerp(c, const Color(0xFFFFFFFF), 0.55)!;
  final bottom = theme.isDark
      ? Color.lerp(c, const Color(0xFF191511), 0.24)!
      : Color.lerp(c, const Color(0xFFE5DAC8), 0.26)!;
  return LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: <Color>[top, c, bottom],
    stops: const <double>[0.0, 0.36, 1.0],
  );
}

/// True 3D domed radial metallic bronze sheen for circular seals (Send orb,
/// New chat button, User avatar coin, Stop orb).
RadialGradient? satinBronzeOrbGradient(
  BistreThemeData theme, {
  Color? baseColor,
  bool hovered = false,
  bool pressed = false,
}) {
  if (theme.reducedEffects) return null;
  final base = baseColor ?? theme.accentWax;
  final spec = Color.lerp(
    base,
    theme.isDark ? const Color(0xFFFFF8E8) : const Color(0xFFFFF0D4),
    pressed ? 0.16 : (hovered ? 0.54 : 0.46),
  )!;
  final mid = Color.lerp(
    base,
    theme.isDark ? const Color(0xFFF3CFA0) : const Color(0xFFD99E5F),
    pressed ? 0.0 : 0.16,
  )!;
  final deep = Color.lerp(
    base,
    theme.isDark ? const Color(0xFF4E2D10) : const Color(0xFF3E1F08),
    pressed ? 0.38 : 0.32,
  )!;
  return RadialGradient(
    center: const Alignment(-0.32, -0.38),
    radius: 0.94,
    colors: <Color>[spec, mid, base, deep],
    stops: const <double>[0.0, 0.32, 0.68, 1.0],
  );
}

/// Recessed pressed-into-paper well decoration for BoxDecoration-only callers.
BoxDecoration folioRecessedWellDecoration(
  BistreThemeData theme, {
  BorderRadius? radius,
  Color? fill,
  Color? borderColor,
  List<BoxShadow>? boxShadow,
}) {
  final bg = fill ?? folioRecessedFill(theme);
  final rad = radius ?? BistreRadius.card;
  final border = borderColor ?? folioBorderColor(theme);
  if (theme.reducedEffects) {
    return BoxDecoration(
      color: bg,
      borderRadius: rad,
      border: Border.all(color: border),
      boxShadow: boxShadow,
    );
  }
  final topShade = Color.lerp(
    bg,
    theme.isDark ? const Color(0xFF15120F) : const Color(0xFF3A2616),
    theme.isDark ? 0.24 : 0.085,
  )!;
  final bottomLift = Color.lerp(
    bg,
    theme.isDark ? const Color(0xFF3E3328) : const Color(0xFFFFFFFF),
    theme.isDark ? 0.14 : 0.42,
  )!;
  return BoxDecoration(
    gradient: LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      colors: <Color>[topShade, bg, bottomLift],
      stops: const <double>[0.0, 0.28, 1.0],
    ),
    borderRadius: rad,
    border: Border.all(color: border),
    boxShadow: boxShadow,
  );
}

/// Deep carved walnut-espresso recessed track decoration.
BoxDecoration folioWalnutTrackDecoration(
  BistreThemeData theme, {
  BorderRadius? radius,
}) {
  final rad = radius ?? BistreRadius.card;
  if (theme.reducedEffects) {
    return BoxDecoration(
      color: theme.bgSurface,
      borderRadius: rad,
      border: Border.all(color: theme.borderControl),
    );
  }
  return BoxDecoration(
    gradient: LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      colors: theme.isDark
          ? const <Color>[
              Color(0xFF171310),
              Color(0xFF1E1914),
              Color(0xFF251E18),
            ]
          : const <Color>[
              Color(0xFF3E281A),
              Color(0xFF543926),
              Color(0xFF664833),
            ],
      stops: const <double>[0.0, 0.45, 1.0],
    ),
    borderRadius: rad,
    border: Border.all(
      color: theme.isDark ? const Color(0xFF3C2F22) : const Color(0xFF321E12),
    ),
    boxShadow: <BoxShadow>[
      BoxShadow(
        color: (theme.isDark ? theme.scrim : const Color(0xFF2B180B))
            .withValues(alpha: theme.isDark ? 0.45 : 0.18),
        blurRadius: 5,
        offset: const Offset(0, 1.5),
      ),
    ],
  );
}

/// Architectural double-line filigree 3D frame wrapping Bistre's signature modal
/// cards (Tool Approval, Command Palette, Assistant Editor).
Widget folioFiligreeFrame(
  BistreThemeData theme, {
  Key? key,
  required Widget child,
  double radius = BistreRadius.r14,
  Color? fill,
  List<BoxShadow>? shadows,
  double inset = 4.0,
}) {
  final outerRadius = BorderRadius.all(Radius.circular(radius));
  final innerRadius = BorderRadius.all(
    Radius.circular(math.max(2.0, radius - inset)),
  );
  final outerBorder = theme.reducedEffects
      ? theme.borderControl
      : BistreHsv.blendOver(
          theme.accentWax.withValues(alpha: theme.isDark ? 0.36 : 0.26),
          folioBorderColor(theme),
        );
  final innerHairline = theme.isDark
      ? theme.accentBrass.withValues(alpha: 0.26)
      : theme.accentWax.withValues(alpha: 0.24);
  Widget framed = ClipRRect(
    borderRadius: BorderRadius.all(Radius.circular(math.max(0, radius - 1))),
    child: Folio3DBevelOverlay(
      radius: BorderRadius.all(Radius.circular(math.max(0, radius - 1))),
      child: child,
    ),
  );
  if (!theme.reducedEffects) {
    framed = Stack(
      fit: StackFit.passthrough,
      children: [
        framed,
        Positioned.fill(
          child: IgnorePointer(
            child: Padding(
              padding: EdgeInsetsDirectional.all(inset),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: innerRadius,
                  border: Border.all(color: innerHairline, width: 0.9),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
  return DecoratedBox(
    key: key,
    decoration: BoxDecoration(
      color: theme.reducedEffects ? (fill ?? theme.bgElevated) : null,
      gradient: folioCardSurfaceGradient(theme, base: fill),
      borderRadius: outerRadius,
      border: Border.all(color: outerBorder),
      boxShadow: shadows ?? folioFloatingShadows(theme),
    ),
    child: framed,
  );
}

/// Sculpted 3D domed circular antique-brass medallion plaque for signature headers.
Widget folioBrassMedallion(
  BistreThemeData theme, {
  required Widget child,
  double size = 34.0,
}) {
  if (theme.reducedEffects) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.bgSurface,
        shape: BoxShape.circle,
        border: Border.all(color: theme.borderControl),
      ),
      child: SizedBox.square(
        dimension: size,
        child: Center(child: child),
      ),
    );
  }
  return DecoratedBox(
    decoration: BoxDecoration(
      shape: BoxShape.circle,
      gradient: RadialGradient(
        center: const Alignment(-0.34, -0.38),
        radius: 0.92,
        colors: theme.isDark
            ? const <Color>[
                Color(0xFF9C7242),
                Color(0xFF634220),
                Color(0xFF2D1C0E),
              ]
            : const <Color>[
                Color(0xFFFFF0CF),
                Color(0xFFE0B173),
                Color(0xFFA06A31),
              ],
      ),
      border: Border.all(
        color: theme.isDark ? const Color(0xFFC89962) : const Color(0xFF7D5023),
        width: 1.15,
      ),
      boxShadow: <BoxShadow>[
        BoxShadow(
          color: (theme.isDark ? theme.scrim : const Color(0xFF3E230E))
              .withValues(alpha: theme.isDark ? 0.56 : 0.28),
          blurRadius: 8,
          offset: const Offset(0, 3),
        ),
        BoxShadow(
          color: (theme.isDark ? theme.scrim : const Color(0xFF3E230E))
              .withValues(alpha: theme.isDark ? 0.42 : 0.16),
          blurRadius: 2.5,
          offset: const Offset(0, 1),
        ),
      ],
    ),
    child: Padding(
      padding: const EdgeInsetsDirectional.all(2.5),
      child: DecoratedBox(
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(
            color:
                (theme.isDark
                        ? const Color(0xFFF5D8A8)
                        : const Color(0xFFFFFAF0))
                    .withValues(alpha: 0.55),
            width: 0.9,
          ),
        ),
        child: SizedBox.square(
          dimension: size - 5,
          child: Center(child: child),
        ),
      ),
    ),
  );
}

/// Sculpted triple-ring embossed porcelain wax medallion (`84x84`) for Onboarding.
Widget folioPorcelainMedallion(
  BistreThemeData theme, {
  required Widget child,
  double size = 84.0,
}) {
  if (theme.reducedEffects) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.bgSurface,
        shape: BoxShape.circle,
        border: Border.all(color: theme.borderControl, width: 1.5),
      ),
      child: SizedBox.square(
        dimension: size,
        child: Center(child: child),
      ),
    );
  }
  return DecoratedBox(
    decoration: BoxDecoration(
      shape: BoxShape.circle,
      gradient: LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: theme.isDark
            ? const <Color>[
                Color(0xFF382E25),
                Color(0xFF282019),
                Color(0xFF1D1712),
              ]
            : const <Color>[
                Color(0xFFFFFEFA),
                Color(0xFFF3ECDE),
                Color(0xFFE3D7C2),
              ],
      ),
      border: Border.all(
        color: theme.isDark ? const Color(0xFF5A4837) : const Color(0xFFD5C6AE),
        width: 1.25,
      ),
      boxShadow: <BoxShadow>[
        BoxShadow(
          color: (theme.isDark ? theme.scrim : const Color(0xFF3A2412))
              .withValues(alpha: theme.isDark ? 0.56 : 0.16),
          blurRadius: 18,
          spreadRadius: -1,
          offset: const Offset(0, 7),
        ),
        BoxShadow(
          color: (theme.isDark ? theme.scrim : const Color(0xFF2B180A))
              .withValues(alpha: theme.isDark ? 0.44 : 0.12),
          blurRadius: 4,
          offset: const Offset(0, 2),
        ),
      ],
    ),
    child: Padding(
      padding: const EdgeInsetsDirectional.all(5.5),
      child: DecoratedBox(
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: theme.isDark
                ? const <Color>[Color(0xFF1E1813), Color(0xFF2B221A)]
                : const <Color>[Color(0xFFE2D6C1), Color(0xFFFAF5EA)],
          ),
          border: Border.all(
            color: theme.accentWax.withValues(
              alpha: theme.isDark ? 0.34 : 0.24,
            ),
            width: 0.9,
          ),
        ),
        child: Padding(
          padding: const EdgeInsetsDirectional.all(3.5),
          child: DecoratedBox(
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: theme.isDark
                  ? const Color(0xFF231C16)
                  : const Color(0xFFF6F1E5),
              border: Border.all(
                color:
                    (theme.isDark
                            ? const Color(0xFFF5D8A8)
                            : const Color(0xFFFFFFFF))
                        .withValues(alpha: theme.isDark ? 0.22 : 0.85),
              ),
            ),
            child: SizedBox.square(
              dimension: size - 18,
              child: Center(child: child),
            ),
          ),
        ),
      ),
    ),
  );
}
