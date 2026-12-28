import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/font_manager.dart';
import '../shared/settings_helpers.dart' show buildSettingsHoverTile;
import '../shared/settings_rows.dart';

class AccentSwatchPill extends StatelessWidget {
  const AccentSwatchPill({
    super.key,
    required this.label,
    required this.swatch,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final Color swatch;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return TapTargetExpander(
      minSize: minTapTarget,
      child: buildSettingsHoverTile(
        label: label,
        selected: selected,
        borderRadius: BistreRadius.full,
        onTap: onTap,
        builder: (_, hovered) => BistreSelectionFrame(
          selected: selected,
          borderRadius: BistreRadius.full,
          backgroundColor: selected
              ? (theme.reducedEffects
                    ? theme.bgSurface
                    : BistreHsv.blendOver(
                        swatch.withValues(alpha: theme.isDark ? 0.16 : 0.10),
                        theme.bgElevated,
                      ))
              : (hovered ? theme.hoverTint : theme.bgCanvas),
          selectedBorderColor: swatch,
          checkColor: theme.inkPrimary,
          padding: BistreSpacing.steb(10, 6, 10, 6),
          child: bistreRow([
            bistreDot(swatch, 12),
            InkText.caption(
              label,
              singleLine: true,
              color: selected ? theme.inkPrimary : theme.inkSecondary,
            ).flexible,
          ], spacing: 7),
        ),
      ),
    );
  }
}

/// Live Theme Preview band displayed above the fold in Appearance Settings.
///
/// Uses a flat, borderless tonal surface bounded by crisp hairline rules (zero
/// nested rounded boxes), stacks cleanly at 200% text scale, and crossfades
/// surface colors via VSYNC (snapping in 0 ms under reduced effects or motion).
class AppearancePreviewCard extends StatefulWidget {
  const AppearancePreviewCard({
    super.key,
    this.themeId = 'system',
    this.reduceMotionOverride = false,
  });

  final String themeId;
  final bool reduceMotionOverride;

  static const String _kPreviewCode =
      'let total = MoneyMicros(1_000_000); // exact integer USD';

  @override
  State<AppearancePreviewCard> createState() => _AppearancePreviewCardState();
}

class _AppearancePreviewCardState extends State<AppearancePreviewCard>
    with SingleTickerProviderStateMixin {
  late final AnimationController _fadeCtrl = AnimationController(
    vsync: this,
    duration: BistreMotion.arriving,
    value: 1.0,
  );
  Color? _fromSurface, _toSurface, _fromCode, _toCode;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncSurfaceColors(BistreTheme.of(context));
  }

  @override
  void didUpdateWidget(covariant AppearancePreviewCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncSurfaceColors(BistreTheme.of(context));
  }

  void _syncSurfaceColors(BistreThemeData theme) {
    final nextSurface = theme.bgElevated;
    final nextCode = theme.codeCardSurface;
    if (_toSurface == null) {
      _fromSurface = _toSurface = nextSurface;
      _fromCode = _toCode = nextCode;
      return;
    }
    if (nextSurface == _toSurface && nextCode == _toCode) return;
    final snap = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    if (snap) {
      _fadeCtrl
        ..stop()
        ..value = 1.0;
      _fromSurface = _toSurface = nextSurface;
      _fromCode = _toCode = nextCode;
      return;
    }
    final t = BistreMotion.easeOut.transform(_fadeCtrl.value);
    _fromSurface = Color.lerp(_fromSurface, _toSurface, t) ?? nextSurface;
    _fromCode = Color.lerp(_fromCode, _toCode, t) ?? nextCode;
    _toSurface = nextSurface;
    _toCode = nextCode;
    unawaited(_fadeCtrl.forward(from: 0.0));
  }

  @override
  void dispose() {
    _fadeCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final compact = textScaleOf(context) >= 1.5;
    final prose = bistreColumn([
      bistreRow([
        _previewInlineSwatch(context, theme, widget.themeId),
        InkText.caption(
          l10n.t(L10nKey.settingsAppearancePreviewTitle),
          color: theme.accentBrass,
          fontWeight: FontWeight.w600,
        ).flexible,
      ], spacing: 8),
      SizedBox(height: compact ? 4 : 8),
      InkText(l10n.t(L10nKey.settingsAppearancePreviewBody)),
    ], start: true);
    return RepaintBoundary(
      child: AnimatedBuilder(
        animation: _fadeCtrl,
        builder: (context, _) {
          final t = BistreMotion.easeOut.transform(_fadeCtrl.value);
          final surfaceColor =
              Color.lerp(_fromSurface, _toSurface, t) ?? theme.bgElevated;
          final codeColor =
              Color.lerp(_fromCode, _toCode, t) ?? theme.codeCardSurface;
          final codeStrip = ColoredBox(
            color: codeColor,
            child: ScrollEdgeFade.singleChild(
              axis: Axis.horizontal,
              fadeColor: codeColor,
              padding: BistreSpacing.sym(14, compact ? 8 : 11),
              child: InkText(
                AppearancePreviewCard._kPreviewCode,
                role: InkTextRole.codeBlock,
                color: theme.inkPrimary,
                softWrap: false,
              ),
            ),
          );
          return bistreColumn([
            const FolioDivider(),
            ColoredBox(
              key: const ValueKey<String>('appearance_preview_surface'),
              color: surfaceColor,
              child:
                  (compact
                          ? BistreSpacing.xy(12, 10)
                          : BistreSpacing.xy(BistreSpacing.s16, 16))
                      .pad(
                        LayoutBuilder(
                          builder: (context, constraints) {
                            final effectiveWidth =
                                constraints.maxWidth / textScaleOf(context);
                            if (effectiveWidth >= 640.0) {
                              return IntrinsicHeight(
                                child: Row(
                                  children: [
                                    Expanded(flex: 5, child: prose),
                                    BistreSpacing.xy(BistreSpacing.s16, 0).pad(
                                      SizedBox(
                                        width: 1,
                                        child: ColoredBox(
                                          color: theme.reducedEffects
                                              ? theme.borderControl
                                              : theme.borderHairline,
                                        ),
                                      ),
                                    ),
                                    Expanded(flex: 6, child: codeStrip),
                                  ],
                                ),
                              );
                            }
                            return bistreColumn([
                              prose,
                              SizedBox(height: compact ? 6 : 12),
                              codeStrip,
                            ], start: true);
                          },
                        ),
                      ),
            ),
            const FolioDivider(),
          ]);
        },
      ),
    );
  }
}

/// Searchable font picker list for bundled and installed system fonts.
Widget buildAppearanceFontPickerList(
  BuildContext context, {
  required List<LocalFontEntry> fonts,
  required TextEditingController filterCtrl,
  required FocusNode filterFocus,
  required String filter,
  required String selectedFamily,
  required ValueChanged<String> onFilterChanged,
  required VoidCallback onReset,
  required VoidCallback onBrowse,
  required ValueChanged<LocalFontEntry> onPickFont,
}) {
  final theme = BistreTheme.of(context), l10n = BistreLocalizations.of(context);
  Widget sectionLabel(String text, Color color, {double top = 2}) =>
      BistreSpacing.steb(6, top, 6, 4).pad(InkText.caption(text, color: color));
  final visible = fuzzyFilter<LocalFontEntry>(
    fonts,
    filter,
    (f) => [f.familyName],
  );
  final count = 2 + (visible.isNotEmpty ? 1 + visible.length : 0);
  return bistreColumn([
    SettingsInputActionBar(
      controller: filterCtrl,
      focusNode: filterFocus,
      placeholder: l10n.t(L10nKey.settingsAppearanceFontSearch),
      actionLabel: l10n.t(L10nKey.settingsAppearanceFontBrowse),
      onChanged: onFilterChanged,
      onSubmit: () {},
      onAction: onBrowse,
    ),
    SizedBox(
      height: math.min(
        204.0,
        math.max(72.0, count * 34.0 * textScaleOf(context)),
      ),
      child: ScrollEdgeFade(
        fadeColor: theme.bgElevated,
        child: ListView.builder(
          itemCount: count,
          itemBuilder: (_, i) {
            Widget tile(String label, bool sel, VoidCallback onTap) =>
                TapTargetExpander(
                  minSize: minTapTarget,
                  child: buildSettingsOptionTile(
                    context,
                    label: label,
                    selected: sel,
                    minHeight: 32,
                    onTap: onTap,
                  ),
                );
            return switch (i) {
              0 => sectionLabel(
                l10n.t(L10nKey.settingsAppearanceFontsBundled),
                theme.accentBrass,
              ),
              1 => tile(
                l10n.t(L10nKey.settingsAppearanceFontDefault),
                selectedFamily.isEmpty,
                onReset,
              ),
              2 => sectionLabel(
                l10n.t(L10nKey.settingsAppearanceFontsSystem),
                theme.inkMuted,
                top: 8,
              ),
              _ => tile(
                visible[i - 3].familyName,
                selectedFamily == visible[i - 3].familyName,
                () => onPickFont(visible[i - 3]),
              ),
            };
          },
        ),
      ),
    ),
  ], spacing: 8);
}

/// Resolves [preset] under the host theme's High Contrast and Reduced Effects flags.
BistreThemeData _resolvedPreviewTheme(
  BuildContext context,
  BistreThemeData host,
  BistreThemePreset preset, {
  bool? highContrastOverride,
}) {
  final hc =
      highContrastOverride ??
      (MediaQuery.maybeHighContrastOf(context) ?? false) ||
          (host.reducedEffects && host.borderHairline.a >= 0.65);
  return BistreThemeData.resolve(
    isDark: preset.theme.isDark,
    themeId: preset.id,
    highContrast: hc,
    reducedEffects: host.reducedEffects || hc,
  );
}

Widget _previewInlineSwatch(
  BuildContext context,
  BistreThemeData host,
  String themeId,
) {
  final preset = BistreThemePreset.resolvePreset(themeId, isDark: host.isDark);
  final preview = _resolvedPreviewTheme(context, host, preset);
  final rule = preview.reducedEffects
      ? preview.borderControl
      : preview.borderHairline;
  return SizedBox(
    width: 28,
    height: 17,
    child: ColoredBox(
      color: host.borderControl,
      child: Padding(
        padding: const EdgeInsetsDirectional.all(1),
        child: bistreRow(
          [
            SizedBox(
              width: 8,
              child: ColoredBox(
                color: preview.bgSurface,
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: BistreSpacing.only(s: 1.5).pad(
                    SizedBox(
                      width: 2,
                      height: 8,
                      child: ColoredBox(color: preview.accentBrass),
                    ),
                  ),
                ),
              ),
            ),
            SizedBox(width: 1, child: ColoredBox(color: rule)),
            ColoredBox(
              color: preview.bgCanvas,
              child: Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(2.5, 4, 2.5, 3),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    SizedBox(
                      width: 9,
                      height: 2,
                      child: ColoredBox(color: preview.inkPrimary),
                    ),
                    const SizedBox(height: 2.5),
                    SizedBox(
                      width: 12,
                      height: 1.5,
                      child: ColoredBox(color: preview.inkMuted),
                    ),
                  ],
                ),
              ),
            ).exp,
          ],
          max: true,
          crossAxisAlignment: CrossAxisAlignment.stretch,
        ),
      ),
    ),
  );
}

Widget _swatchFrame(BistreThemeData host, Widget child) => SizedBox(
  width: 30,
  height: 19,
  child: DecoratedBox(
    position: DecorationPosition.foreground,
    decoration: BoxDecoration(
      borderRadius: BorderRadius.circular(2.5),
      border: Border.all(color: host.borderControl),
    ),
    child: ClipRRect(borderRadius: BorderRadius.circular(2.5), child: child),
  ),
);

/// Architectural miniature swatch rendering authentic surface, ink, hairline, and accent tokens.
Widget appearanceThemeSwatch(
  BistreThemePreset preset, {
  bool? highContrastOverride,
}) {
  return Builder(
    key: ValueKey<String>('appearance_theme_swatch_${preset.id}'),
    builder: (context) {
      final host = BistreTheme.of(context);
      final preview = _resolvedPreviewTheme(
        context,
        host,
        preset,
        highContrastOverride: highContrastOverride,
      );
      final hc = highContrastOverride ?? preview.reducedEffects;
      final rule = hc ? preview.borderControl : preview.borderHairline;
      return _swatchFrame(
        host,
        bistreRow(
          [
            SizedBox(
              width: 9,
              child: ColoredBox(
                color: preview.bgSurface,
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: BistreSpacing.only(s: 2).pad(
                    SizedBox(
                      width: 2,
                      height: 9,
                      child: ColoredBox(color: preview.accentBrass),
                    ),
                  ),
                ),
              ),
            ),
            SizedBox(width: 1, child: ColoredBox(color: rule)),
            ColoredBox(
              color: preview.bgCanvas,
              child: Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(3, 5, 3, 4),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    SizedBox(
                      width: 10,
                      height: 2,
                      child: ColoredBox(color: preview.inkPrimary),
                    ),
                    const SizedBox(height: 3),
                    SizedBox(
                      width: 13,
                      height: 1.5,
                      child: ColoredBox(color: preview.inkMuted),
                    ),
                  ],
                ),
              ),
            ).exp,
          ],
          max: true,
          crossAxisAlignment: CrossAxisAlignment.stretch,
        ),
      );
    },
  );
}

/// Architectural theme swatch for any persisted theme ID (`system`, `day`, `deep_sepia`, `night`, `pure_black`).
Widget appearanceThemeSwatchForId(
  String themeId, {
  bool? highContrastOverride,
}) {
  if (themeId == 'system') {
    return Builder(
      key: const ValueKey<String>('appearance_theme_swatch_system'),
      builder: (context) {
        final host = BistreTheme.of(context);
        final day = _resolvedPreviewTheme(
          context,
          host,
          BistreThemePreset.tryById('day')!,
          highContrastOverride: highContrastOverride,
        );
        final night = _resolvedPreviewTheme(
          context,
          host,
          BistreThemePreset.tryById('night')!,
          highContrastOverride: highContrastOverride,
        );
        return _swatchFrame(
          host,
          bistreRow(
            [
              ColoredBox(
                color: day.bgCanvas,
                child: Padding(
                  padding: const EdgeInsetsDirectional.fromSTEB(3, 5, 2, 4),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      SizedBox(
                        width: 2,
                        height: 4,
                        child: ColoredBox(color: day.accentBrass),
                      ),
                      const SizedBox(height: 2),
                      SizedBox(
                        width: 7,
                        height: 1.5,
                        child: ColoredBox(color: day.inkPrimary),
                      ),
                    ],
                  ),
                ),
              ).exp,
              SizedBox(width: 1, child: ColoredBox(color: host.borderControl)),
              ColoredBox(
                color: night.bgCanvas,
                child: Padding(
                  padding: const EdgeInsetsDirectional.fromSTEB(2, 5, 3, 4),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      SizedBox(
                        width: 2,
                        height: 4,
                        child: ColoredBox(color: night.accentBrass),
                      ),
                      const SizedBox(height: 2),
                      SizedBox(
                        width: 7,
                        height: 1.5,
                        child: ColoredBox(color: night.inkPrimary),
                      ),
                    ],
                  ),
                ),
              ).exp,
            ],
            max: true,
            crossAxisAlignment: CrossAxisAlignment.stretch,
          ),
        );
      },
    );
  }
  return appearanceThemeSwatch(
    BistreThemePreset.tryById(BistreThemePreset.migratePresetId(themeId))!,
    highContrastOverride: highContrastOverride,
  );
}

/// Localized label for a built-in accent preset identifier.
String appearanceAccentLabel(BistreLocalizationController l10n, String id) =>
    l10n.t(switch (id) {
      'brass' => L10nKey.settingsAppearanceAccentBrass,
      'umber' => L10nKey.settingsAppearanceAccentUmber,
      'ochre' => L10nKey.settingsAppearanceAccentOchre,
      'pine' => L10nKey.settingsAppearanceAccentPine,
      'cobalt' => L10nKey.settingsAppearanceAccentCobalt,
      'slate' => L10nKey.settingsAppearanceAccentSlate,
      'plum' => L10nKey.settingsAppearanceAccentPlum,
      _ => L10nKey.settingsAppearanceAccentWax,
    });
