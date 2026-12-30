import 'package:bistre_app/design/primitives/ink_text_style.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:flutter/widgets.dart';

import 'showcase_primitives.dart';
import 'showcase_tokens.dart';

/// Concept C: Kiln & Stone (Desktop `1440x900`).
///
/// Eliminates flat 1 px wireframe container outlines in favor of borderless
/// OKLCH tonal lightness steps, 1 px directional top specular catch-lights,
/// carved inset active sidebar rows, flush recessed tool wells, and a carved
/// recessed input well with keyboard focus ring.
class ConceptCKilnAndStoneDesktop extends StatelessWidget {
  const ConceptCKilnAndStoneDesktop({super.key, required this.palette});

  final ShowcasePalette palette;

  @override
  Widget build(BuildContext context) {
    final t = palette.theme;
    return ColoredBox(
      color: palette.canvas,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          _TactileSidebar(palette: palette),
          Expanded(
            child: Column(
              children: <Widget>[
                _KilnHeader(palette: palette),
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
                        child: _StoneProseColumn(palette: palette),
                      ),
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsetsDirectional.fromSTEB(32, 0, 32, 22),
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 720),
                      child: _CarvedComposerWell(
                        scope: 'concept_c_${t.isDark ? 'dark' : 'sepia'}',
                        palette: palette,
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

class _TactileSidebar extends StatelessWidget {
  const _TactileSidebar({required this.palette});

  final ShowcasePalette palette;

  @override
  Widget build(BuildContext context) {
    final t = palette.theme;
    return SizedBox(
      width: 264,
      child: ColoredBox(
        color: palette.rail,
        child: Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(14, 16, 14, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Padding(
                padding: const EdgeInsetsDirectional.symmetric(horizontal: 8),
                child: Row(
                  children: <Widget>[
                    ShowcaseText(
                      'Bistre',
                      theme: t,
                      role: InkTextRole.titleMedium,
                      color: t.inkPrimary,
                    ),
                    const Spacer(),
                    ShowcaseText(
                      'Local',
                      theme: t,
                      role: InkTextRole.captionMeta,
                      color: t.inkMuted,
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              RecessedWell(
                fill: palette.deepWell,
                shadowTop: palette.contactShadow,
                bottomCatchLight: palette.specularRim,
                radius: BistreRadius.r8,
                padding: const EdgeInsetsDirectional.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                child: Row(
                  children: <Widget>[
                    ShowcaseIcon(
                      ShowcaseGlyph.search,
                      color: t.inkMuted,
                      size: 14,
                    ),
                    const SizedBox(width: 8),
                    ShowcaseText(
                      'Search threads',
                      theme: t,
                      role: InkTextRole.bodyCompact,
                      color: t.inkMuted,
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 20),
              Padding(
                padding: const EdgeInsetsDirectional.symmetric(horizontal: 8),
                child: ShowcaseText(
                  'TODAY',
                  theme: t,
                  role: InkTextRole.sectionEyebrow,
                  color: t.inkMuted,
                ),
              ),
              const SizedBox(height: 8),
              for (final (title, time, active) in ShowcaseFixtures.sessions)
                Padding(
                  padding: const EdgeInsetsDirectional.only(bottom: 4),
                  child: active
                      ? RecessedWell(
                          fill: palette.deepWell,
                          shadowTop: palette.contactShadow,
                          bottomCatchLight: palette.specularRim,
                          radius: BistreRadius.r8,
                          child: _sidebarRowBody(t, title, time, active: true),
                        )
                      : _sidebarRowBody(t, title, time, active: false),
                ),
              const Spacer(),
              SpecularPlane(
                fill: palette.surface,
                rimColor: palette.specularRim,
                radius: BistreRadius.r10,
                padding: const EdgeInsetsDirectional.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: ShowcaseText(
                        'Settings',
                        theme: t,
                        role: InkTextRole.labelStrong,
                        color: t.inkPrimary,
                      ),
                    ),
                    ShowcaseIcon(
                      ShowcaseGlyph.chevronRight,
                      color: t.inkMuted,
                      size: 16,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _sidebarRowBody(
    BistreThemeData t,
    String title,
    String time, {
    required bool active,
  }) => SizedBox(
    height: 32,
    child: Padding(
      padding: const EdgeInsetsDirectional.symmetric(horizontal: 10),
      child: Row(
        children: <Widget>[
          Expanded(
            child: ShowcaseText(
              title,
              theme: t,
              role: InkTextRole.bodyCompact,
              color: active ? t.inkPrimary : t.inkSecondary,
              fontWeight: active ? FontWeight.w500 : FontWeight.w400,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const SizedBox(width: 6),
          ShowcaseText(
            time,
            theme: t,
            role: InkTextRole.captionMeta,
            color: t.inkMuted,
            tabular: true,
          ),
          const SizedBox(width: 4),
          ShowcaseIcon(
            ShowcaseGlyph.chevronRight,
            color: active
                ? palette.ochreThread
                : t.inkMuted.withValues(alpha: 0.5),
            size: 16,
          ),
        ],
      ),
    ),
  );
}

class _KilnHeader extends StatelessWidget {
  const _KilnHeader({required this.palette});

  final ShowcasePalette palette;

  @override
  Widget build(BuildContext context) {
    final t = palette.theme;
    return SizedBox(
      height: 52,
      child: Padding(
        padding: const EdgeInsetsDirectional.symmetric(horizontal: 28),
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
              ShowcaseFixtures.activeModel,
              theme: t,
              role: InkTextRole.captionMeta,
              color: palette.ochreThread,
            ),
            const SizedBox(width: 16),
            ShowcaseText(
              '1,420 tok',
              theme: t,
              role: InkTextRole.captionMeta,
              color: t.inkMuted,
              tabular: true,
            ),
          ],
        ),
      ),
    );
  }
}

class _StoneProseColumn extends StatelessWidget {
  const _StoneProseColumn({required this.palette});

  final ShowcasePalette palette;

  @override
  Widget build(BuildContext context) {
    final t = palette.theme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        SpecularPlane(
          fill: palette.surface,
          rimColor: palette.specularRim,
          radius: BistreRadius.r12,
          padding: const EdgeInsetsDirectional.fromSTEB(20, 16, 20, 16),
          shadows: <BoxShadow>[
            BoxShadow(
              color: palette.contactShadow.withValues(
                alpha: palette.isDark ? 0.42 : 0.12,
              ),
              blurRadius: 12,
              offset: const Offset(0, 4),
            ),
          ],
          child: ShowcaseText(
            ShowcaseFixtures.userPrompt,
            theme: t,
            role: InkTextRole.bodyProse,
            color: t.inkPrimary,
          ),
        ),
        const SizedBox(height: 24),
        ShowcaseText(
          ShowcaseFixtures.assistantLead,
          theme: t,
          role: InkTextRole.bodyProse,
          color: t.inkPrimary,
        ),
        const SizedBox(height: 18),
        RecessedWell(
          fill: palette.deepWell,
          shadowTop: palette.contactShadow,
          bottomCatchLight: palette.specularRim,
          radius: BistreRadius.r10,
          padding: const EdgeInsetsDirectional.fromSTEB(16, 12, 16, 14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  ShowcaseIcon(
                    ShowcaseGlyph.terminal,
                    color: palette.ochreThread,
                    size: 14,
                  ),
                  const SizedBox(width: 8),
                  ShowcaseText(
                    '${ShowcaseFixtures.toolName}  ${ShowcaseFixtures.toolArgs}',
                    theme: t,
                    role: InkTextRole.labelStrong,
                    color: t.inkPrimary,
                  ),
                  const Spacer(),
                  ShowcaseText(
                    'exit 0  28 ms',
                    theme: t,
                    role: InkTextRole.captionMeta,
                    color: t.statusOk,
                    tabular: true,
                  ),
                ],
              ),
              const SizedBox(height: 10),
              for (final line in ShowcaseFixtures.toolLines)
                Padding(
                  padding: const EdgeInsetsDirectional.only(bottom: 4),
                  child: ShowcaseText(
                    line,
                    theme: t,
                    role: InkTextRole.codeBlock,
                    color: t.inkSecondary,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 18),
        ShowcaseText(
          ShowcaseFixtures.assistantDetail,
          theme: t,
          role: InkTextRole.bodyProse,
          color: t.inkPrimary,
        ),
      ],
    );
  }
}

class _CarvedComposerWell extends StatelessWidget {
  const _CarvedComposerWell({
    required this.scope,
    required this.palette,
    this.mobile = false,
  });

  final String scope;
  final ShowcasePalette palette;
  final bool mobile;

  @override
  Widget build(BuildContext context) {
    final t = palette.theme;
    return RecessedWell(
      fill: palette.deepWell,
      shadowTop: palette.contactShadow,
      bottomCatchLight: palette.specularRim,
      focusRingColor: t.accentBrass,
      padding: EdgeInsetsDirectional.fromSTEB(
        mobile ? 14 : 18,
        mobile ? 12 : 14,
        mobile ? 14 : 16,
        mobile ? 10 : 12,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          ShowcaseText(
            'Write a prompt or inspect local storage...',
            theme: t,
            role: InkTextRole.bodyProse,
            color: t.inkMuted,
          ),
          SizedBox(height: mobile ? 10 : 12),
          ShowcaseActionBar(
            scope: scope,
            palette: palette,
            modelLabel: ShowcaseFixtures.activeModel,
            contextPercent: 0.38,
            mobile: mobile,
          ),
        ],
      ),
    );
  }
}

/// Concept C Mobile (`390x844`): borderless tonal surfaces, recessed tool well,
/// and carved recessed composer well with >= 44 dp touch targets.
class ConceptCKilnAndStoneMobile extends StatelessWidget {
  const ConceptCKilnAndStoneMobile({super.key, required this.palette});

  final ShowcasePalette palette;

  @override
  Widget build(BuildContext context) {
    final t = palette.theme;
    return ColoredBox(
      color: palette.canvas,
      child: Column(
        children: <Widget>[
          ColoredBox(
            color: palette.rail,
            child: SizedBox(
              height: 52,
              child: Padding(
                padding: const EdgeInsetsDirectional.symmetric(horizontal: 12),
                child: Row(
                  children: <Widget>[
                    SizedBox(
                      key: touchTargetKey('mobile_c', 'sidebar'),
                      width: 44,
                      height: 44,
                      child: Center(
                        child: ShowcaseIcon(
                          ShowcaseGlyph.sidebar,
                          color: t.inkSecondary,
                          size: 18,
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    Expanded(
                      child: ShowcaseText(
                        ShowcaseFixtures.sessionTitle,
                        theme: t,
                        role: InkTextRole.labelStrong,
                        color: t.inkPrimary,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          Expanded(
            child: Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(16, 14, 16, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  SpecularPlane(
                    fill: palette.surface,
                    rimColor: palette.specularRim,
                    radius: BistreRadius.r12,
                    padding: const EdgeInsetsDirectional.all(14),
                    child: ShowcaseText(
                      ShowcaseFixtures.userPrompt,
                      theme: t,
                      role: InkTextRole.bodyProse,
                      color: t.inkPrimary,
                    ),
                  ),
                  const SizedBox(height: 16),
                  ShowcaseText(
                    ShowcaseFixtures.assistantLead,
                    theme: t,
                    role: InkTextRole.bodyProse,
                    color: t.inkPrimary,
                  ),
                  const SizedBox(height: 14),
                  RecessedWell(
                    fill: palette.deepWell,
                    shadowTop: palette.contactShadow,
                    bottomCatchLight: palette.specularRim,
                    radius: BistreRadius.r10,
                    padding: const EdgeInsetsDirectional.all(12),
                    child: Row(
                      children: <Widget>[
                        ShowcaseIcon(
                          ShowcaseGlyph.terminal,
                          color: palette.ochreThread,
                          size: 14,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: ShowcaseText(
                            ShowcaseFixtures.toolName,
                            theme: t,
                            role: InkTextRole.labelStrong,
                            color: t.inkPrimary,
                          ),
                        ),
                        ShowcaseText(
                          '28 ms',
                          theme: t,
                          role: InkTextRole.captionMeta,
                          color: t.statusOk,
                          tabular: true,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(12, 0, 12, 16),
            child: _CarvedComposerWell(
              scope: 'mobile_c',
              palette: palette,
              mobile: true,
            ),
          ),
        ],
      ),
    );
  }
}
