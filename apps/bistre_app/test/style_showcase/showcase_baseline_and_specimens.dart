import 'package:bistre_app/design/primitives/ink_text_style.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:flutter/widgets.dart';

import 'concept_a_inkwell_manuscript.dart';
import 'concept_b_branching_loom.dart';
import 'concept_c_kiln_and_stone.dart';
import 'showcase_primitives.dart';
import 'showcase_tokens.dart';

/// Current baseline layout (`1440x900`) for side-by-side comparison in the Hero board.
class CurrentBaselineDesktop extends StatelessWidget {
  const CurrentBaselineDesktop({super.key, required this.palette});

  final ShowcasePalette palette;

  @override
  Widget build(BuildContext context) {
    final t = palette.theme;
    return ColoredBox(
      color: t.bgCanvas,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          SizedBox(
            width: 268,
            child: ColoredBox(
              color: t.bgSurface,
              child: Padding(
                padding: const EdgeInsetsDirectional.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    ShowcaseText(
                      'Bistre',
                      theme: t,
                      role: InkTextRole.titleMedium,
                      color: t.inkPrimary,
                    ),
                    const SizedBox(height: 14),
                    DecoratedBox(
                      decoration: BoxDecoration(
                        color: t.bgCanvas,
                        borderRadius: BistreRadius.control,
                        border: Border.all(color: t.borderHairline),
                      ),
                      child: Padding(
                        padding: const EdgeInsetsDirectional.symmetric(
                          horizontal: 10,
                          vertical: 8,
                        ),
                        child: ShowcaseText(
                          'Search threads',
                          theme: t,
                          role: InkTextRole.bodyCompact,
                          color: t.inkMuted,
                        ),
                      ),
                    ),
                    const SizedBox(height: 16),
                    for (final (title, time, active)
                        in ShowcaseFixtures.sessions)
                      Padding(
                        padding: const EdgeInsetsDirectional.only(bottom: 4),
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: active
                                ? t.activeSelectionFill(t.bgSurface)
                                : null,
                            borderRadius: BistreRadius.control,
                          ),
                          child: SizedBox(
                            height: 32,
                            child: Padding(
                              padding: const EdgeInsetsDirectional.symmetric(
                                horizontal: 10,
                              ),
                              child: Row(
                                children: <Widget>[
                                  Expanded(
                                    child: ShowcaseText(
                                      title,
                                      theme: t,
                                      role: InkTextRole.bodyCompact,
                                      color: active
                                          ? t.inkPrimary
                                          : t.inkSecondary,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  ShowcaseText(
                                    time,
                                    theme: t,
                                    role: InkTextRole.captionMeta,
                                    color: t.inkMuted,
                                    tabular: true,
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
          SizedBox(width: 1, child: ColoredBox(color: t.borderHairline)),
          Expanded(
            child: Column(
              children: <Widget>[
                SizedBox(
                  height: 52,
                  child: Padding(
                    padding: const EdgeInsetsDirectional.symmetric(
                      horizontal: 24,
                    ),
                    child: Row(
                      children: <Widget>[
                        ShowcaseText(
                          ShowcaseFixtures.sessionTitle,
                          theme: t,
                          role: InkTextRole.titleMedium,
                          color: t.inkPrimary,
                        ),
                        const Spacer(),
                        ShowcaseText(
                          '< 1 / 2 >',
                          theme: t,
                          role: InkTextRole.captionMeta,
                          color: t.inkMuted,
                          tabular: true,
                        ),
                      ],
                    ),
                  ),
                ),
                SizedBox(height: 1, child: ColoredBox(color: t.borderHairline)),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsetsDirectional.fromSTEB(
                      32,
                      20,
                      32,
                      16,
                    ),
                    child: Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 720),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: <Widget>[
                            DecoratedBox(
                              decoration: BoxDecoration(
                                color: t.bgSurface,
                                borderRadius: BistreRadius.card,
                                border: Border.all(color: t.borderHairline),
                              ),
                              child: Padding(
                                padding: const EdgeInsetsDirectional.all(16),
                                child: ShowcaseText(
                                  ShowcaseFixtures.userPrompt,
                                  theme: t,
                                  role: InkTextRole.bodyProse,
                                  color: t.inkPrimary,
                                ),
                              ),
                            ),
                            const SizedBox(height: 20),
                            ShowcaseText(
                              ShowcaseFixtures.activeModel,
                              theme: t,
                              role: InkTextRole.labelStrong,
                              color: t.inkSecondary,
                            ),
                            const SizedBox(height: 8),
                            ShowcaseText(
                              ShowcaseFixtures.assistantLead,
                              theme: t,
                              role: InkTextRole.bodyProse,
                              color: t.inkPrimary,
                            ),
                            const SizedBox(height: 16),
                            DecoratedBox(
                              decoration: BoxDecoration(
                                color: t.bgSurface,
                                borderRadius: BistreRadius.card,
                                border: Border.all(color: t.borderHairline),
                              ),
                              child: Padding(
                                padding: const EdgeInsetsDirectional.all(12),
                                child: Row(
                                  children: <Widget>[
                                    ShowcaseText(
                                      ShowcaseFixtures.toolName,
                                      theme: t,
                                      role: InkTextRole.labelStrong,
                                      color: t.inkPrimary,
                                    ),
                                    const Spacer(),
                                    ShowcaseText(
                                      ShowcaseFixtures.toolLatency,
                                      theme: t,
                                      role: InkTextRole.captionMeta,
                                      color: t.inkMuted,
                                      tabular: true,
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            const SizedBox(height: 16),
                            ShowcaseText(
                              ShowcaseFixtures.assistantDetail,
                              theme: t,
                              role: InkTextRole.bodyProse,
                              color: t.inkPrimary,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                SizedBox(height: 1, child: ColoredBox(color: t.borderHairline)),
                Padding(
                  padding: const EdgeInsetsDirectional.fromSTEB(32, 12, 32, 16),
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 720),
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: t.bgElevated,
                          borderRadius: BistreRadius.modal,
                          border: Border.all(color: t.borderHairline),
                        ),
                        child: Padding(
                          padding: const EdgeInsetsDirectional.fromSTEB(
                            16,
                            12,
                            14,
                            10,
                          ),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: <Widget>[
                              ShowcaseText(
                                'Write a message...',
                                theme: t,
                                role: InkTextRole.bodyProse,
                                color: t.inkMuted,
                              ),
                              const SizedBox(height: 10),
                              ShowcaseActionBar(
                                scope: 'baseline_dark',
                                palette: palette,
                                modelLabel: ShowcaseFixtures.activeModel,
                                contextPercent: 0.38,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Hero 2x2 architectural comparison board (`1920x1080`).
class HeroComparisonBoard extends StatelessWidget {
  const HeroComparisonBoard({super.key, required this.palette});

  final ShowcasePalette palette;

  @override
  Widget build(BuildContext context) {
    final t = palette.theme;
    return ColoredBox(
      color: palette.deepWell,
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(28, 22, 28, 24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                ShowcaseText(
                  'Bistre UI Architecture Showcase',
                  theme: t,
                  role: InkTextRole.titleLarge,
                  color: t.inkPrimary,
                ),
                const Spacer(),
                ShowcaseText(
                  'Baseline vs Three Structural Concepts  |  Locked 14 dp Base Scale',
                  theme: t,
                  role: InkTextRole.captionMeta,
                  color: t.inkSecondary,
                  tabular: true,
                ),
              ],
            ),
            const SizedBox(height: 16),
            Expanded(
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: _HeroTile(
                      palette: palette,
                      tag: 'BASELINE',
                      title: 'Current Boxed Sidebar + Hairline Shell',
                      subtitle: 'Permanent bordered sidebar, < 1 / 2 > arrow switcher, flat bottom bar',
                      child: CurrentBaselineDesktop(palette: palette),
                    ),
                  ),
                  const SizedBox(width: 20),
                  Expanded(
                    child: _HeroTile(
                      palette: palette,
                      tag: 'CONCEPT A',
                      title: 'Inkwell Manuscript',
                      subtitle: 'Whisper edge rail, Tufte outer-margin telemetry, floating command dock',
                      child: ConceptAInkwellManuscriptDesktop(palette: palette),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 18),
            Expanded(
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: _HeroTile(
                      palette: palette,
                      tag: 'CONCEPT B',
                      title: 'Branching Loom',
                      subtitle: 'CustomPainter Bezier spine, live DAG minimap, inline split-branch compare',
                      child: ConceptBBranchingLoomDesktop(palette: palette),
                    ),
                  ),
                  const SizedBox(width: 20),
                  Expanded(
                    child: _HeroTile(
                      palette: palette,
                      tag: 'CONCEPT C',
                      title: 'Kiln & Stone',
                      subtitle: 'Borderless OKLCH tonal steps, 1 px specular rims, carved recessed wells',
                      child: ConceptCKilnAndStoneDesktop(palette: palette),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _HeroTile extends StatelessWidget {
  const _HeroTile({
    required this.palette,
    required this.tag,
    required this.title,
    required this.subtitle,
    required this.child,
  });

  final ShowcasePalette palette;
  final String tag;
  final String title;
  final String subtitle;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final t = palette.theme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: palette.rail,
        borderRadius: BistreRadius.surface,
        border: Border.all(color: t.borderHairline, width: 1),
      ),
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(14, 10, 14, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                ShowcaseText(
                  tag,
                  theme: t,
                  role: InkTextRole.sectionEyebrow,
                  color: tag == 'BASELINE' ? t.inkMuted : palette.ochreThread,
                ),
                const SizedBox(width: 10),
                ShowcaseText(
                  title,
                  theme: t,
                  role: InkTextRole.labelStrong,
                  color: t.inkPrimary,
                ),
                const Spacer(),
                ShowcaseText(
                  subtitle,
                  theme: t,
                  role: InkTextRole.captionMeta,
                  color: t.inkMuted,
                ),
              ],
            ),
            const SizedBox(height: 8),
            Expanded(
              child: ClipRRect(
                borderRadius: BistreRadius.control,
                child: FittedBox(
                  child: SizedBox(width: 1440, height: 900, child: child),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Mobile triptych (`1440x900`) framing three exact `390x844` mobile viewports.
class MobileConceptsTriptych extends StatelessWidget {
  const MobileConceptsTriptych({super.key});

  @override
  Widget build(BuildContext context) {
    final dark = ShowcasePalette.dark;
    final sepia = ShowcasePalette.sepia;
    final t = dark.theme;
    return ColoredBox(
      color: dark.deepWell,
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(45, 10, 45, 10),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            _MobileViewportFrame(
              theme: t,
              label: 'Concept A: Inkwell Manuscript (Dark  390x844)',
              child: ConceptAInkwellManuscriptMobile(palette: dark),
            ),
            _MobileViewportFrame(
              theme: t,
              label: 'Concept B: Branching Loom (Sepia  390x844)',
              child: ConceptBBranchingLoomMobile(palette: sepia),
            ),
            _MobileViewportFrame(
              theme: t,
              label: 'Concept C: Kiln & Stone (Dark  390x844)',
              child: ConceptCKilnAndStoneMobile(palette: dark),
            ),
          ],
        ),
      ),
    );
  }
}

class _MobileViewportFrame extends StatelessWidget {
  const _MobileViewportFrame({
    required this.theme,
    required this.label,
    required this.child,
  });

  final BistreThemeData theme;
  final String label;
  final Widget child;

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    children: <Widget>[
      SizedBox(
        height: 24,
        child: Center(
          child: ShowcaseText(
            label,
            theme: theme,
            role: InkTextRole.captionMeta,
            color: theme.inkSecondary,
            tabular: true,
          ),
        ),
      ),
      const SizedBox(height: 6),
      DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BistreRadius.sheet,
          border: Border.all(color: theme.borderHairline, width: 1),
        ),
        child: ClipRRect(
          borderRadius: BistreRadius.sheet,
          child: SizedBox(width: 390, height: 844, child: child),
        ),
      ),
    ],
  );
}

/// Interactive overlays specimen (`1440x900`): searchable vertical model picker
/// with fuzzy match highlighting + inline reasoning effort selector, paired with
/// a single-column sculpted Settings surface.
class SpecimenInteractionsAndOverlays extends StatelessWidget {
  const SpecimenInteractionsAndOverlays({super.key, required this.palette});

  final ShowcasePalette palette;

  @override
  Widget build(BuildContext context) {
    final t = palette.theme;
    return ColoredBox(
      color: palette.deepWell,
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(48, 32, 48, 32),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                ShowcaseText(
                  'Interactive Overlays & Settings Specimens',
                  theme: t,
                  role: InkTextRole.titleLarge,
                  color: t.inkPrimary,
                ),
                const Spacer(),
                ShowcaseText(
                  'Unlimited-Item Vertical Picker  |  Single-Column Settings  |  Critical-Only Red',
                  theme: t,
                  role: InkTextRole.captionMeta,
                  color: t.inkSecondary,
                ),
              ],
            ),
            const SizedBox(height: 24),
            Expanded(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  SizedBox(
                    width: 560,
                    child: _SearchableModelPickerSpecimen(palette: palette),
                  ),
                  const SizedBox(width: 40),
                  Expanded(child: _SculptedSettingsSpecimen(palette: palette)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SearchableModelPickerSpecimen extends StatelessWidget {
  const _SearchableModelPickerSpecimen({required this.palette});

  final ShowcasePalette palette;

  @override
  Widget build(BuildContext context) {
    final t = palette.theme;
    return SpecularPlane(
      fill: palette.surface,
      rimColor: palette.specularRim,
      shadows: <BoxShadow>[
        BoxShadow(
          color: palette.contactShadow,
          blurRadius: 28,
          offset: const Offset(0, 12),
        ),
      ],
      padding: const EdgeInsetsDirectional.fromSTEB(20, 18, 20, 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              ShowcaseText(
                'MODEL PICKER',
                theme: t,
                role: InkTextRole.sectionEyebrow,
                color: t.inkMuted,
              ),
              const Spacer(),
              ShowcaseText(
                '6 of 142 models',
                theme: t,
                role: InkTextRole.captionMeta,
                color: t.inkMuted,
                tabular: true,
              ),
            ],
          ),
          const SizedBox(height: 12),
          RecessedWell(
            fill: palette.deepWell,
            shadowTop: palette.contactShadow,
            bottomCatchLight: palette.specularRim,
            focusRingColor: t.accentBrass,
            radius: BistreRadius.r10,
            padding: const EdgeInsetsDirectional.symmetric(
              horizontal: 12,
              vertical: 10,
            ),
            child: Row(
              children: <Widget>[
                ShowcaseIcon(
                  ShowcaseGlyph.search,
                  color: palette.ochreThread,
                  size: 16,
                ),
                const SizedBox(width: 10),
                ShowcaseText(
                  'qwen',
                  theme: t,
                  role: InkTextRole.bodyProse,
                  color: t.inkPrimary,
                ),
                const Spacer(),
                ShowcaseText(
                  'ESC',
                  theme: t,
                  role: InkTextRole.kbdKey,
                  color: t.inkMuted,
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          for (final (id, provider, ctx, cap, selected)
              in ShowcaseFixtures.pickerModels)
            Padding(
              padding: const EdgeInsetsDirectional.only(bottom: 4),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: selected ? palette.tonalWash : null,
                  borderRadius: BistreRadius.control,
                ),
                child: Padding(
                  padding: const EdgeInsetsDirectional.symmetric(
                    horizontal: 12,
                    vertical: 9,
                  ),
                  child: Row(
                    children: <Widget>[
                      SizedBox(
                        width: 18,
                        child: selected
                            ? ShowcaseIcon(
                                ShowcaseGlyph.check,
                                color: palette.ochreThread,
                                size: 15,
                              )
                            : const SizedBox.shrink(),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: _FuzzyHighlightName(
                          theme: t,
                          name: id,
                          query: 'qwen',
                          highlightColor: palette.ochreThread,
                        ),
                      ),
                      ShowcaseText(
                        provider,
                        theme: t,
                        role: InkTextRole.captionMeta,
                        color: t.inkMuted,
                      ),
                      const SizedBox(width: 14),
                      SizedBox(
                        width: 48,
                        child: ShowcaseText(
                          ctx,
                          theme: t,
                          role: InkTextRole.captionMeta,
                          color: t.inkSecondary,
                          tabular: true,
                          textAlign: TextAlign.end,
                        ),
                      ),
                      const SizedBox(width: 14),
                      SizedBox(
                        width: 68,
                        child: ShowcaseText(
                          cap,
                          theme: t,
                          role: InkTextRole.captionMeta,
                          color: t.inkMuted,
                          textAlign: TextAlign.end,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          const SizedBox(height: 14),
          SizedBox(height: 1, child: ColoredBox(color: t.borderHairline)),
          const SizedBox(height: 14),
          Row(
            children: <Widget>[
              ShowcaseText(
                'Reasoning effort',
                theme: t,
                role: InkTextRole.labelStrong,
                color: t.inkPrimary,
              ),
              const Spacer(),
              ShowcaseText(
                'High  (16,384 tok)',
                theme: t,
                role: InkTextRole.captionMeta,
                color: palette.ochreThread,
                tabular: true,
              ),
            ],
          ),
          const SizedBox(height: 12),
          SizedBox(
            height: 24,
            child: Stack(
              alignment: AlignmentDirectional.centerStart,
              children: <Widget>[
                SizedBox(
                  height: 4,
                  width: double.infinity,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: palette.deepWell,
                      borderRadius: BistreRadius.full,
                    ),
                  ),
                ),
                FractionallySizedBox(
                  widthFactor: 0.72,
                  child: SizedBox(
                    height: 4,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: palette.ochreThread,
                        borderRadius: BistreRadius.full,
                      ),
                    ),
                  ),
                ),
                PositionedDirectional(
                  start: 356,
                  child: bistreDot(
                    t.accentWax,
                    16,
                    border: palette.elevated,
                    borderWidth: 2,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: <Widget>[
              ShowcaseText(
                'Adaptive effort',
                theme: t,
                role: InkTextRole.bodyCompact,
                color: t.inkSecondary,
              ),
              const Spacer(),
              _ArchitecturalSwitch(palette: palette, enabled: true),
            ],
          ),
        ],
      ),
    );
  }
}

class _FuzzyHighlightName extends StatelessWidget {
  const _FuzzyHighlightName({
    required this.theme,
    required this.name,
    required this.query,
    required this.highlightColor,
  });

  final BistreThemeData theme;
  final String name;
  final String query;
  final Color highlightColor;

  @override
  Widget build(BuildContext context) {
    final baseStyle = ShowcaseBaselineFonts.style(
      theme,
      InkTextRole.bodyCompact,
      color: theme.inkPrimary,
      fontWeight: FontWeight.w500,
    );
    final idx = name.indexOf(query);
    if (idx < 0) {
      return Text(name, style: baseStyle);
    }
    return RichText(
      text: TextSpan(
        style: baseStyle,
        children: <InlineSpan>[
          if (idx > 0) TextSpan(text: name.substring(0, idx)),
          TextSpan(
            text: name.substring(idx, idx + query.length),
            style: baseStyle.copyWith(
              color: highlightColor,
              fontWeight: FontWeight.w600,
            ),
          ),
          TextSpan(text: name.substring(idx + query.length)),
        ],
      ),
    );
  }
}

class _SculptedSettingsSpecimen extends StatelessWidget {
  const _SculptedSettingsSpecimen({required this.palette});

  final ShowcasePalette palette;

  @override
  Widget build(BuildContext context) {
    final t = palette.theme;
    return SpecularPlane(
      fill: palette.surface,
      rimColor: palette.specularRim,
      shadows: <BoxShadow>[
        BoxShadow(
          color: palette.contactShadow,
          blurRadius: 28,
          offset: const Offset(0, 12),
        ),
      ],
      padding: const EdgeInsetsDirectional.fromSTEB(24, 20, 24, 22),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              ShowcaseIcon(ShowcaseGlyph.back, color: t.inkSecondary, size: 16),
              const SizedBox(width: 8),
              ShowcaseText(
                'Settings  >  Providers  >  OpenRouter',
                theme: t,
                role: InkTextRole.labelStrong,
                color: t.inkSecondary,
              ),
            ],
          ),
          const SizedBox(height: 16),
          ShowcaseText(
            'Provider configuration',
            theme: t,
            role: InkTextRole.titleMedium,
            color: t.inkPrimary,
          ),
          const SizedBox(height: 18),
          _SettingsDropdownRow(
            palette: palette,
            id: 'protocol',
            label: 'Wire protocol',
            value: 'OpenAI compatible',
          ),
          const SizedBox(height: 12),
          _SettingsDropdownRow(
            palette: palette,
            id: 'default_model',
            label: 'Default chat model',
            value: 'bistre-reason-32b',
          ),
          const SizedBox(height: 12),
          _SettingsDropdownRow(
            palette: palette,
            id: 'timeout',
            label: 'Request timeout',
            value: '120 seconds',
          ),
          const SizedBox(height: 18),
          SizedBox(height: 1, child: ColoredBox(color: t.borderHairline)),
          const SizedBox(height: 16),
          Row(
            children: <Widget>[
              Expanded(
                child: ShowcaseText(
                  'Prompt cache headers',
                  theme: t,
                  role: InkTextRole.bodyProse,
                  color: t.inkPrimary,
                ),
              ),
              _ArchitecturalSwitch(palette: palette, enabled: true),
            ],
          ),
          const SizedBox(height: 14),
          Row(
            children: <Widget>[
              Expanded(
                child: ShowcaseText(
                  'Strict TLS pinning',
                  theme: t,
                  role: InkTextRole.bodyProse,
                  color: t.inkPrimary,
                ),
              ),
              _ArchitecturalSwitch(palette: palette, enabled: false),
            ],
          ),
          const SizedBox(height: 22),
          Row(
            children: <Widget>[
              Container(
                key: actionBarItemKey('settings_specimen', 'test'),
                height: 36,
                padding: const EdgeInsetsDirectional.symmetric(horizontal: 14),
                decoration: BoxDecoration(
                  color: palette.tonalWash,
                  borderRadius: BistreRadius.control,
                ),
                alignment: AlignmentDirectional.center,
                child: ShowcaseText(
                  'Test connection',
                  theme: t,
                  role: InkTextRole.labelStrong,
                  color: t.inkPrimary,
                ),
              ),
              const SizedBox(width: 10),
              Container(
                key: actionBarItemKey('settings_specimen', 'save'),
                height: 36,
                padding: const EdgeInsetsDirectional.symmetric(horizontal: 16),
                decoration: BoxDecoration(
                  color: t.accentWax,
                  borderRadius: BistreRadius.control,
                ),
                alignment: AlignmentDirectional.center,
                child: ShowcaseText(
                  'Save changes',
                  theme: t,
                  role: InkTextRole.labelStrong,
                  color: t.onAccentWax,
                ),
              ),
              const Spacer(),
              Container(
                key: actionBarItemKey('settings_specimen', 'status'),
                height: 36,
                alignment: AlignmentDirectional.center,
                child: ShowcaseText(
                  'Latency 48 ms',
                  theme: t,
                  role: InkTextRole.captionMeta,
                  color: t.statusOk,
                  tabular: true,
                ),
              ),
            ],
          ),
          const SizedBox(height: 24),
          SizedBox(height: 1, child: ColoredBox(color: t.borderHairline)),
          const SizedBox(height: 18),
          Row(
            children: <Widget>[
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    ShowcaseText(
                      'Delete provider',
                      theme: t,
                      role: InkTextRole.labelStrong,
                      color: palette.critical,
                    ),
                    const SizedBox(height: 2),
                    ShowcaseText(
                      'Removes stored endpoint credentials from the local vault.',
                      theme: t,
                      role: InkTextRole.captionMeta,
                      color: t.inkMuted,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 16),
              DecoratedBox(
                decoration: BoxDecoration(
                  color: palette.critical.withValues(alpha: 0.14),
                  borderRadius: BistreRadius.control,
                  border: Border.all(
                    color: palette.critical.withValues(alpha: 0.55),
                    width: 1,
                  ),
                ),
                child: Padding(
                  padding: const EdgeInsetsDirectional.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      ShowcaseIcon(
                        ShowcaseGlyph.trash,
                        color: palette.critical,
                        size: 15,
                      ),
                      const SizedBox(width: 6),
                      ShowcaseText(
                        'Delete',
                        theme: t,
                        role: InkTextRole.labelStrong,
                        color: palette.critical,
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _SettingsDropdownRow extends StatelessWidget {
  const _SettingsDropdownRow({
    required this.palette,
    required this.id,
    required this.label,
    required this.value,
  });

  final ShowcasePalette palette;
  final String id;
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final t = palette.theme;
    return Row(
      children: <Widget>[
        Expanded(
          child: ShowcaseText(
            label,
            theme: t,
            role: InkTextRole.bodyProse,
            color: t.inkPrimary,
          ),
        ),
        SizedBox(
          key: dropdownControlKey(id),
          width: 212,
          height: 36,
          child: RecessedWell(
            fill: palette.deepWell,
            shadowTop: palette.contactShadow,
            bottomCatchLight: palette.specularRim,
            radius: BistreRadius.r8,
            padding: const EdgeInsetsDirectional.symmetric(horizontal: 12),
            child: SizedBox(
              height: 36,
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: ShowcaseText(
                      value,
                      theme: t,
                      role: InkTextRole.bodyCompact,
                      color: t.inkPrimary,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  const SizedBox(width: 8),
                  ShowcaseIcon(
                    ShowcaseGlyph.chevronDown,
                    color: t.inkMuted,
                    size: 16,
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _ArchitecturalSwitch extends StatelessWidget {
  const _ArchitecturalSwitch({required this.palette, required this.enabled});

  final ShowcasePalette palette;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final t = palette.theme;
    return SizedBox(
      width: 44,
      height: 24,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: enabled ? t.accentWax : palette.deepWell,
          borderRadius: BistreRadius.chip,
        ),
        child: Padding(
          padding: const EdgeInsetsDirectional.all(3),
          child: Align(
            alignment: enabled
                ? AlignmentDirectional.centerEnd
                : AlignmentDirectional.centerStart,
            child: SizedBox.square(
              dimension: 18,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: enabled ? t.onAccentWax : t.inkMuted,
                  borderRadius: BistreRadius.tiny,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
