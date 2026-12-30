import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:flutter/widgets.dart';

/// Visual, typographic, and spatial specification for one Bistre style direction.
@immutable
class StyleDirectionSpec {
  const StyleDirectionSpec({
    required this.id,
    required this.code,
    required this.name,
    required this.tagline,
    required this.theme,
    required this.bgSidebar,
    required this.sidebarWidth,
    required this.sidebarRowHeight,
    required this.proseMaxWidth,
    required this.blockGap,
    required this.composerRadius,
    required this.borderlessTonal,
    required this.monoMetadata,
    required this.showFocusRingSample,
  });

  final String id;
  final String code;
  final String name;
  final String tagline;
  final BistreThemeData theme;
  final Color bgSidebar;
  final double sidebarWidth;
  final double sidebarRowHeight;
  final double proseMaxWidth;
  final double blockGap;
  final double composerRadius;
  final bool borderlessTonal;
  final bool monoMetadata;
  final bool showFocusRingSample;

  double get sidebarLightnessDelta =>
      (BistreOklch.fromArgb(bgSidebar.toARGB32()).l -
              BistreOklch.fromArgb(theme.bgCanvas.toARGB32()).l)
          .abs();

  double get bodyApcaLc => BistreContrast.apcaContrast(
    theme.inkPrimary.toARGB32(),
    theme.bgCanvas.toARGB32(),
  );

  double get hairlineApcaLc => BistreContrast.apcaAbsLc(
    BistreContrast.alphaBlend(
      theme.borderHairline.toARGB32(),
      theme.bgCanvas.toARGB32(),
    ),
    theme.bgCanvas.toARGB32(),
  );
}

Color _oklch(double l, double c, double h) =>
    Color(BistreOklch(l, c, h).toArgb());

BistreThemeData _buildTheme({
  required bool isDark,
  required Color bgCanvas,
  required Color bgSurface,
  required Color bgElevated,
  required Color inkPrimary,
  required Color inkSecondary,
  required Color inkMuted,
  required Color accentWax,
  required Color accentBrass,
  required Color statusOk,
  required Color statusWarn,
  required Color statusErr,
  required Color borderHairline,
  required Color borderControl,
  required Color codeBg,
  required double baseFontSizePx,
  required double lineHeightFactor,
  required double readingWidthPx,
}) {
  return BistreThemeData(
    isDark: isDark,
    bgCanvas: bgCanvas,
    bgSurface: bgSurface,
    bgElevated: bgElevated,
    inkPrimary: inkPrimary,
    inkSecondary: inkSecondary,
    inkMuted: inkMuted,
    accentWax: accentWax,
    onAccentWax: BistreAccentOption.highContrastInkOn(accentWax),
    accentBrass: accentBrass,
    statusOk: statusOk,
    statusWarn: statusWarn,
    statusErr: statusErr,
    borderHairline: borderHairline,
    borderControl: borderControl,
    selectionFill: accentBrass.withValues(alpha: isDark ? 0.24 : 0.20),
    hoverTint: inkPrimary.withValues(alpha: isDark ? 0.08 : 0.07),
    scrim: isDark
        ? const Color(0xA60B0A09)
        : inkPrimary.withValues(alpha: 0.30),
    windowBorder: borderHairline,
    codeBg: codeBg,
    typography: BistreTypographyConfig(
      baseFontSizePx: baseFontSizePx,
      lineHeightFactor: lineHeightFactor,
      readingWidthPx: readingWidthPx,
    ),
  );
}

/// Direction 0: Current main dark baseline for side-by-side reference.
StyleDirectionSpec direction0BaselineDark() {
  return const StyleDirectionSpec(
    id: 'd0_baseline',
    code: 'D0',
    name: 'Current Baseline',
    tagline: 'Exact main dark tokens and layout proportions',
    theme: BistreThemeData.warmDark,
    bgSidebar: Color(0xFF24211F),
    sidebarWidth: BistreSpacing.sidebarWidth,
    sidebarRowHeight: 36,
    proseMaxWidth: BistreSpacing.readingWidthDefault,
    blockGap: 16,
    composerRadius: BistreRadius.r16,
    borderlessTonal: false,
    monoMetadata: false,
    showFocusRingSample: false,
  );
}

/// Direction 1: Umber Precision (Dark and Light).
StyleDirectionSpec direction1UmberPrecision({required bool isDark}) {
  final bgCanvas = isDark ? _oklch(0.205, 0.008, 62) : _oklch(0.968, 0.007, 62);
  final bgSidebar = isDark
      ? _oklch(0.230, 0.009, 62)
      : _oklch(0.943, 0.009, 60);
  final bgSurface = isDark
      ? _oklch(0.258, 0.010, 62)
      : _oklch(0.922, 0.010, 60);
  final bgElevated = isDark
      ? _oklch(0.292, 0.011, 62)
      : _oklch(0.986, 0.004, 62);
  final theme = _buildTheme(
    isDark: isDark,
    bgCanvas: bgCanvas,
    bgSurface: bgSurface,
    bgElevated: bgElevated,
    inkPrimary: isDark ? _oklch(0.890, 0.008, 62) : _oklch(0.215, 0.012, 56),
    inkSecondary: isDark ? _oklch(0.775, 0.009, 60) : _oklch(0.395, 0.014, 56),
    inkMuted: isDark ? _oklch(0.655, 0.009, 58) : _oklch(0.505, 0.013, 56),
    accentWax: isDark ? _oklch(0.765, 0.088, 64) : _oklch(0.365, 0.068, 56),
    accentBrass: isDark ? _oklch(0.820, 0.095, 68) : _oklch(0.455, 0.090, 64),
    statusOk: isDark ? const Color(0xFF86C49D) : const Color(0xFF285E41),
    statusWarn: isDark ? const Color(0xFFDFB173) : const Color(0xFF7E4E11),
    statusErr: isDark ? _oklch(0.760, 0.115, 26) : _oklch(0.435, 0.125, 26),
    borderHairline: isDark
        ? _oklch(0.460, 0.010, 58)
        : _oklch(0.805, 0.012, 58),
    borderControl: isDark ? _oklch(0.640, 0.010, 58) : _oklch(0.520, 0.012, 56),
    codeBg: isDark ? _oklch(0.178, 0.007, 56) : _oklch(0.905, 0.010, 60),
    baseFontSizePx: 14.5,
    lineHeightFactor: 1.54,
    readingWidthPx: 720,
  );
  return StyleDirectionSpec(
    id: isDark ? 'd1_umber_precision_dark' : 'd1_umber_precision_light',
    code: 'D1',
    name: 'Umber Precision',
    tagline: 'Lc 18 hairlines, 0.025 L sidebar step, sharp focus ring',
    theme: theme,
    bgSidebar: bgSidebar,
    sidebarWidth: 256,
    sidebarRowHeight: 34,
    proseMaxWidth: 720,
    blockGap: 16,
    composerRadius: BistreRadius.r14,
    borderlessTonal: false,
    monoMetadata: false,
    showFocusRingSample: true,
  );
}

/// Direction 2: Sepia Reading Room (Halation-capped Dark and Warm Sepia Light).
StyleDirectionSpec direction2SepiaReadingRoom({required bool isDark}) {
  final bgCanvas = isDark ? _oklch(0.218, 0.011, 60) : _oklch(0.934, 0.021, 66);
  final bgSidebar = isDark
      ? _oklch(0.240, 0.012, 60)
      : _oklch(0.908, 0.023, 65);
  final bgSurface = isDark
      ? _oklch(0.264, 0.013, 60)
      : _oklch(0.888, 0.024, 64);
  final bgElevated = isDark
      ? _oklch(0.292, 0.013, 60)
      : _oklch(0.958, 0.016, 67);
  final theme = _buildTheme(
    isDark: isDark,
    bgCanvas: bgCanvas,
    bgSurface: bgSurface,
    bgElevated: bgElevated,
    inkPrimary: isDark ? _oklch(0.862, 0.014, 65) : _oklch(0.235, 0.019, 55),
    inkSecondary: isDark ? _oklch(0.775, 0.014, 63) : _oklch(0.395, 0.022, 56),
    inkMuted: isDark ? _oklch(0.640, 0.013, 62) : _oklch(0.495, 0.020, 58),
    accentWax: isDark ? _oklch(0.745, 0.082, 65) : _oklch(0.355, 0.068, 54),
    accentBrass: isDark ? _oklch(0.790, 0.088, 67) : _oklch(0.440, 0.086, 62),
    statusOk: isDark ? const Color(0xFF86C49D) : const Color(0xFF235438),
    statusWarn: isDark ? const Color(0xFFDFB173) : const Color(0xFF73450B),
    statusErr: isDark ? _oklch(0.745, 0.105, 26) : _oklch(0.425, 0.120, 26),
    borderHairline: isDark
        ? _oklch(0.445, 0.013, 60)
        : _oklch(0.775, 0.022, 62),
    borderControl: isDark ? _oklch(0.625, 0.014, 62) : _oklch(0.505, 0.020, 58),
    codeBg: isDark ? _oklch(0.192, 0.010, 59) : _oklch(0.872, 0.023, 64),
    baseFontSizePx: 15.5,
    lineHeightFactor: 1.72,
    readingWidthPx: 720,
  );
  return StyleDirectionSpec(
    id: isDark ? 'd2_sepia_reading_room_dark' : 'd2_sepia_reading_room_light',
    code: 'D2',
    name: 'Sepia Reading Room',
    tagline: 'Halation-capped -Lc 82 dark, sepia parchment, tonal layering',
    theme: theme,
    bgSidebar: bgSidebar,
    sidebarWidth: 260,
    sidebarRowHeight: 36,
    proseMaxWidth: 720,
    blockGap: 20,
    composerRadius: BistreRadius.r14,
    borderlessTonal: true,
    monoMetadata: false,
    showFocusRingSample: false,
  );
}

/// Direction 3: Drafting Workbench (Compact desktop ergonomics and mono telemetry).
StyleDirectionSpec direction3DraftingWorkbench({required bool isDark}) {
  final bgCanvas = isDark ? _oklch(0.195, 0.006, 54) : _oklch(0.958, 0.008, 60);
  final bgSidebar = isDark
      ? _oklch(0.218, 0.007, 54)
      : _oklch(0.933, 0.010, 58);
  final bgSurface = isDark
      ? _oklch(0.246, 0.008, 55)
      : _oklch(0.910, 0.011, 58);
  final bgElevated = isDark
      ? _oklch(0.278, 0.009, 56)
      : _oklch(0.980, 0.005, 60);
  final theme = _buildTheme(
    isDark: isDark,
    bgCanvas: bgCanvas,
    bgSurface: bgSurface,
    bgElevated: bgElevated,
    inkPrimary: isDark ? _oklch(0.880, 0.007, 60) : _oklch(0.210, 0.010, 54),
    inkSecondary: isDark ? _oklch(0.775, 0.008, 58) : _oklch(0.390, 0.012, 55),
    inkMuted: isDark ? _oklch(0.650, 0.008, 56) : _oklch(0.500, 0.011, 55),
    accentWax: isDark ? _oklch(0.755, 0.085, 62) : _oklch(0.360, 0.065, 55),
    accentBrass: isDark ? _oklch(0.810, 0.092, 66) : _oklch(0.445, 0.085, 63),
    statusOk: isDark ? const Color(0xFF86C49D) : const Color(0xFF285E41),
    statusWarn: isDark ? const Color(0xFFDFB173) : const Color(0xFF7E4E11),
    statusErr: isDark ? _oklch(0.755, 0.112, 26) : _oklch(0.430, 0.122, 26),
    borderHairline: isDark
        ? _oklch(0.450, 0.009, 56)
        : _oklch(0.795, 0.011, 58),
    borderControl: isDark ? _oklch(0.635, 0.009, 56) : _oklch(0.515, 0.011, 56),
    codeBg: isDark ? _oklch(0.168, 0.006, 54) : _oklch(0.895, 0.011, 58),
    baseFontSizePx: 13.5,
    lineHeightFactor: 1.48,
    readingWidthPx: 720,
  );
  return StyleDirectionSpec(
    id: isDark ? 'd3_drafting_workbench_dark' : 'd3_drafting_workbench_light',
    code: 'D3',
    name: 'Drafting Workbench',
    tagline: '32 dp sidebar rows, tabular mono telemetry, compact composer',
    theme: theme,
    bgSidebar: bgSidebar,
    sidebarWidth: 244,
    sidebarRowHeight: 32,
    proseMaxWidth: 720,
    blockGap: 14,
    composerRadius: BistreRadius.r10,
    borderlessTonal: false,
    monoMetadata: true,
    showFocusRingSample: false,
  );
}

/// Formats an OKLCH color token as `L C H` for specimen labels.
String formatOklch(Color color) {
  final o = BistreOklch.fromArgb(color.toARGB32());
  return 'L${o.l.toStringAsFixed(2)} C${o.c.toStringAsFixed(3)} H${o.h.round()}';
}

/// Formats a signed APCA Lc value against [background].
String formatApcaLc(Color foreground, Color background) {
  final blended = BistreContrast.alphaBlend(
    foreground.toARGB32(),
    background.toARGB32(),
  );
  final lc = BistreContrast.apcaContrast(blended, background.toARGB32());
  final sign = lc >= 0 ? '+' : '-';
  return '${sign}Lc ${lc.abs().toStringAsFixed(0)}';
}
