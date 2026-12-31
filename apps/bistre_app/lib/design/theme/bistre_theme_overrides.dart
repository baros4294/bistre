import 'bistre_contrast.dart';

/// Solved contrast-verified ARGB theme tokens returned by [BistreContrast.solveThemeTokens].
typedef BistreSolvedThemeTokens = ({
  int inkPrimary,
  int inkSecondary,
  int inkMuted,
  int accentWax,
  int onAccentWax,
  int accentBrass,
  int statusOk,
  int statusWarn,
  int statusErr,
  int borderHairline,
  int borderControl,
  int selectionFill,
  int hoverTint,
  int scrim,
});

/// Optional per-surface custom `#RRGGBB` theme token overrides persisted in `settings.ui_prefs`.
class BistreCustomThemeOverrides {
  const BistreCustomThemeOverrides({
    this.bgCanvas,
    this.bgSurface,
    this.bgElevated,
    this.inkPrimary,
    this.inkSecondary,
    this.inkMuted,
    this.accentWax,
    this.accentBrass,
    this.borderHairline,
    this.statusOk,
    this.statusWarn,
    this.statusErr,
    this.autoContrast = true,
  });

  static const BistreCustomThemeOverrides empty = BistreCustomThemeOverrides();
  static const List<String> keys = <String>[
    'bgCanvas',
    'bgSurface',
    'bgElevated',
    'inkPrimary',
    'inkSecondary',
    'inkMuted',
    'accentWax',
    'accentBrass',
    'borderHairline',
    'statusOk',
    'statusWarn',
    'statusErr',
  ];

  final String? bgCanvas, bgSurface, bgElevated, inkPrimary, inkSecondary;
  final String? inkMuted, accentWax, accentBrass, borderHairline, statusOk;
  final String? statusWarn, statusErr;
  final bool autoContrast;

  bool get isEmpty =>
      bgCanvas == null &&
      bgSurface == null &&
      bgElevated == null &&
      inkPrimary == null &&
      inkSecondary == null &&
      inkMuted == null &&
      accentWax == null &&
      accentBrass == null &&
      borderHairline == null &&
      statusOk == null &&
      statusWarn == null &&
      statusErr == null;

  String? token(String key) => switch (key) {
    'bgCanvas' => bgCanvas,
    'bgSurface' => bgSurface,
    'bgElevated' => bgElevated,
    'inkPrimary' => inkPrimary,
    'inkSecondary' => inkSecondary,
    'inkMuted' => inkMuted,
    'accentWax' => accentWax,
    'accentBrass' => accentBrass,
    'borderHairline' => borderHairline,
    'statusOk' => statusOk,
    'statusWarn' => statusWarn,
    'statusErr' => statusErr,
    _ => null,
  };

  static BistreCustomThemeOverrides _build(
    String? Function(String) pick,
    bool autoContrast,
  ) => BistreCustomThemeOverrides(
    bgCanvas: pick('bgCanvas'),
    bgSurface: pick('bgSurface'),
    bgElevated: pick('bgElevated'),
    inkPrimary: pick('inkPrimary'),
    inkSecondary: pick('inkSecondary'),
    inkMuted: pick('inkMuted'),
    accentWax: pick('accentWax'),
    accentBrass: pick('accentBrass'),
    borderHairline: pick('borderHairline'),
    statusOk: pick('statusOk'),
    statusWarn: pick('statusWarn'),
    statusErr: pick('statusErr'),
    autoContrast: autoContrast,
  );

  BistreCustomThemeOverrides withToken(String key, String? rawHex) {
    final clean = (rawHex == null || rawHex.trim().isEmpty)
        ? null
        : rawHex.trim().toUpperCase();
    return _build((k) => k == key ? clean : token(k), autoContrast);
  }

  BistreCustomThemeOverrides copyWithAutoContrast(bool value) =>
      _build(token, value);

  Map<String, Object?> toWireMap() => <String, Object?>{
    for (final k in keys) k: ?token(k),
    'autoContrast': autoContrast,
  };

  static BistreCustomThemeOverrides fromWireMap(Object? raw) {
    if (raw is! Map<String, Object?>) return empty;
    String? hex(String k) {
      final v = raw[k];
      return v is String && BistreContrast.tryParseHexArgb(v) != null
          ? v.trim().toUpperCase()
          : null;
    }

    return _build(hex, raw['autoContrast'] as bool? ?? true);
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is BistreCustomThemeOverrides &&
          other.autoContrast == autoContrast &&
          other.bgCanvas == bgCanvas &&
          other.bgSurface == bgSurface &&
          other.bgElevated == bgElevated &&
          other.inkPrimary == inkPrimary &&
          other.inkSecondary == inkSecondary &&
          other.inkMuted == inkMuted &&
          other.accentWax == accentWax &&
          other.accentBrass == accentBrass &&
          other.borderHairline == borderHairline &&
          other.statusOk == statusOk &&
          other.statusWarn == statusWarn &&
          other.statusErr == statusErr);

  @override
  int get hashCode => Object.hash(
    bgCanvas,
    bgSurface,
    bgElevated,
    inkPrimary,
    inkSecondary,
    inkMuted,
    accentWax,
    accentBrass,
    borderHairline,
    statusOk,
    statusWarn,
    statusErr,
    autoContrast,
  );
}
