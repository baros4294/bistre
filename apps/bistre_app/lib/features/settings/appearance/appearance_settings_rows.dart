import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../design/controls/focusable_horizontal_scroller.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/font_manager.dart';
import '../shared/settings_rows.dart';

/// Live Theme Preview band displayed above the fold in Appearance Settings.
class AppearancePreviewCard extends StatelessWidget {
  const AppearancePreviewCard({
    super.key,
    this.themeId = 'system',
    this.reduceMotionOverride = false,
  });

  final String themeId;
  final bool reduceMotionOverride;

  static const String _kPreviewCode = 'let total = MoneyMicros(1_000_000);';

  @override
  Widget build(BuildContext context) {
    final compact = textScaleOf(context) >= 1.5;
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final preset = BistreThemePreset.resolvePreset(
      themeId,
      isDark: theme.isDark,
    );
    final cardBorder = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final prose = bistreColumn([
      bistreRow([
        _ThemeMiniatureSwatch(preset: preset, inline: true),
        InkText.caption(
          l10n.t(L10nKey.settingsAppearancePreviewTitle),
          color: theme.accentBrass,
          fontWeight: FontWeight.w600,
        ).flexible,
      ], spacing: 8),
      SizedBox(height: compact ? 4 : 8),
      InkText(l10n.t(L10nKey.settingsAppearancePreviewBody)),
    ], start: true);
    final codeStrip = SizedBox(
      width: double.infinity,
      child: DecoratedBox(
        decoration: bistreBox(
          color: theme.codeCardSurface,
          radius: BistreRadius.control,
          borderColor: theme.reducedEffects ? theme.borderControl : null,
        ),
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: FocusableHorizontalScroller(
            padding: BistreSpacing.sym(14, compact ? 8 : 11),
            borderRadius: BistreRadius.control,
            fadeColor: theme.codeCardSurface,
            child: InkText(
              _kPreviewCode,
              role: InkTextRole.codeBlock,
              color: BistreSyntaxPalette.forId(
                theme.effectiveSyntaxThemeId,
                isDark: theme.isDark,
              ).resolvedOn(theme.codeCardSurface).base,
              softWrap: false,
            ),
          ),
        ),
      ),
    );
    return RepaintBoundary(
      child: bistrePanel(
        theme.bgElevated,
        key: const ValueKey<String>('appearance_preview_surface'),
        radius: BistreRadius.card,
        border: cardBorder,
        boxShadow: folioCardShadows(theme),
        padding: compact
            ? BistreSpacing.xy(12, 10)
            : BistreSpacing.xy(BistreSpacing.s16, 16),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final scale = textScaleOf(context);
            if (constraints.maxWidth / scale >= 760.0) {
              return Row(
                children: [
                  Expanded(flex: 5, child: prose),
                  BistreSpacing.xy(BistreSpacing.s16, 0).pad(
                    SizedBox(
                      width: 1,
                      height: (44.0 * scale).clamp(44.0, 88.0),
                      child: ColoredBox(color: cardBorder),
                    ),
                  ),
                  Expanded(flex: 6, child: codeStrip),
                ],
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
    );
  }
}

/// Searchable font picker list for bundled and installed system fonts.
Widget buildAppearanceFontPickerList(
  BuildContext context, {
  required List<LocalFontEntry> fonts,
  bool isMono = false,
  required TextEditingController filterCtrl,
  required FocusNode filterFocus,
  required String filter,
  required String selectedFamily,
  required ValueChanged<String> onFilterChanged,
  required VoidCallback onReset,
  ValueChanged<String>? onPickBundled,
  required VoidCallback onBrowse,
  required ValueChanged<LocalFontEntry> onPickFont,
}) => _AppearanceFontPickerList(
  fonts: fonts,
  isMono: isMono,
  filterCtrl: filterCtrl,
  filterFocus: filterFocus,
  filter: filter,
  selectedFamily: selectedFamily,
  onFilterChanged: onFilterChanged,
  onReset: onReset,
  onPickBundled: onPickBundled,
  onBrowse: onBrowse,
  onPickFont: onPickFont,
);

class _AppearanceFontPickerList extends StatefulWidget {
  const _AppearanceFontPickerList({
    required this.fonts,
    required this.isMono,
    required this.filterCtrl,
    required this.filterFocus,
    required this.filter,
    required this.selectedFamily,
    required this.onFilterChanged,
    required this.onReset,
    this.onPickBundled,
    required this.onBrowse,
    required this.onPickFont,
  });

  final List<LocalFontEntry> fonts;
  final bool isMono;
  final TextEditingController filterCtrl;
  final FocusNode filterFocus;
  final String filter, selectedFamily;
  final ValueChanged<String> onFilterChanged;
  final VoidCallback onReset, onBrowse;
  final ValueChanged<String>? onPickBundled;
  final ValueChanged<LocalFontEntry> onPickFont;

  @override
  State<_AppearanceFontPickerList> createState() =>
      _AppearanceFontPickerListState();
}

class _AppearanceFontPickerListState extends State<_AppearanceFontPickerList> {
  FuzzySearchIndex<LocalFontEntry>? _index;
  int _sig = 0;

  List<LocalFontEntry> _filterFonts() {
    if (widget.filter.trim().isEmpty) return widget.fonts;
    final sig = Object.hashAll([for (final f in widget.fonts) f.familyName]);
    if (_index == null || _sig != sig) {
      _sig = sig;
      _index = FuzzySearchIndex<LocalFontEntry>(
        widget.fonts,
        fieldsOf: (f) => <String>[f.familyName],
      );
    }
    return _index!.search(widget.filter);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    Widget sectionLabel(String text, Color color, {double top = 2}) =>
        BistreSpacing.steb(
          6,
          top,
          6,
          4,
        ).pad(InkText.caption(text, color: color));
    Widget tile(String label, bool sel, VoidCallback onTap) =>
        AdaptiveTapTarget(
          compact: true,
          child: buildSettingsOptionTile(
            context,
            label: label,
            selected: sel,
            minHeight: 32,
            onTap: onTap,
          ),
        );
    final visible = _filterFonts();
    final q = widget.filter.trim().toLowerCase();
    final showBundledSerif =
        !widget.isMono &&
        widget.onPickBundled != null &&
        (q.isEmpty ||
            'source serif 4'.contains(q) ||
            'serif'.contains(q) ||
            'editorial'.contains(q));
    final bundledCount = showBundledSerif ? 3 : 2;
    final count = bundledCount + (visible.isNotEmpty ? 1 + visible.length : 0);
    return bistreColumn([
      SettingsInputActionBar(
        controller: widget.filterCtrl,
        focusNode: widget.filterFocus,
        placeholder: l10n.t(L10nKey.settingsAppearanceFontSearch),
        actionLabel: l10n.t(L10nKey.settingsAppearanceFontBrowse),
        technical: false,
        onChanged: widget.onFilterChanged,
        onSubmit: () {},
        onAction: widget.onBrowse,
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
              if (i == 0) {
                return sectionLabel(
                  l10n.t(L10nKey.settingsAppearanceFontsBundled),
                  theme.accentBrass,
                );
              }
              if (i == 1) {
                return tile(
                  l10n.t(L10nKey.settingsAppearanceFontDefault),
                  widget.selectedFamily.isEmpty ||
                      widget.selectedFamily ==
                          (widget.isMono
                              ? BistreTypography.fontMono
                              : BistreTypography.fontProse),
                  widget.onReset,
                );
              }
              if (showBundledSerif && i == 2) {
                return tile(
                  'Source Serif 4',
                  widget.selectedFamily == BistreTypography.fontDisplay,
                  () => widget.onPickBundled!(BistreTypography.fontDisplay),
                );
              }
              if (i == bundledCount) {
                return sectionLabel(
                  l10n.t(L10nKey.settingsAppearanceFontsSystem),
                  theme.inkMuted,
                  top: 8,
                );
              }
              final entry = visible[i - bundledCount - 1];
              return tile(
                entry.familyName,
                widget.selectedFamily == entry.familyName,
                () => widget.onPickFont(entry),
              );
            },
          ),
        ),
      ),
    ], spacing: 8);
  }
}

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

Widget _swatchBar(double? w, double? h, Color c) => SizedBox(
  width: w,
  height: h,
  child: ColoredBox(color: c),
);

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

class _ThemeMiniatureSwatch extends StatelessWidget {
  const _ThemeMiniatureSwatch({
    super.key,
    required this.preset,
    this.highContrastOverride,
    this.inline = false,
  });

  final BistreThemePreset preset;
  final bool? highContrastOverride;
  final bool inline;

  @override
  Widget build(BuildContext context) {
    final host = BistreTheme.of(context);
    final preview = _resolvedPreviewTheme(
      context,
      host,
      preset,
      highContrastOverride: highContrastOverride,
    );
    final hc = highContrastOverride ?? preview.reducedEffects;
    final body = bistreRow(
      [
        SizedBox(
          width: inline ? 8 : 9,
          child: ColoredBox(
            color: preview.bgSurface,
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              child: BistreSpacing.only(s: inline ? 1.5 : 2)
                  .pad(_swatchBar(2, inline ? 8 : 9, preview.accentBrass)),
            ),
          ),
        ),
        _swatchBar(
          1,
          double.infinity,
          hc ? preview.borderControl : preview.borderHairline,
        ),
        ColoredBox(
          color: preview.bgCanvas,
          child: Padding(
            padding: inline
                ? const EdgeInsetsDirectional.fromSTEB(2.5, 4, 2.5, 3)
                : const EdgeInsetsDirectional.fromSTEB(3, 5, 3, 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                _swatchBar(inline ? 9 : 10, 2, preview.inkPrimary),
                SizedBox(height: inline ? 2.5 : 3),
                _swatchBar(inline ? 12 : 13, 1.5, preview.inkMuted),
              ],
            ),
          ),
        ).exp,
      ],
      max: true,
      crossAxisAlignment: CrossAxisAlignment.stretch,
    );
    if (!inline) return _swatchFrame(host, body);
    return SizedBox(
      width: 28,
      height: 17,
      child: ColoredBox(
        color: host.borderControl,
        child: Padding(
          padding: const EdgeInsetsDirectional.all(1),
          child: body,
        ),
      ),
    );
  }
}

/// Architectural miniature swatch rendering surface, ink, hairline, and accent tokens.
Widget appearanceThemeSwatch(
  BistreThemePreset preset, {
  bool? highContrastOverride,
}) => _ThemeMiniatureSwatch(
  key: ValueKey<String>('appearance_theme_swatch_${preset.id}'),
  preset: preset,
  highContrastOverride: highContrastOverride,
);

Widget _splitSwatchHalf(BistreThemeData t, {required bool end}) => ColoredBox(
  color: t.bgCanvas,
  child: Padding(
    padding: EdgeInsetsDirectional.fromSTEB(end ? 2 : 3, 5, end ? 3 : 2, 4),
    child: Column(
      crossAxisAlignment: end
          ? CrossAxisAlignment.end
          : CrossAxisAlignment.start,
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        _swatchBar(2, 4, t.accentBrass),
        const SizedBox(height: 2),
        _swatchBar(7, 1.5, t.inkPrimary),
      ],
    ),
  ),
).exp;

/// Architectural theme swatch for any persisted theme ID.
Widget appearanceThemeSwatchForId(
  String themeId, {
  bool? highContrastOverride,
}) {
  if (themeId != 'system') {
    return appearanceThemeSwatch(
      BistreThemePreset.tryById(BistreThemePreset.normalizePresetId(themeId))!,
      highContrastOverride: highContrastOverride,
    );
  }
  return Builder(
    key: const ValueKey<String>('appearance_theme_swatch_system'),
    builder: (context) {
      final host = BistreTheme.of(context);
      BistreThemeData preview(String id) => _resolvedPreviewTheme(
        context,
        host,
        BistreThemePreset.tryById(id)!,
        highContrastOverride: highContrastOverride,
      );
      return _swatchFrame(
        host,
        bistreRow(
          [
            _splitSwatchHalf(preview('day'), end: false),
            _swatchBar(1, null, host.borderControl),
            _splitSwatchHalf(preview('night'), end: true),
          ],
          max: true,
          crossAxisAlignment: CrossAxisAlignment.stretch,
        ),
      );
    },
  );
}

/// Localized label for a built-in accent preset identifier.
String appearanceAccentLabel(BistreLocalizationController l10n, String id) =>
    l10n.t(switch (id) {
      'wax' => L10nKey.settingsAppearanceAccentWax,
      'umber' => L10nKey.settingsAppearanceAccentUmber,
      'ochre' => L10nKey.settingsAppearanceAccentOchre,
      'pine' => L10nKey.settingsAppearanceAccentPine,
      'cobalt' => L10nKey.settingsAppearanceAccentCobalt,
      'slate' => L10nKey.settingsAppearanceAccentSlate,
      'plum' => L10nKey.settingsAppearanceAccentPlum,
      _ => L10nKey.settingsAppearanceAccentBrass,
    });
